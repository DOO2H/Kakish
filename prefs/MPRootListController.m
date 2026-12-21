#import "MPRootListController.h"
#import "MPSharedConfig.h"
#import <notify.h>

@implementation MPRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if (key) {
        [MPConfig saveSettingValue:value forKey:key];
    }
    if ([key isEqualToString:@"uiLanguage"]) {
        [self reloadSpecifiers];
    }
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSDictionary *prefs = [MPConfig loadSettings];
    NSString *key = [specifier propertyForKey:@"key"];
    id val = prefs[key];
    return val ?: [specifier propertyForKey:@"default"];
}

- (void)showAlert:(NSString *)msg {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"MediaPulse Pro"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)testDaemonConnection {
    __weak typeof(self) weakSelf = self;
    [MPConfig sendDaemonRequestAsync:@{@"action": @"ping"} timeoutSeconds:2.5 completion:^(NSDictionary *res) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSString *msg;
        if (res && [res[@"ok"] boolValue]) {
            msg = [NSString stringWithFormat:@"Daemon: Active (v%@)\nEnabled: %@\nyt-dlp: %@\nFFmpeg: %@\naria2c: %@\nN_m3u8DL-RE: %@\nDownloads: %@",
                   res[@"version"] ?: @"2.0",
                   [res[@"enabled"] boolValue] ? @"Yes" : @"Disabled in Settings",
                   [res[@"yt_dlp"] boolValue] ? @"Ready" : @"Missing (Tap Update/Install)",
                   [res[@"ffmpeg"] boolValue] ? @"Ready" : @"Missing",
                   [res[@"aria2c"] boolValue] ? @"Ready" : @"Missing",
                   [res[@"n_m3u8dl_re"] boolValue] ? @"Ready (Turbo)" : @"Optional",
                   res[@"downloadsDir"] ?: MP_DOWNLOADS_DIR];
        } else {
            msg = [NSString stringWithFormat:@"Background Daemon is not responding (%@).\nTry respringing or running postinst.", res[@"error"] ?: @"unreachable"];
        }
        [s showAlert:msg];
    }];
}

- (void)updateEnginesNow {
    __weak typeof(self) weakSelf = self;
    [MPConfig sendDaemonRequestAsync:@{@"action": @"install_ytdlp"} timeoutSeconds:2.5 completion:^(NSDictionary *res) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if ([res[@"ok"] boolValue]) {
            [s showAlert:@"Installing / Updating yt-dlp in background. Tap Check Engines in 15 seconds to verify."];
        } else {
            [s showAlert:[NSString stringWithFormat:@"Could not reach daemon (%@).", res[@"error"] ?: @"unreachable"]];
        }
    }];
}

- (void)resetAllSettings {
    [MPConfig resetSettings];
    [self reloadSpecifiers];
    [self showAlert:@"All settings have been reset to optimal defaults."];
}

@end
