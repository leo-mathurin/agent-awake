#import "LocationAuthorization.h"
#import "HotspotIPC.h"
#ifdef AA_TESTING
#import "../tests/FakeLocationManager.h"
#else
#import <CoreLocation/CoreLocation.h>
#endif
#include <unistd.h>

typedef enum { AAObserving, AAPromptReady, AAPromptPending, AAAuthorizationCompleted } AAAuthorizationState;

@interface AAAuthorization : NSObject <CLLocationManagerDelegate>
@property(strong) CLLocationManager *manager;
@property(copy) void (^completion)(BOOL allowed);
@property AAAuthorizationState state;
@end
static AAAuthorization *authorization;

@implementation AAAuthorization
- (void)finish:(BOOL)allowed {
    if (self.state == AAAuthorizationCompleted) return;
    BOOL explicitRequest = self.state == AAPromptReady || self.state == AAPromptPending;
    self.state = AAAuthorizationCompleted;
    self.manager.delegate = nil;
    self.manager = nil;
    if (explicitRequest) _exit(allowed ? 0 : AASessionUnavailable);
    self.completion(allowed);
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    if (self.state == AAAuthorizationCompleted || manager != self.manager) return;
    CLAuthorizationStatus status = manager.authorizationStatus;
    if (status == kCLAuthorizationStatusNotDetermined) {
        if (self.state == AAPromptReady) {
            self.state = AAPromptPending;
            [manager requestWhenInUseAuthorization];
        }
        return;
    }
    [self finish:status == kCLAuthorizationStatusAuthorizedAlways];
}
@end

void AAObserveAuthorization(uint64_t deadline, void (^completion)(BOOL)) {
    authorization = [AAAuthorization new];
    authorization.completion = completion;
    authorization.manager = [CLLocationManager new];
    authorization.manager.delegate = authorization;
    uint64_t now = AANow();
    uint64_t allowance = deadline > now ? MIN(deadline - now, 2 * AA_NSEC) : 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)allowance), dispatch_get_main_queue(), ^{
        [authorization finish:NO];
    });
}

void AARequestAuthorizationForUser(void) {
    authorization = [AAAuthorization new];
    authorization.state = AAPromptReady;
    authorization.manager = [CLLocationManager new];
    authorization.manager.delegate = authorization;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [authorization finish:NO];
    });
}
