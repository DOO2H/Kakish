#import <Foundation/Foundation.h>
#import "MPSharedConfig.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            printf("Usage: mediapulse-ctl <ping|status|probe <url>|download <url> [mode]|pause <id>|resume <id>|cancel <id>|retry <id>|update|install-ytdlp>\n");
            return 1;
        }
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        NSDictionary *res = nil;
        double timeout = 3.0;

        if ([cmd isEqualToString:@"ping"]) {
            res = [MPConfig sendDaemonRequestSync:@{@"action": @"ping"} timeoutSeconds:timeout];
        } else if ([cmd isEqualToString:@"status"]) {
            res = [MPConfig sendDaemonRequestSync:@{@"action": @"status"} timeoutSeconds:timeout];
        } else if ([cmd isEqualToString:@"update"] || [cmd isEqualToString:@"install-ytdlp"]) {
            res = [MPConfig sendDaemonRequestSync:@{@"action": @"install_ytdlp"} timeoutSeconds:timeout];
        } else if ([cmd isEqualToString:@"probe"] && argc >= 3) {
            NSString *url = [NSString stringWithUTF8String:argv[2]];
            res = [MPConfig sendDaemonRequestSync:@{@"action": @"probe", @"url": url} timeoutSeconds:15.0];
        } else if ([cmd isEqualToString:@"download"] && argc >= 3) {
            NSString *url = [NSString stringWithUTF8String:argv[2]];
            NSInteger mode = (argc >= 4) ? atoi(argv[3]) : [MPConfig defaultOutputMode];
            res = [MPConfig sendDaemonRequestSync:@{@"action": @"enqueue", @"url": url, @"mode": @(mode)} timeoutSeconds:timeout];
        } else if (([cmd isEqualToString:@"pause"] || [cmd isEqualToString:@"resume"] || [cmd isEqualToString:@"cancel"] || [cmd isEqualToString:@"retry"]) && argc >= 3) {
            NSString *tid = [NSString stringWithUTF8String:argv[2]];
            res = [MPConfig sendDaemonRequestSync:@{@"action": cmd, @"id": tid} timeoutSeconds:timeout];
        } else {
            printf("Unknown command or missing arguments.\n");
            return 1;
        }

        NSData *out = [NSJSONSerialization dataWithJSONObject:(res ?: @{@"ok": @NO}) options:NSJSONWritingPrettyPrinted error:nil];
        printf("%s\n", [[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] UTF8String]);
    }
    return 0;
}
