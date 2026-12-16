#import <Foundation/Foundation.h>
#import <signal.h>
#import "MPDaemonEngine.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        [[MPDaemonEngine sharedEngine] start];
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
