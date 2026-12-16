#import <Foundation/Foundation.h>

@interface MPDaemonEngine : NSObject
+ (instancetype)sharedEngine;
- (void)start;
- (void)enqueueTask:(NSDictionary *)task;
- (NSArray<NSDictionary *> *)currentQueueSnapshot;
@end
