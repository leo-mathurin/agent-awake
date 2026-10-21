#import "FakeLocationManager.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

@implementation CLLocationManager
@synthesize delegate = _delegate;
- (instancetype)init {
    self = [super init];
    fprintf(stderr, "authorization observe\n");
    const char *mode = getenv("AA_TEST_AUTHORIZATION");
    if (mode && strcmp(mode, "blocked") == 0) { for (;;) pause(); }
    return self;
}
- (void)setDelegate:(id<CLLocationManagerDelegate>)delegate {
    _delegate = delegate;
    if (!delegate) return;
    const char *value = getenv("AA_TEST_AUTHORIZATION");
    NSString *mode = value ? [NSString stringWithUTF8String:value] : @"allowed";
    if ([mode isEqualToString:@"missing_callback"]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        fprintf(stderr, "authorization initial_callback\n");
        [self.delegate locationManagerDidChangeAuthorization:self];
    });
    if ([mode isEqualToString:@"zero_only"]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        self.authorizationStatus = [mode isEqualToString:@"denied"] ? kCLAuthorizationStatusDenied : kCLAuthorizationStatusAuthorizedAlways;
        fprintf(stderr, "authorization callback\n");
        [self.delegate locationManagerDidChangeAuthorization:self];
    });
}
- (void)requestWhenInUseAuthorization {
    fprintf(stderr, "authorization request\n");
}
@end
