#import <Foundation/Foundation.h>
#import "MPSharedConfig.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            printf("Usage: mediapulse-ctl <ping|status|files|probe <url>|download <url> [mode]|playlist <url>|pause <id>|resume <id>|cancel <id>|delete <id>|update>\n");
            return 1;
        }
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        NSDictionary *res = nil;
        if ([cmd isEqualToString:@"ping"]) {
            res = [MPConfig sendIPC:@{@"action": @"ping"} timeoutSeconds:4];
        } else if ([cmd isEqualToString:@"status"]) {
            res = [MPConfig sendIPC:@{@"action": @"status"} timeoutSeconds:4];
        } else if ([cmd isEqualToString:@"files"]) {
            res = [MPConfig sendIPC:@{@"action": @"list_files"} timeoutSeconds:4];
        } else if ([cmd isEqualToString:@"update"]) {
            res = [MPConfig sendIPC:@{@"action": @"update_engines"} timeoutSeconds:4];
        } else if ([cmd isEqualToString:@"probe"] && argc >= 3) {
            res = [MPConfig sendIPC:@{@"action": @"probe", @"url": [NSString stringWithUTF8String:argv[2]]} timeoutSeconds:18];
        } else if ([cmd isEqualToString:@"playlist"] && argc >= 3) {
            res = [MPConfig sendIPC:@{@"action": @"enqueue", @"url": [NSString stringWithUTF8String:argv[2]], @"playlist": @YES} timeoutSeconds:5];
        } else if ([cmd isEqualToString:@"download"] && argc >= 3) {
            NSString *url = [NSString stringWithUTF8String:argv[2]];
            NSInteger mode = (argc >= 4) ? atoi(argv[3]) : [MPConfig defaultOutputMode];
            res = [MPConfig sendIPC:@{@"action": @"enqueue", @"url": url, @"mode": @(mode)} timeoutSeconds:5];
        } else if (([cmd isEqualToString:@"pause"] || [cmd isEqualToString:@"resume"] || [cmd isEqualToString:@"cancel"]) && argc >= 3) {
            res = [MPConfig sendIPC:@{@"action": cmd, @"id": [NSString stringWithUTF8String:argv[2]]} timeoutSeconds:4];
        } else if ([cmd isEqualToString:@"delete"] && argc >= 3) {
            res = [MPConfig sendIPC:@{@"action": @"delete_task", @"id": [NSString stringWithUTF8String:argv[2]]} timeoutSeconds:4];
        } else {
            printf("Unknown command.\n");
            return 1;
        }
        if (!res) res = @{@"ok": @NO, @"error": @"daemon_unreachable"};
        NSData *out = [NSJSONSerialization dataWithJSONObject:res options:NSJSONWritingPrettyPrinted error:nil];
        printf("%s\n", [[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] UTF8String]);
    }
    return 0;
}
