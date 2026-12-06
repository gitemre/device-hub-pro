#import "AQSBXPC.h"
#import "AQSBGuard.h"

#import <dlfcn.h>

#if !__has_feature(objc_arc)
#error "DeviceHubProSimBridge is written for ARC"
#endif

BOOL AQSBLookUpXPCSimSymbols(AQSBXPCSimSymbols *symbols) {
    static dispatch_once_t once;
    static AQSBXPCSimSymbols found;
    dispatch_once(&once, ^{
        found.endpointFromPort = (AQSBEndpointCreateMachPort4SimFn)dlsym(RTLD_DEFAULT, "xpc_endpoint_create_mach_port_4sim");
        found.enableSim2Host = (AQSBConnectionEnableSim2Host4SimFn)dlsym(RTLD_DEFAULT, "xpc_connection_enable_sim2host_4sim");
    });
    if (symbols) {
        *symbols = found;
    }
    return found.endpointFromPort != NULL && found.enableSim2Host != NULL;
}

xpc_connection_t AQSBCreateSimulatorXPCConnection(mach_port_t port, NSError **error) {
    AQSBXPCSimSymbols symbols;
    if (!AQSBLookUpXPCSimSymbols(&symbols)) {
        if (port != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), port);
        }
        if (error) {
            *error = AQSBMakeError(AQSBErrorAPIUnavailable,
                                   @"libxpc has no xpc_endpoint_create_mach_port_4sim / xpc_connection_enable_sim2host_4sim",
                                   nil);
        }
        return nil;
    }

    // The endpoint consumes the send right on success; deallocate explicitly on NULL.
    void *rawEndpoint = symbols.endpointFromPort(port, 0, 0);
    if (!rawEndpoint) {
        if (port != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), port);
        }
        if (error) {
            *error = AQSBMakeError(AQSBErrorServiceLookupFailed,
                                   @"xpc_endpoint_create_mach_port_4sim returned NULL",
                                   nil);
        }
        return nil;
    }

    xpc_endpoint_t endpoint = (__bridge_transfer xpc_endpoint_t)rawEndpoint;
    xpc_connection_t connection = xpc_connection_create_from_endpoint(endpoint);
    if (!connection) {
        if (error) {
            *error = AQSBMakeError(AQSBErrorServiceLookupFailed,
                                   @"xpc_connection_create_from_endpoint returned NULL",
                                   nil);
        }
        return nil;
    }

    // Without this the simulator service observes the peer but never a payload (idb).
    symbols.enableSim2Host((__bridge void *)connection);
    return connection;
}
