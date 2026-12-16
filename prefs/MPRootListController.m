#import "MPRootListController.h"
#import "MPSharedConfig.h"
#import <notify.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

@implementation MPRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST] ?: [NSMutableDictionary dictionary];
    NSString *key = [specifier propertyForKey:@"key"];
    if (key && value) {
        prefs[key] = value;
        [prefs writeToFile:MP_PREFS_PLIST atomically:YES];
    }
    notify_post(MP_NOTIFY_RELOAD);
    if ([key isEqualToString:@"uiLanguage"]) {
        [self reloadSpecifiers];
    }
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST];
    NSString *key = [specifier propertyForKey:@"key"];
    id val = prefs[key];
    return val ?: [specifier propertyForKey:@"default"];
}

- (NSDictionary *)sendDaemonJSON:(NSDictionary *)payload {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    addr.sin_port = htons(MP_IPC_PORT);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return nil;
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    write(fd, d.bytes, d.length);
    write(fd, "\n", 1);
    char buf[2048];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return nil;
    return [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:n] options:0 error:nil];
}

- (void)testDaemonConnection {
    NSDictionary *res = [self sendDaemonJSON:@{@"action": @"ping"}];
    NSString *msg;
    if (res && [res[@"ok"] boolValue]) {
        msg = [NSString stringWithFormat:@"Daemon: Active\nyt-dlp: %@\nFFmpeg: %@\naria2c: %@",
               [res[@"yt_dlp"] boolValue] ? @"Ready" : @"Missing",
               [res[@"ffmpeg"] boolValue] ? @"Ready" : @"Missing",
               [res[@"aria2c"] boolValue] ? @"Ready" : @"Missing"];
    } else {
        msg = @"Background Daemon is not responding. Check that Master Switch & Background Daemon are enabled.";
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"MediaPulse Pro" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)updateEnginesNow {
    [self sendDaemonJSON:@{@"action": @"update_engines"}];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"MediaPulse Pro"
                                                                   message:@"Updating yt-dlp & extraction rules in background..."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)resetAllSettings {
    [[NSFileManager defaultManager] removeItemAtPath:MP_PREFS_PLIST error:nil];
    notify_post(MP_NOTIFY_RELOAD);
    [self reloadSpecifiers];
}

@end
