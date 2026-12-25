// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>
#import <xpc/xpc.h>

// RunningBoardServices and BaseBoard interfaces on 24B156.
@protocol RuntimeDurationAttribute
- (NSUInteger)startPolicy;
- (NSUInteger)endPolicy;
- (NSTimeInterval)invalidationDuration;
- (NSTimeInterval)warningDuration;
@end

@protocol RuntimeResourceAttribute
- (BOOL)preventsSuspension;
- (NSInteger)band;
- (NSUInteger)percentage;
- (NSTimeInterval)duration;
- (NSUInteger)violationPolicy;
@end

@protocol RuntimeLegacyAttribute
- (NSUInteger)reason;
- (NSUInteger)flags;
@end

@protocol RuntimeMonitorConfiguration
- (uint64_t)identifier;
- (BOOL)matchesProcess:(id)process;
@end

@interface NSObject (BoardInterfaces)
+ (id)stateWithProcess:(id)process;
- (void)setTaskState:(uint8_t)state;
+ (id)exitContextForNamespace:(unsigned int)ns code:(uint64_t)code wait4Status:(int)status;
+ (id)messageForMethod:(SEL)method varguments:(id)first, ...;
- (void)sendToConnection:(xpc_connection_t)connection;
- (void)sendToConnection:(xpc_connection_t)connection completion:(void (^)(id))completion;
+ (id)tokenFromAuditToken:(audit_token_t)token;
+ (id)tokenFromXPCConnection:(xpc_connection_t)connection;
- (pid_t)pid;
- (pid_t)rbs_pid;
- (id)instance;
- (void)setValue:(id)value;
- (NSString *)processName:(id)identifier;
- (id)infoPlistResultForInstance:(id)instance forKeys:(NSArray *)keys error:(NSError **)error;
+ (id)identifierWithPid:(pid_t)pid;
+ (id)identityForEmbeddedApplicationIdentifier:(NSString *)bundle auid:(uid_t)uid;
+ (id)identityForDaemonJobLabel:(NSString *)label;
+ (id)identityForExecutablePath:(NSString *)path pid:(pid_t)pid auid:(uid_t)uid;
+ (id)instanceWithIdentifier:(id)identifier identity:(id)identity;
- (id)initWithInstance:(id)instance auditToken:(id)token bundleData:(id)bundle
           manageFlags:(unsigned char)flags beforeTranslocationBundlePath:(NSString *)before
        executablePath:(NSString *)path cache:(BOOL)cache;
+ (id)handleForKey:(uint64_t)key fetchIfNeeded:(BOOL)fetch;
- (void)fullEncode:(id)coder forKey:(NSString *)key;
- (void)setManagedEndpointByLaunchIdentifier:(NSDictionary *)endpoints;
- (void)setHandle:(id)handle;
- (void)setAssertionIdentifiersByOldIdentifier:(NSDictionary *)ids;
- (id)assertionDescriptors;
- (id)savedEndowments;
- (void)setAssertionErrorsByOldIdentifier:(NSDictionary *)errors;
+ (id)coderWithMessage:(xpc_object_t)message;
- (void)_finishCoding;
- (void)encodeObject:(id)value forKey:(NSString *)key;
- (void)encodeDictionary:(id)value forKey:(NSString *)key;
- (id)_initWithName:(NSString *)name nonLaunching:(BOOL)nonLaunching port:(id)port;
- (void)encodeCollection:(id)value forKey:(NSString *)key;
- (id)decodeObjectOfClass:(Class)cls forKey:(NSString *)key;
+ (id)untrackedRunningStateforProcess:(id)process;
- (BOOL)matchesProcess:(id)process;
+ (id)currentProcess;
+ (id)predicateMatchingIdentifier:(id)identifier;
+ (id)handleForPredicate:(id)predicate error:(NSError **)error;
+ (NSArray *)statesForPredicate:(id)predicate withDescriptor:(id)descriptor error:(NSError **)error;
- (NSString *)domain;
- (NSString *)name;
- (id)target;
- (NSArray *)attributes;
+ (id)identifierWithClientPid:(pid_t)pid;
- (id)sourceEnvironment;
- (id)endowmentNamespace;
- (id)encodedEndowment;
- (id)endowment;
- (id)key;
- (id)environment;
- (id)_initWithNamespace:(id)name environment:(id)environment encodedEndowment:(id)data;
- (void)setEndowmentInfos:(NSSet *)infos;
- (void)setEndowmentNamespaces:(NSSet *)names;
- (id)process;
- (id)context;
- (pid_t)hostPid;
- (id)extensionIdentity;
- (NSString *)xpcServiceIdentifier;
- (NSSet *)managedEndpointLaunchIdentifiers;
- (id)explanation;
+ (id)targetWithProcessIdentity:(id)identity;
+ (id)descriptorWithIdentifier:(id)identifier target:(id)target explanation:(id)explanation attributes:(NSArray *)attributes;
- (id)identity;
- (NSString *)embeddedApplicationIdentifier;
- (void)setValues:(uint64_t)values;
- (audit_token_t)realToken;
- (audit_token_t)auditToken;
+ (id)sharedInstance;
- (id)captureStateForSubsystem:(id)subsystem error:(NSError **)error;
@end

