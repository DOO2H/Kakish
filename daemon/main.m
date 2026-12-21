#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <signal.h>
#import "MPDaemonEngine.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        [[MPDaemonEngine sharedEngine] start];
    }
    dispatch_main();
    return 0;
}
