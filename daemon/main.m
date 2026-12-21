#import <Foundation/Foundation.h>
#import <signal.h>
#import "MPDaemonEngine.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // Prevent daemon crash if a client closes its IPC socket mid-write
        signal(SIGPIPE, SIG_IGN);
        [[MPDaemonEngine sharedEngine] start];
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
