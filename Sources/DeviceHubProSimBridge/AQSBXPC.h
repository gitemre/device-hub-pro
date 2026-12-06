// Shared libxpc simulator transport helpers for AQSBHID and AQSBAccessibility.
//
// Nothing here is linked: xpc_endpoint_create_mach_port_4sim and
// xpc_connection_enable_sim2host_4sim are resolved once with dlsym.

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <xpc/xpc.h>

#import "AQSBPrivateAPI.h"

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    AQSBEndpointCreateMachPort4SimFn _Nullable endpointFromPort;
    AQSBConnectionEnableSim2Host4SimFn _Nullable enableSim2Host;
} AQSBXPCSimSymbols;

/// Resolves the two libxpc simulator entry points once per process.
/// Returns YES when both are present.
BOOL AQSBLookUpXPCSimSymbols(AQSBXPCSimSymbols *symbols);

/// Wraps `port` (a send right returned by `-[SimDevice lookup:error:]`) into a
/// sim2host XPC connection. Always consumes or deallocates `port`, even on
/// failure. The returned connection is NOT yet resumed; the caller must install
/// an event handler and call `xpc_connection_resume`.
xpc_connection_t _Nullable AQSBCreateSimulatorXPCConnection(mach_port_t port,
                                                            NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
