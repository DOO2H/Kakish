#import <Foundation/Foundation.h>

@interface MPDaemonEngine : NSObject
+ (instancetype)sharedEngine;
- (void)start;
- (NSDictionary *)enqueueTask:(NSDictionary *)task;
- (NSArray<NSDictionary *> *)currentQueueSnapshot;
@end
