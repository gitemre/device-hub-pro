#import "AQSBDevice.h"
#import "AQSBGuard.h"
#import "AQSBPrivateAPI.h"
#import "AQSBXPC.h"

#import <dlfcn.h>
#import <mach/mach_time.h>
#import <math.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <string.h>
#import <xpc/xpc.h>

#if !__has_feature(objc_arc)
#error "DeviceHubProSimBridge is written for ARC"
#endif

/// CoreSimulatorBridge's accessibility XPC service inside the simulator
/// (MIT facebook/idb: FBSimulatorAX/Translation/AXTranslationTransport.swift).
static const char *const kAccessibilityService = "com.apple.CoreSimulator.accessibility";
static NSString *const kSimErrorDomain = @"com.apple.CoreSimulator.SimError";
static const NSInteger kSimErrorServiceUnsupported = 405;

/// System framework in macOS's dyld shared cache (never check fileExists on disk).
static const char *const kAccessibilityTranslationFrameworkPath =
    "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation";

/// Wire envelope keys (MIT facebook/idb: AXTranslationTransport.swift).
static const char *const kPayloadClassNameKey = "SimAccessibility_PayloadClassName";
static const char *const kPayloadKey = "SimAccessibility_Payload";
static const char *const kRequestKey = "translatorRequest";
static const char *const kResponseKey = "translatorResponse";

/// BridgeAXTranslatorRequestType raw values (MIT facebook/idb: BridgeAXTranslatorAttribute.swift).
static const uint64_t kAXPRequestFrontmostApplication = 4;
static const uint64_t kAXPRequestMultipleAttribute = 5;

/// BridgeAXClientType.noClient (MIT facebook/idb: BridgeAXClientType.swift).
static const uint64_t kAXPClientTypeNoClient = 0;

/// BridgeAXTranslatorAttribute raw values (MIT facebook/idb: BridgeAXTranslatorAttribute.swift).
static const NSInteger kAXPAttrChildren = 8;
static const NSInteger kAXPAttrFrame = 21;
static const NSInteger kAXPAttrHelp = 23;
static const NSInteger kAXPAttrIdentifier = 25;
static const NSInteger kAXPAttrIsEnabled = 27;
static const NSInteger kAXPAttrIsFocused = 28;
static const NSInteger kAXPAttrIsSelected = 30;
static const NSInteger kAXPAttrLabel = 33;
static const NSInteger kAXPAttrPlaceholderValue = 42;
static const NSInteger kAXPAttrRole = 45;
static const NSInteger kAXPAttrRoleDescription = 46;
static const NSInteger kAXPAttrSubrole = 51;
static const NSInteger kAXPAttrValue = 53;
static const NSInteger kAXPAttrIsRemoteElement = 66;
static const NSInteger kAXPAttrTraits = 77;
static const NSInteger kAXPAttrExpanded = 119;

/// BridgeAXTranslatorSubrole.secureTextField (MIT facebook/idb: BridgeAXTranslatorRole.swift).
static const NSInteger kAXPSubroleSecureTextField = 5;

/// Loaded AccessibilityPlatformTranslation classes (resolved once via dlopen + objc_lookUpClass).
typedef struct {
    Class _Nullable requestClass;
    Class _Nullable responseClass;
    Class _Nullable translationClass;
} AQSBAXPClasses;

static double AQSBNowMS(void) {
    static mach_timebase_info_data_t timebase;
    if (timebase.denom == 0) {
        mach_timebase_info(&timebase);
    }
    return (double)mach_absolute_time() * timebase.numer / timebase.denom / 1e6;
}

static dispatch_time_t AQSBAXDeadline(NSTimeInterval seconds) {
    NSTimeInterval clamped = MAX(0.01, seconds);
    return dispatch_time(DISPATCH_TIME_NOW, (int64_t)(clamped * NSEC_PER_SEC));
}

static BOOL AQSBLoadAXPClasses(AQSBAXPClasses *outClasses, NSError **error) {
    static dispatch_once_t once;
    static AQSBAXPClasses loaded;
    static NSError *loadError;
    dispatch_once(&once, ^{
        void *handle = dlopen(kAccessibilityTranslationFrameworkPath, RTLD_NOW | RTLD_LOCAL);
        if (!handle) {
            const char *reason = dlerror();
            loadError = AQSBMakeError(AQSBErrorLoadFailed,
                                      [NSString stringWithFormat:@"dlopen AccessibilityPlatformTranslation failed: %s", reason ?: "unknown"],
                                      nil);
            return;
        }
        Class reqCls = objc_lookUpClass("AXPTranslatorRequest");
        Class respCls = objc_lookUpClass("AXPTranslatorResponse");
        Class transCls = objc_lookUpClass("AXPTranslationObject");
        if (!reqCls || !respCls || !transCls) {
            loadError = AQSBMakeError(AQSBErrorAPIUnavailable,
                                      @"AccessibilityPlatformTranslation loaded without AXPTranslatorRequest/Response/TranslationObject",
                                      nil);
            return;
        }
        if (![(id)reqCls respondsToSelector:@selector(requestWithTranslation:)] ||
            ![reqCls instancesRespondToSelector:@selector(setRequestType:)] ||
            ![reqCls instancesRespondToSelector:@selector(setClientType:)] ||
            ![reqCls instancesRespondToSelector:@selector(setParameters:)] ||
            ![respCls instancesRespondToSelector:@selector(resultData)] ||
            ![transCls instancesRespondToSelector:@selector(pid)] ||
            ![transCls instancesRespondToSelector:@selector(objectID)]) {
            loadError = AQSBMakeError(AQSBErrorAPIUnavailable,
                                      @"AccessibilityPlatformTranslation selectors do not match expected surface",
                                      nil);
            return;
        }
        loaded.requestClass = reqCls;
        loaded.responseClass = respCls;
        loaded.translationClass = transCls;
    });
    if (loadError) {
        if (error) {
            *error = loadError;
        }
        return NO;
    }
    if (outClasses) {
        *outClasses = loaded;
    }
    return YES;
}

static NSSet<Class> *AQSBAllowedAXPResponseClasses(AQSBAXPClasses classes) {
    NSMutableSet<Class> *allowed = [NSMutableSet setWithObjects:
                                    classes.responseClass,
                                    classes.translationClass,
                                    [NSDictionary class],
                                    [NSArray class],
                                    [NSSet class],
                                    [NSString class],
                                    [NSAttributedString class],
                                    [NSNumber class],
                                    [NSValue class],
                                    [NSNull class],
                                    [NSData class],
                                    [NSError class],
                                    nil];
    if ([(id)classes.responseClass respondsToSelector:@selector(allowedDecodableClasses)]) {
        __block NSSet<Class> *frameworkAllowed = nil;
        if (AQSBGuarded(@"+[AXPTranslatorResponse allowedDecodableClasses]", NULL, ^{
                frameworkAllowed = [(id<AQSBAXPTranslatorResponseClass>)classes.responseClass allowedDecodableClasses];
            }) && [frameworkAllowed isKindOfClass:[NSSet class]]) {
            for (id cls in frameworkAllowed) {
                if (object_isClass(cls)) {
                    [allowed addObject:(Class)cls];
                }
            }
        }
    }
    return [allowed copy];
}

// MARK: - Cancel token (main-queue-safe!)

@implementation AQSBAccessibilityCancelToken {
    os_unfair_lock _lock;
    BOOL _cancelled;
    xpc_connection_t _activeConnection;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (BOOL)isCancelled {
    os_unfair_lock_lock(&_lock);
    BOOL value = _cancelled;
    os_unfair_lock_unlock(&_lock);
    return value;
}

/// Intentionally main-queue-safe (NO AQSBEnterBridge): Task cancellation
/// handlers frequently run on @MainActor and must wake blocked XPC waits
/// immediately without aborting the process.
- (void)cancel {
    os_unfair_lock_lock(&_lock);
    _cancelled = YES;
    xpc_connection_t active = _activeConnection;
    _activeConnection = nil;
    os_unfair_lock_unlock(&_lock);
    if (active) {
        xpc_connection_cancel(active);
    }
}

/// Attaches `connection` to this token. Returns NO (and cancels `connection`)
/// if the token was already cancelled.
- (BOOL)attachConnection:(xpc_connection_t)connection {
    os_unfair_lock_lock(&_lock);
    BOOL alreadyCancelled = _cancelled;
    if (!alreadyCancelled) {
        _activeConnection = connection;
    }
    os_unfair_lock_unlock(&_lock);
    if (alreadyCancelled) {
        xpc_connection_cancel(connection);
        return NO;
    }
    return YES;
}

- (void)detachConnection:(xpc_connection_t)connection {
    os_unfair_lock_lock(&_lock);
    if (_activeConnection == connection) {
        _activeConnection = nil;
    }
    os_unfair_lock_unlock(&_lock);
}

@end

// MARK: - Lock-boxed XPC reply (race-free after timeout)

@interface AQSBAXReplyBox : NSObject
@end

@implementation AQSBAXReplyBox {
    os_unfair_lock _lock;
    BOOL _timedOut;
    xpc_object_t _reply;
    BOOL _isPeerError;
    BOOL _isInterrupted;
    NSString *_errorDescription;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (void)deliverReply:(xpc_object_t)reply semaphore:(dispatch_semaphore_t)semaphore {
    os_unfair_lock_lock(&_lock);
    if (!_timedOut) {
        if (xpc_get_type(reply) == XPC_TYPE_ERROR) {
            _isPeerError = YES;
            _isInterrupted = (reply == XPC_ERROR_CONNECTION_INTERRUPTED);
            const char *desc = xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION);
            _errorDescription = desc ? @(desc) : @"XPC connection error";
        } else {
            _reply = reply;
        }
    }
    os_unfair_lock_unlock(&_lock);
    dispatch_semaphore_signal(semaphore);
}

- (BOOL)claimReply:(xpc_object_t _Nullable *_Nonnull)outReply
       isPeerError:(BOOL *)outPeerError
     isInterrupted:(BOOL *)outInterrupted
  errorDescription:(NSString *_Nullable *_Nonnull)outDescription
          didReply:(BOOL)didReply {
    os_unfair_lock_lock(&_lock);
    if (!didReply) {
        _timedOut = YES;
        os_unfair_lock_unlock(&_lock);
        return NO;
    }
    *outReply = _reply;
    *outPeerError = _isPeerError;
    *outInterrupted = _isInterrupted;
    *outDescription = _errorDescription;
    os_unfair_lock_unlock(&_lock);
    return YES;
}

@end

// MARK: - Plain value node & snapshot

@implementation AQSBAccessibilityNode

- (instancetype)initWithPID:(int32_t)pid
                   objectID:(uint64_t)objectID
                   hasFrame:(BOOL)hasFrame
                      frame:(CGRect)frame
                   roleCode:(NSInteger)roleCode
                subroleCode:(NSInteger)subroleCode
            isRemoteElement:(BOOL)isRemoteElement
                      label:(nullable NSString *)label
                      value:(nullable NSString *)value
                 identifier:(nullable NSString *)identifier
                placeholder:(nullable NSString *)placeholder
                   helpText:(nullable NSString *)helpText
            roleDescription:(nullable NSString *)roleDescription
                     traits:(uint64_t)traits
                    enabled:(BOOL)enabled
                    focused:(BOOL)focused
                   selected:(BOOL)selected
                   expanded:(BOOL)expanded
                     secure:(BOOL)secure
                   children:(NSArray<AQSBAccessibilityNode *> *)children {
    if ((self = [super init])) {
        _pid = pid;
        _objectID = objectID;
        _hasFrame = hasFrame;
        _frame = frame;
        _roleCode = roleCode;
        _subroleCode = subroleCode;
        _isRemoteElement = isRemoteElement;
        _label = [label copy];
        _value = [value copy];
        _identifier = [identifier copy];
        _placeholder = [placeholder copy];
        _helpText = [helpText copy];
        _roleDescription = [roleDescription copy];
        _traits = traits;
        _enabled = enabled;
        _focused = focused;
        _selected = selected;
        _expanded = expanded;
        _secure = secure;
        _children = [children copy];
    }
    return self;
}

@end

@implementation AQSBAccessibilitySnapshot

- (instancetype)initWithRoots:(NSArray<AQSBAccessibilityNode *> *)roots
                 visitedCount:(NSUInteger)visitedCount
                    truncated:(BOOL)truncated
          elapsedMilliseconds:(double)elapsedMilliseconds {
    if ((self = [super init])) {
        _roots = [roots copy];
        _visitedCount = visitedCount;
        _truncated = truncated;
        _elapsedMilliseconds = elapsedMilliseconds;
    }
    return self;
}

@end

// MARK: - BFS node builder & queue entry

@interface AQSBMutableAXNode : NSObject
@property (nonatomic) int32_t pid;
@property (nonatomic) uint64_t objectID;
@property (nonatomic) BOOL hasFrame;
@property (nonatomic) CGRect frame;
@property (nonatomic) NSInteger roleCode;
@property (nonatomic) NSInteger subroleCode;
@property (nonatomic) BOOL isRemoteElement;
@property (nonatomic, copy, nullable) NSString *label;
@property (nonatomic, copy, nullable) NSString *value;
@property (nonatomic, copy, nullable) NSString *identifier;
@property (nonatomic, copy, nullable) NSString *placeholder;
@property (nonatomic, copy, nullable) NSString *helpText;
@property (nonatomic, copy, nullable) NSString *roleDescription;
@property (nonatomic) uint64_t traits;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL focused;
@property (nonatomic) BOOL selected;
@property (nonatomic) BOOL expanded;
@property (nonatomic) BOOL secure;
@property (nonatomic, strong) NSMutableArray<AQSBMutableAXNode *> *mutableChildren;
- (AQSBAccessibilityNode *)freeze;
@end

@implementation AQSBMutableAXNode

- (instancetype)init {
    if ((self = [super init])) {
        _mutableChildren = [NSMutableArray array];
    }
    return self;
}

- (AQSBAccessibilityNode *)freeze {
    NSMutableArray<AQSBAccessibilityNode *> *frozenChildren = [NSMutableArray arrayWithCapacity:_mutableChildren.count];
    for (AQSBMutableAXNode *child in _mutableChildren) {
        [frozenChildren addObject:[child freeze]];
    }
    return [[AQSBAccessibilityNode alloc] initWithPID:_pid
                                             objectID:_objectID
                                             hasFrame:_hasFrame
                                                frame:_frame
                                             roleCode:_roleCode
                                          subroleCode:_subroleCode
                                      isRemoteElement:_isRemoteElement
                                                label:_label
                                                value:_value
                                           identifier:_identifier
                                          placeholder:_placeholder
                                             helpText:_helpText
                                      roleDescription:_roleDescription
                                               traits:_traits
                                              enabled:_enabled
                                              focused:_focused
                                             selected:_selected
                                             expanded:_expanded
                                               secure:_secure
                                             children:frozenChildren];
}

@end

@interface AQSBAXQueueItem : NSObject
@property (nonatomic, strong) id translation;
@property (nonatomic) NSUInteger depth;
@property (nonatomic, weak, nullable) AQSBMutableAXNode *parent;
@property (nonatomic) BOOL inheritedSecure;
@end

@implementation AQSBAXQueueItem
@end

// MARK: - Wire & value coercion helpers

static xpc_object_t _Nullable AQSBAXEncodeRequest(id request, NSError **error) {
    __block NSData *archived = nil;
    __block NSError *archiveError = nil;
    if (!AQSBGuarded(@"NSKeyedArchiver(AXPTranslatorRequest)", error, ^{
            NSError *inner = nil;
            archived = [NSKeyedArchiver archivedDataWithRootObject:request requiringSecureCoding:YES error:&inner];
            archiveError = inner;
        })) {
        return nil;
    }
    if (!archived) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorSendFailed, @"failed to archive AXPTranslatorRequest", archiveError);
        }
        return nil;
    }
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_data(payload, kRequestKey, archived.bytes, archived.length);
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(message, kPayloadClassNameKey, "AXPTranslatorRequest");
    xpc_dictionary_set_value(message, kPayloadKey, payload);
    return message;
}

static id<AQSBAXPTranslatorResponse> _Nullable AQSBAXDecodeResponse(xpc_object_t reply,
                                                                    AQSBAXPClasses classes,
                                                                    NSSet<Class> *allowedClasses,
                                                                    NSError **error) {
    if (!reply || xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
        return nil;
    }
    const char *className = xpc_dictionary_get_string(reply, kPayloadClassNameKey);
    if (!className || strcmp(className, "AXPTranslatorResponse") != 0) {
        return nil;
    }
    xpc_object_t payload = xpc_dictionary_get_value(reply, kPayloadKey);
    if (!payload || xpc_get_type(payload) != XPC_TYPE_DICTIONARY) {
        return nil;
    }
    size_t length = 0;
    const void *bytes = xpc_dictionary_get_data(payload, kResponseKey, &length);
    if (!bytes || length == 0) {
        return nil;
    }
    NSData *data = [NSData dataWithBytes:bytes length:length];
    __block id decoded = nil;
    __block NSError *unarchiveError = nil;
    if (!AQSBGuarded(@"NSKeyedUnarchiver(AXPTranslatorResponse)", error, ^{
            NSError *inner = nil;
            decoded = [NSKeyedUnarchiver unarchivedObjectOfClasses:allowedClasses fromData:data error:&inner];
            unarchiveError = inner;
        })) {
        return nil;
    }
    if (!decoded || ![decoded isKindOfClass:classes.responseClass]) {
        if (error && unarchiveError) {
            *error = AQSBMakeError(AQSBErrorAPIUnavailable, @"failed to decode AXPTranslatorResponse", unarchiveError);
        }
        return nil;
    }
    return (id<AQSBAXPTranslatorResponse>)decoded;
}

static NSString *_Nullable AQSBCoerceString(id _Nullable object, BOOL allowNumber) {
    if (!object || object == [NSNull null]) {
        return nil;
    }
    if ([object isKindOfClass:[NSString class]]) {
        return (NSString *)object;
    }
    if ([object isKindOfClass:[NSAttributedString class]]) {
        return [(NSAttributedString *)object string];
    }
    if (allowNumber && [object isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)object stringValue];
    }
    return nil;
}

static BOOL AQSBExtractSanitizedRect(id _Nullable object, CGRect *outRect) {
    if (!object || ![object isKindOfClass:[NSValue class]]) {
        return NO;
    }
    NSValue *value = (NSValue *)object;
    const char *type = value.objCType;
    if (!type || (strcmp(type, @encode(CGRect)) != 0 && strcmp(type, @encode(NSRect)) != 0)) {
        return NO;
    }
    __block CGRect rect = CGRectZero;
    BOOL ok = AQSBGuarded(@"-[NSValue getValue:size:]", NULL, ^{
        [value getValue:&rect size:sizeof(CGRect)];
    });
    if (!ok || CGRectIsNull(rect) || CGRectIsInfinite(rect)) {
        return NO;
    }
    if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y) ||
        !isfinite(rect.size.width) || !isfinite(rect.size.height)) {
        return NO;
    }
    if (rect.size.width < 0 || rect.size.height < 0) {
        return NO;
    }
    *outRect = rect;
    return YES;
}

// MARK: - AQSBAccessibility

@implementation AQSBAccessibility {
    NSString *_udid;
    NSString *_deviceSetPath;
    NSString *_developerDir;
}

- (instancetype)initWithUDID:(NSString *)udid
               deviceSetPath:(nullable NSString *)deviceSetPath
                developerDir:(NSString *)developerDir {
    if ((self = [super init])) {
        _udid = [udid copy];
        _deviceSetPath = [deviceSetPath copy];
        _developerDir = [developerDir copy];
    }
    return self;
}

- (nullable xpc_connection_t)openConnectionWithReplyQueue:(dispatch_queue_t)replyQueue error:(NSError **)error {
    id<AQSBSimDevice> device = AQSBResolveDevice(_udid, _deviceSetPath, _developerDir, YES, error);
    if (!device) {
        return nil;
    }
    __block mach_port_t port = MACH_PORT_NULL;
    __block NSError *lookupError = nil;
    if (!AQSBGuarded(@"-[SimDevice lookup:error:]", error, ^{
            NSError *inner = nil;
            port = [device lookup:@(kAccessibilityService) error:&inner];
            lookupError = inner;
        })) {
        return nil;
    }
    if (port == MACH_PORT_NULL) {
        if (error) {
            NSString *detail = ([lookupError.domain isEqualToString:kSimErrorDomain] && lookupError.code == kSimErrorServiceUnsupported)
                ? @"the simulator runtime does not vend com.apple.CoreSimulator.accessibility"
                : [NSString stringWithFormat:@"%s lookup failed", kAccessibilityService];
            *error = AQSBMakeError(AQSBErrorServiceLookupFailed, detail, lookupError);
        }
        return nil;
    }

    xpc_connection_t connection = AQSBCreateSimulatorXPCConnection(port, error);
    if (!connection) {
        return nil;
    }
    xpc_connection_set_target_queue(connection, replyQueue);
    // Ignore unsolicited notifications pushed by CoreSimulatorBridge (idb).
    xpc_connection_set_event_handler(connection, ^(__unused xpc_object_t event) {});
    xpc_connection_resume(connection);
    return connection;
}

- (nullable id<AQSBAXPTranslatorResponse>)sendRequest:(id)request
                                         onConnection:(xpc_connection_t)connection
                                           replyQueue:(dispatch_queue_t)replyQueue
                                              timeout:(NSTimeInterval)timeout
                                              classes:(AQSBAXPClasses)classes
                                       allowedClasses:(NSSet<Class> *)allowedClasses
                                          cancelToken:(nullable AQSBAccessibilityCancelToken *)cancelToken
                                        isInterrupted:(BOOL *)outInterrupted
                                                error:(NSError **)error {
    if (outInterrupted) {
        *outInterrupted = NO;
    }
    if (cancelToken.isCancelled) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorCancelled, @"accessibility read was cancelled", nil);
        }
        return nil;
    }
    xpc_object_t message = AQSBAXEncodeRequest(request, error);
    if (!message) {
        return nil;
    }

    AQSBAXReplyBox *box = [AQSBAXReplyBox new];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    xpc_connection_send_message_with_reply(connection, message, replyQueue, ^(xpc_object_t reply) {
        [box deliverReply:reply semaphore:sem];
    });

    BOOL didReply = (dispatch_semaphore_wait(sem, AQSBAXDeadline(timeout)) == 0);
    xpc_object_t reply = nil;
    BOOL isPeerError = NO;
    BOOL interrupted = NO;
    NSString *peerDesc = nil;
    BOOL claimed = [box claimReply:&reply
                       isPeerError:&isPeerError
                     isInterrupted:&interrupted
                  errorDescription:&peerDesc
                          didReply:didReply];
    if (cancelToken.isCancelled) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorCancelled, @"accessibility read was cancelled", nil);
        }
        return nil;
    }
    if (!claimed) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorTimedOut,
                                   [NSString stringWithFormat:@"accessibility service did not reply within %.1f s", timeout],
                                   nil);
        }
        return nil;
    }
    if (isPeerError) {
        if (outInterrupted) {
            *outInterrupted = interrupted;
        }
        if (error) {
            *error = AQSBMakeError(AQSBErrorSendFailed,
                                   [NSString stringWithFormat:@"accessibility XPC error: %@", peerDesc ?: @"unknown"],
                                   nil);
        }
        return nil;
    }
    return AQSBAXDecodeResponse(reply, classes, allowedClasses, error);
}

- (nullable id)buildRequestWithType:(uint64_t)requestType
                        translation:(nullable id)translation
                         parameters:(NSDictionary *)parameters
                            classes:(AQSBAXPClasses)classes
                              error:(NSError **)error {
    __block id<AQSBAXPTranslatorRequest> req = nil;
    if (!AQSBGuarded(@"AXPTranslatorRequest creation", error, ^{
            req = [(id<AQSBAXPTranslatorRequestClass>)classes.requestClass requestWithTranslation:translation];
            if (req) {
                req.requestType = requestType;
                req.clientType = kAXPClientTypeNoClient;
                req.parameters = parameters;
            }
        })) {
        return nil;
    }
    if (!req) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorAPIUnavailable, @"AXPTranslatorRequest.requestWithTranslation: returned nil", nil);
        }
        return nil;
    }
    return req;
}

- (nullable AQSBAccessibilitySnapshot *)readFrontmostTreeWithDisplayID:(uint32_t)displayID
                                                              maxDepth:(NSUInteger)maxDepth
                                                              maxNodes:(NSUInteger)maxNodes
                                                        elementTimeout:(NSTimeInterval)elementTimeout
                                                          queryTimeout:(NSTimeInterval)queryTimeout
                                                           cancelToken:(nullable AQSBAccessibilityCancelToken *)cancelToken
                                                                 error:(NSError **)error {
    AQSBEnterBridge();

    double startedMS = AQSBNowMS();
    NSTimeInterval clampedElementTimeout = MAX(0.2, MIN(10.0, elementTimeout));
    NSTimeInterval clampedQueryTimeout = MAX(0.5, MIN(30.0, queryTimeout));
    NSUInteger clampedMaxDepth = MIN(maxDepth, (NSUInteger)64);
    NSUInteger clampedMaxNodes = MAX((NSUInteger)1, MIN(maxNodes, (NSUInteger)5000));

    AQSBAXPClasses classes;
    if (!AQSBLoadAXPClasses(&classes, error)) {
        return nil;
    }
    if (cancelToken.isCancelled) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorCancelled, @"accessibility read was cancelled", nil);
        }
        return nil;
    }

    NSSet<Class> *allowedClasses = AQSBAllowedAXPResponseClasses(classes);
    dispatch_queue_t replyQueue = dispatch_queue_create("com.devicehubpro.simbridge.ax-reply", DISPATCH_QUEUE_SERIAL);

    // Retry once if CoreSimulatorBridge interrupts the initial root lookup.
    xpc_connection_t connection = nil;
    id<AQSBAXPTranslatorResponse> rootResponse = nil;
    for (int attempt = 0; attempt < 2; attempt++) {
        NSError *connError = nil;
        connection = [self openConnectionWithReplyQueue:replyQueue error:&connError];
        if (!connection) {
            if (error) {
                *error = connError;
            }
            return nil;
        }
        if (cancelToken && ![cancelToken attachConnection:connection]) {
            if (error) {
                *error = AQSBMakeError(AQSBErrorCancelled, @"accessibility read was cancelled", nil);
            }
            return nil;
        }

        __block id emptyTranslation = nil;
        NSError *transError = nil;
        if (!AQSBGuarded(@"+[AXPTranslationObject new]", &transError, ^{
                emptyTranslation = [classes.translationClass new];
            })) {
            [cancelToken detachConnection:connection];
            xpc_connection_cancel(connection);
            if (error) {
                *error = transError;
            }
            return nil;
        }

        NSError *reqError = nil;
        id rootReq = [self buildRequestWithType:kAXPRequestFrontmostApplication
                                    translation:emptyTranslation
                                     parameters:@{ @"displayId": @(displayID) }
                                        classes:classes
                                          error:&reqError];
        if (!rootReq) {
            [cancelToken detachConnection:connection];
            xpc_connection_cancel(connection);
            if (error) {
                *error = reqError;
            }
            return nil;
        }

        NSTimeInterval remaining = clampedQueryTimeout - (AQSBNowMS() - startedMS) / 1000.0;
        if (remaining <= 0) {
            [cancelToken detachConnection:connection];
            xpc_connection_cancel(connection);
            if (error) {
                *error = AQSBMakeError(AQSBErrorTimedOut, @"accessibility query timed out before root lookup", nil);
            }
            return nil;
        }

        BOOL interrupted = NO;
        NSError *sendError = nil;
        rootResponse = [self sendRequest:rootReq
                            onConnection:connection
                              replyQueue:replyQueue
                                 timeout:MIN(clampedElementTimeout, remaining)
                                 classes:classes
                          allowedClasses:allowedClasses
                             cancelToken:cancelToken
                           isInterrupted:&interrupted
                                   error:&sendError];
        if (rootResponse) {
            break;
        }
        [cancelToken detachConnection:connection];
        xpc_connection_cancel(connection);
        connection = nil;
        if (interrupted && attempt == 0 && !cancelToken.isCancelled) {
            continue;
        }
        if (error) {
            *error = sendError ?: AQSBMakeError(AQSBErrorSendFailed, @"accessibility root lookup returned no response", nil);
        }
        return nil;
    }

    // Guarantee connection teardown on every exit path from here on.
    AQSBAccessibilitySnapshot *snapshot = nil;
    @try {
        __block id rootResult = nil;
        if (!AQSBGuarded(@"-[AXPTranslatorResponse resultData]", error, ^{
                rootResult = rootResponse.resultData;
            })) {
            return nil;
        }

        NSMutableArray *rootTranslations = [NSMutableArray array];
        if ([rootResult isKindOfClass:classes.translationClass]) {
            [rootTranslations addObject:rootResult];
        } else if ([rootResult isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)rootResult) {
                if ([item isKindOfClass:classes.translationClass]) {
                    [rootTranslations addObject:item];
                }
            }
        }

        if (rootTranslations.count == 0) {
            snapshot = [[AQSBAccessibilitySnapshot alloc] initWithRoots:@[]
                                                           visitedCount:0
                                                              truncated:NO
                                                    elapsedMilliseconds:AQSBNowMS() - startedMS];
            return snapshot;
        }

        NSArray<NSNumber *> *attributesWithChildren = @[
            @(kAXPAttrFrame), @(kAXPAttrChildren), @(kAXPAttrRole), @(kAXPAttrSubrole),
            @(kAXPAttrIsRemoteElement), @(kAXPAttrLabel), @(kAXPAttrValue), @(kAXPAttrIdentifier),
            @(kAXPAttrPlaceholderValue), @(kAXPAttrHelp), @(kAXPAttrIsEnabled), @(kAXPAttrIsFocused),
            @(kAXPAttrIsSelected), @(kAXPAttrExpanded), @(kAXPAttrTraits), @(kAXPAttrRoleDescription),
        ];
        NSArray<NSNumber *> *attributesLeaf = @[
            @(kAXPAttrFrame), @(kAXPAttrRole), @(kAXPAttrSubrole), @(kAXPAttrIsRemoteElement),
            @(kAXPAttrLabel), @(kAXPAttrValue), @(kAXPAttrIdentifier), @(kAXPAttrPlaceholderValue),
            @(kAXPAttrHelp), @(kAXPAttrIsEnabled), @(kAXPAttrIsFocused), @(kAXPAttrIsSelected),
            @(kAXPAttrExpanded), @(kAXPAttrTraits), @(kAXPAttrRoleDescription),
        ];

        NSMutableArray<AQSBMutableAXNode *> *rootBuilders = [NSMutableArray arrayWithCapacity:rootTranslations.count];
        NSMutableArray<AQSBAXQueueItem *> *queue = [NSMutableArray arrayWithCapacity:64];
        NSUInteger queueHead = 0;
        for (id rootTrans in rootTranslations) {
            AQSBAXQueueItem *item = [AQSBAXQueueItem new];
            item.translation = rootTrans;
            item.depth = 0;
            item.parent = nil;
            item.inheritedSecure = NO;
            [queue addObject:item];
        }

        NSMutableSet<NSString *> *visited = [NSMutableSet setWithCapacity:128];
        NSUInteger visitedCount = 0;
        BOOL truncated = NO;

        while (queueHead < queue.count) {
            if (cancelToken.isCancelled) {
                if (error) {
                    *error = AQSBMakeError(AQSBErrorCancelled, @"accessibility read was cancelled", nil);
                }
                return nil;
            }
            if (visitedCount >= clampedMaxNodes) {
                truncated = YES;
                break;
            }
            NSTimeInterval remaining = clampedQueryTimeout - (AQSBNowMS() - startedMS) / 1000.0;
            if (remaining <= 0) {
                if (visitedCount > 0) {
                    truncated = YES;
                    break;
                }
                if (error) {
                    *error = AQSBMakeError(AQSBErrorTimedOut,
                                           [NSString stringWithFormat:@"accessibility query exceeded %.1f s budget", clampedQueryTimeout],
                                           nil);
                }
                return nil;
            }

            AQSBAXQueueItem *current = queue[queueHead++];
            __block int32_t nodePID = 0;
            __block uint64_t nodeObjectID = 0;
            if (!AQSBGuarded(@"AXPTranslationObject identity", NULL, ^{
                    id<AQSBAXPTranslationObject> obj = current.translation;
                    nodePID = obj.pid;
                    nodeObjectID = obj.objectID;
                })) {
                continue;
            }

            // Only deduplicate elements with a real non-zero objectID (synthetic 0 nodes stay distinct).
            if (nodeObjectID != 0) {
                NSString *key = [NSString stringWithFormat:@"%d:%llu", nodePID, nodeObjectID];
                if ([visited containsObject:key]) {
                    continue;
                }
                [visited addObject:key];
            }

            BOOL askChildren = (current.depth < clampedMaxDepth);
            NSArray<NSNumber *> *attrs = askChildren ? attributesWithChildren : attributesLeaf;
            NSError *reqError = nil;
            id nodeReq = [self buildRequestWithType:kAXPRequestMultipleAttribute
                                        translation:current.translation
                                         parameters:@{ @"attributes": attrs }
                                            classes:classes
                                              error:&reqError];
            if (!nodeReq) {
                if (visitedCount == 0 && error) {
                    *error = reqError;
                    return nil;
                }
                continue;
            }

            BOOL interrupted = NO;
            NSError *sendError = nil;
            id<AQSBAXPTranslatorResponse> resp = [self sendRequest:nodeReq
                                                      onConnection:connection
                                                        replyQueue:replyQueue
                                                           timeout:MIN(clampedElementTimeout, remaining)
                                                           classes:classes
                                                    allowedClasses:allowedClasses
                                                       cancelToken:cancelToken
                                                     isInterrupted:&interrupted
                                                             error:&sendError];
            if (!resp) {
                if (cancelToken.isCancelled) {
                    if (error) {
                        *error = sendError ?: AQSBMakeError(AQSBErrorCancelled, @"accessibility read was cancelled", nil);
                    }
                    return nil;
                }
                if (visitedCount == 0) {
                    if (error) {
                        *error = sendError ?: AQSBMakeError(AQSBErrorTimedOut, @"accessibility root attribute read failed", nil);
                    }
                    return nil;
                }
                // Partial tree available: stop cleanly and mark truncated rather than throwing away visited roots.
                truncated = YES;
                break;
            }

            __block id rawAnswer = nil;
            if (!AQSBGuarded(@"-[AXPTranslatorResponse resultData]", NULL, ^{
                    rawAnswer = resp.resultData;
                })) {
                continue;
            }
            NSDictionary *dict = [rawAnswer isKindOfClass:[NSDictionary class]] ? (NSDictionary *)rawAnswer : nil;

            AQSBMutableAXNode *builder = [AQSBMutableAXNode new];
            builder.pid = nodePID;
            builder.objectID = nodeObjectID;

            CGRect parsedRect = CGRectZero;
            if (AQSBExtractSanitizedRect(dict[@(kAXPAttrFrame)], &parsedRect)) {
                builder.hasFrame = YES;
                builder.frame = parsedRect;
            }
            id roleObj = dict[@(kAXPAttrRole)];
            if ([roleObj isKindOfClass:[NSNumber class]]) {
                builder.roleCode = [(NSNumber *)roleObj integerValue];
            }
            id subroleObj = dict[@(kAXPAttrSubrole)];
            if ([subroleObj isKindOfClass:[NSNumber class]]) {
                builder.subroleCode = [(NSNumber *)subroleObj integerValue];
            }
            id remoteObj = dict[@(kAXPAttrIsRemoteElement)];
            if ([remoteObj isKindOfClass:[NSNumber class]]) {
                builder.isRemoteElement = [(NSNumber *)remoteObj boolValue];
            }
            id traitsObj = dict[@(kAXPAttrTraits)];
            if ([traitsObj isKindOfClass:[NSNumber class]]) {
                builder.traits = [(NSNumber *)traitsObj unsignedLongLongValue];
            }
            id enabledObj = dict[@(kAXPAttrIsEnabled)];
            builder.enabled = [enabledObj isKindOfClass:[NSNumber class]] ? [(NSNumber *)enabledObj boolValue] : YES;
            id focusedObj = dict[@(kAXPAttrIsFocused)];
            builder.focused = [focusedObj isKindOfClass:[NSNumber class]] ? [(NSNumber *)focusedObj boolValue] : NO;
            id selectedObj = dict[@(kAXPAttrIsSelected)];
            builder.selected = [selectedObj isKindOfClass:[NSNumber class]] ? [(NSNumber *)selectedObj boolValue] : NO;
            id expandedObj = dict[@(kAXPAttrExpanded)];
            builder.expanded = [expandedObj isKindOfClass:[NSNumber class]] ? [(NSNumber *)expandedObj boolValue] : NO;

            BOOL isSecure = current.inheritedSecure || (builder.subroleCode == kAXPSubroleSecureTextField);
            builder.secure = isSecure;

            builder.label = AQSBCoerceString(dict[@(kAXPAttrLabel)], NO);
            NSString *rawValue = AQSBCoerceString(dict[@(kAXPAttrValue)], YES);
            if (isSecure) {
                builder.value = (rawValue.length > 0) ? @"[redacted]" : nil;
            } else {
                builder.value = rawValue;
            }
            builder.identifier = AQSBCoerceString(dict[@(kAXPAttrIdentifier)], NO);
            builder.placeholder = AQSBCoerceString(dict[@(kAXPAttrPlaceholderValue)], NO);
            builder.helpText = AQSBCoerceString(dict[@(kAXPAttrHelp)], NO);
            builder.roleDescription = AQSBCoerceString(dict[@(kAXPAttrRoleDescription)], NO);

            if (current.parent) {
                [current.parent.mutableChildren addObject:builder];
            } else {
                [rootBuilders addObject:builder];
            }
            visitedCount += 1;

            if (askChildren) {
                id rawChildren = dict[@(kAXPAttrChildren)];
                if ([rawChildren isKindOfClass:[NSArray class]]) {
                    for (id child in (NSArray *)rawChildren) {
                        if ([child isKindOfClass:classes.translationClass]) {
                            AQSBAXQueueItem *next = [AQSBAXQueueItem new];
                            next.translation = child;
                            next.depth = current.depth + 1;
                            next.parent = builder;
                            next.inheritedSecure = isSecure;
                            [queue addObject:next];
                        }
                    }
                }
            }
        }

        NSMutableArray<AQSBAccessibilityNode *> *frozenRoots = [NSMutableArray arrayWithCapacity:rootBuilders.count];
        for (AQSBMutableAXNode *rootBuilder in rootBuilders) {
            [frozenRoots addObject:[rootBuilder freeze]];
        }
        snapshot = [[AQSBAccessibilitySnapshot alloc] initWithRoots:frozenRoots
                                                       visitedCount:visitedCount
                                                          truncated:truncated
                                                elapsedMilliseconds:AQSBNowMS() - startedMS];
        return snapshot;
    } @finally {
        if (connection) {
            [cancelToken detachConnection:connection];
            xpc_connection_cancel(connection);
        }
    }
}

@end
