#import <Foundation/Foundation.h>
#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

static NSDictionary *SendDaemonCommand(NSDictionary *payload) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return @{@"ok": @NO, @"error": @"socket_failed"};

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    addr.sin_port = htons(MP_IPC_PORT);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return @{@"ok": @NO, @"error": @"daemon_unreachable"};
    }

    NSData *reqData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    write(fd, reqData.bytes, reqData.length);
    write(fd, "\n", 1);

    NSMutableData *respData = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        [respData appendBytes:buf length:n];
    }
    close(fd);

    NSDictionary *resp = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    return resp ?: @{@"ok": @NO, @"error": @"bad_response"};
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            printf("Usage: mediapulse-ctl <status|ping|update|download <url> [mode]>\n");
            return 1;
        }
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        NSDictionary *res = nil;
        if ([cmd isEqualToString:@"ping"]) {
            res = SendDaemonCommand(@{@"action": @"ping"});
        } else if ([cmd isEqualToString:@"status"]) {
            res = SendDaemonCommand(@{@"action": @"status"});
        } else if ([cmd isEqualToString:@"update"]) {
            res = SendDaemonCommand(@{@"action": @"update_engines"});
        } else if ([cmd isEqualToString:@"download"] && argc >= 3) {
            NSString *url = [NSString stringWithUTF8String:argv[2]];
            NSInteger mode = (argc >= 4) ? atoi(argv[3]) : [MPConfig defaultOutputMode];
            res = SendDaemonCommand(@{@"action": @"enqueue", @"url": url, @"mode": @(mode)});
        } else {
            printf("Unknown command.\n");
            return 1;
        }
        NSData *out = [NSJSONSerialization dataWithJSONObject:res options:NSJSONWritingPrettyPrinted error:nil];
        printf("%s\n", [[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] UTF8String]);
    }
    return 0;
}
