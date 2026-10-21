#import "HotspotBackend.h"
#import <CoreWLAN/CoreWLAN.h>
#import <dlfcn.h>

@protocol AARemoteSession <NSObject>
- (void)setDelegate:(id)delegate;
- (void)startBrowsing;
- (void)stopBrowsing;
- (void)enableRemoteHotspotForDevice:(id)device withCompletionHandler:(void (^)(id, NSError *))completion;
@end

@protocol AARemoteDevice <NSObject>
- (NSString *)deviceName;
- (NSString *)deviceIdentifier;
@end

@protocol AARemoteInfo <NSObject>
- (NSString *)name;
- (NSString *)password;
- (NSNumber *)channel;
@end

static BOOL AAMethod(Class cls, SEL selector, const char *result, NSArray<NSString *> *arguments) {
    NSMethodSignature *signature = [cls instanceMethodSignatureForSelector:selector];
    if (!signature || strcmp(signature.methodReturnType, result) != 0 ||
        signature.numberOfArguments != arguments.count + 2) return NO;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i + 2];
        if (arguments[i].length == 1 && [arguments[i] isEqualToString:@"@"] && type[0] == '@') continue;
        if (strcmp(type, arguments[i].UTF8String) != 0) return NO;
    }
    return YES;
}

@interface AASharingBackend : NSObject <AAHotspotBackend>
@property(strong) id<AARemoteSession> session;
@property(copy) void (^update)(NSArray<AATarget *> *);
@property(strong) CWInterface *interface;
@end

@implementation AASharingBackend
- (BOOL)startDiscovery:(void (^)(NSArray<AATarget *> *))update {
    if (!dlopen("/System/Library/PrivateFrameworks/Sharing.framework/Sharing", RTLD_NOW | RTLD_LOCAL)) return NO;
    Class cls = NSClassFromString(@"SFRemoteHotspotSession");
    if (!AAMethod(cls, @selector(setDelegate:), "v", @[@"@"]) ||
        !AAMethod(cls, @selector(startBrowsing), "v", @[]) ||
        !AAMethod(cls, @selector(stopBrowsing), "v", @[]) ||
        !AAMethod(cls, @selector(enableRemoteHotspotForDevice:withCompletionHandler:), "v", @[@"@", @"@?"])) return NO;
    self.update = update;
    self.session = [[cls alloc] init];
    if (!self.session) return NO;
    [self.session setDelegate:self];
    [self.session startBrowsing];
    return YES;
}

- (void)session:(id)session updatedFoundDevices:(NSArray *)devices {
    if (session != self.session) return;
    NSMutableArray<AATarget *> *targets = [NSMutableArray array];
    BOOL valid = [devices isKindOfClass:[NSArray class]];
    if (valid) for (id device in devices) {
        Class cls = [device class];
        if (!AAMethod(cls, @selector(deviceName), "@", @[]) ||
            !AAMethod(cls, @selector(deviceIdentifier), "@", @[])) { valid = NO; break; }
        id name = [(id<AARemoteDevice>)device deviceName];
        id identifier = [(id<AARemoteDevice>)device deviceIdentifier];
        if (![name isKindOfClass:[NSString class]] || ![identifier isKindOfClass:[NSString class]]) { valid = NO; break; }
        AATarget *target = [AATarget new];
        target.name = name;
        target.identifier = identifier;
        target.handle = device;
        [targets addObject:target];
    }
    NSArray<AATarget *> *snapshot = valid ? [targets copy] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{ self.update(snapshot); });
}

- (void)stopDiscovery { [self.session stopBrowsing]; }

- (void)activate:(AATarget *)target completion:(void (^)(AAConnectionInfo *))completion {
    [self.session enableRemoteHotspotForDevice:target.handle withCompletionHandler:^(id value, NSError *error) {
        AAConnectionInfo *info = nil;
        Class cls = [value class];
        if (!error && value && AAMethod(cls, @selector(name), "@", @[]) &&
            AAMethod(cls, @selector(password), "@", @[]) && AAMethod(cls, @selector(channel), "@", @[])) {
            id name = [(id<AARemoteInfo>)value name];
            id password = [(id<AARemoteInfo>)value password];
            id channel = [(id<AARemoteInfo>)value channel];
            if ([name isKindOfClass:[NSString class]] && [password isKindOfClass:[NSString class]] &&
                [channel isKindOfClass:[NSNumber class]]) {
                info = [AAConnectionInfo new];
                info.name = name;
                info.password = password;
                info.channel = channel;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(info); });
    }];
}

- (NSArray<AANetwork *> *)scan:(AAConnectionInfo *)info failed:(BOOL *)failed {
    self.interface = [CWWiFiClient sharedWiFiClient].interface;
    if (!self.interface) return nil;
    NSError *error = nil;
    NSSet<CWNetwork *> *found = [self.interface scanForNetworksWithName:info.name includeHidden:YES error:&error];
    *failed = error != nil;
    if (!found) return nil;
    NSMutableArray<AANetwork *> *networks = [NSMutableArray array];
    for (CWNetwork *network in found) {
        AANetwork *candidate = [AANetwork new];
        candidate.handle = network;
        candidate.secured = ![network supportsSecurity:kCWSecurityNone] &&
            ([network supportsSecurity:kCWSecurityWPA2Personal] ||
             [network supportsSecurity:kCWSecurityWPA3Personal] ||
             [network supportsSecurity:kCWSecurityWPA3Transition]);
        [networks addObject:candidate];
    }
    return networks;
}

- (BOOL)associate:(AANetwork *)network info:(AAConnectionInfo *)info {
    NSError *error = nil;
    BOOL associated = [self.interface associateToNetwork:network.handle password:info.password error:&error];
    return associated && !error;
}
@end

id<AAHotspotBackend> AAMakeBackend(void) { return [AASharingBackend new]; }
