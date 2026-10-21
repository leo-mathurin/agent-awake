#import <Foundation/Foundation.h>
void AAObserveAuthorization(uint64_t deadline, void (^completion)(BOOL allowed));
void AARequestAuthorizationForUser(void);
