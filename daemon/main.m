#import <Foundation/Foundation.h>
#import "MPDaemonEngine.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        [[MPDaemonEngine sharedEngine] start];
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
