#import <Foundation/Foundation.h>

@interface AATarget : NSObject
@property(copy) NSString *name;
@property(copy) NSString *identifier;
@property(strong) id handle;
@end

@interface AAConnectionInfo : NSObject
@property(copy) NSString *name;
@property(copy) NSString *password;
@property(strong) NSNumber *channel;
@end

@interface AANetwork : NSObject
@property BOOL secured;
@property(strong) id handle;
@end

@protocol AAHotspotBackend <NSObject>
- (BOOL)startDiscovery:(void (^)(NSArray<AATarget *> *targets))update;
- (void)stopDiscovery;
- (void)activate:(AATarget *)target completion:(void (^)(AAConnectionInfo *info))completion;
- (NSArray<AANetwork *> *)scan:(AAConnectionInfo *)info failed:(BOOL *)failed;
- (BOOL)associate:(AANetwork *)network info:(AAConnectionInfo *)info;
@end

id<AAHotspotBackend> AAMakeBackend(void);
