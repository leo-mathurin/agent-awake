#import <Foundation/Foundation.h>
typedef enum {
    kCLAuthorizationStatusNotDetermined = 0,
    kCLAuthorizationStatusDenied = 2,
    kCLAuthorizationStatusAuthorizedAlways = 3
} CLAuthorizationStatus;
@class CLLocationManager;
@protocol CLLocationManagerDelegate <NSObject>
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager;
@end
@interface CLLocationManager : NSObject
@property(nonatomic, weak) id<CLLocationManagerDelegate> delegate;
@property CLAuthorizationStatus authorizationStatus;
- (void)requestWhenInUseAuthorization;
@end
