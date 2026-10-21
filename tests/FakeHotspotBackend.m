#import "../native/HotspotBackend.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static NSString *scenario;
static void AATrace(const char *action) { fprintf(stderr, "action %s\n", action); fflush(stderr); }
static BOOL AAIs(NSString *value) { return [scenario isEqualToString:value]; }
static void AABlock(void) { for (;;) pause(); }

@interface AAFakeBackend : NSObject <AAHotspotBackend>
@end
@implementation AAFakeBackend
- (AATarget *)target:(NSString *)name identifier:(NSString *)identifier {
    AATarget *target = [AATarget new];
    target.name = name;
    target.identifier = identifier;
    target.handle = @"opaque-device";
    return target;
}
- (BOOL)startDiscovery:(void (^)(NSArray<AATarget *> *))update {
    const char *value = getenv("AA_TEST_SCENARIO");
    scenario = value ? [NSString stringWithUTF8String:value] : @"success";
    fprintf(stderr, "worker %d\n", getpid());
    AATrace("discovery");
    if (AAIs(@"unsupported")) return NO;
    if (AAIs(@"discovery_block")) AABlock();
    AATarget *target = [self target:@"Test iPhone" identifier:@"one"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (AAIs(@"missing")) update(@[]);
        else if (AAIs(@"duplicate")) update(@[target, [self target:target.name identifier:@"two"]]);
        else if (AAIs(@"malformed")) { target.identifier = @""; update(@[target]); }
        else update(@[target]);
    });
    if (AAIs(@"updated_duplicate")) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        update(@[target, [self target:target.name identifier:@"two"]]);
    });
    if (AAIs(@"late_discovery")) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        update(@[target]);
    });
    return YES;
}
- (void)stopDiscovery { }
- (void)activate:(AATarget *)target completion:(void (^)(AAConnectionInfo *))completion {
    (void)target;
    AATrace("activate");
    if (AAIs(@"activation_block")) AABlock();
    AAConnectionInfo *info = [AAConnectionInfo new];
    info.name = @"actual-hotspot-SSID";
    info.password = @"CREDENTIAL-CANARY-8947";
    info.channel = @6;
    if (AAIs(@"empty_name")) info.name = @"";
    if (AAIs(@"empty_password")) info.password = @"";
    if (AAIs(@"bad_channel")) info.channel = @0;
    if (AAIs(@"channel_fraction")) info.channel = @1.5;
    if (AAIs(@"activation_error")) info = nil;
    if (AAIs(@"activation_wait") || AAIs(@"late_discovery")) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ completion(info); });
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(info); });
        if (AAIs(@"double_callback")) dispatch_async(dispatch_get_main_queue(), ^{ completion(info); });
    }
}
- (NSArray<AANetwork *> *)scan:(AAConnectionInfo *)info failed:(BOOL *)failed {
    AATrace("scan");
    if (![info.name isEqualToString:@"actual-hotspot-SSID"]) return nil;
    if (AAIs(@"scan_block")) AABlock();
    *failed = AAIs(@"scan_error") || AAIs(@"scan_partial_error");
    if (AAIs(@"scan_nil") || AAIs(@"scan_error")) return nil;
    if (AAIs(@"scan_empty")) return @[];
    AANetwork *network = [AANetwork new];
    network.secured = !AAIs(@"scan_open");
    network.handle = @"opaque-network";
    if (AAIs(@"scan_multiple")) return @[network, network];
    if (AAIs(@"cancel_after_scan")) {
        AATrace("scan_wait");
        usleep(400000);
    }
    return @[network];
}
- (BOOL)associate:(AANetwork *)network info:(AAConnectionInfo *)info {
    (void)network;
    AATrace("associate");
    if (AAIs(@"associate_block")) AABlock();
    return !AAIs(@"associate_error") && [info.password isEqualToString:@"CREDENTIAL-CANARY-8947"];
}
@end
id<AAHotspotBackend> AAMakeBackend(void) { return [AAFakeBackend new]; }
