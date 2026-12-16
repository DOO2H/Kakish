#import "MPRootListController.h"
#import "MPSharedConfig.h"
#import <notify.h>

@interface MPPrefsDownloadsController : UITableViewController
@property (nonatomic, strong) UISegmentedControl *seg;
@property (nonatomic, strong) NSArray<NSDictionary *> *tasks;
@property (nonatomic, strong) NSArray<NSDictionary *> *files;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation MPPrefsDownloadsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.seg = [[UISegmentedControl alloc] initWithItems:@[
        [MPConfig localized:@"TAB_ACTIVE"],
        [MPConfig localized:@"TAB_FOLDER"]
    ]];
    self.seg.selectedSegmentIndex = 0;
    [self.seg addTarget:self action:@selector(reloadRemote) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.seg;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                                           target:self
                                                                                           action:@selector(promptAddFromClipboard)];
    [self reloadRemote];
}

- (void)promptAddFromClipboard {
    UIAlertController *p = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"ADD_URL_TITLE"]
                                                               message:[MPConfig localized:@"ADD_URL_MSG"]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [p addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"https://...";
        NSString *pb = [[UIPasteboard generalPasteboard].string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([[pb lowercaseString] hasPrefix:@"http"]) tf.text = pb;
    }];
    [p addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"START_BATCH"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *raw = p.textFields.firstObject.text ?: @"";
        NSArray *toks = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSMutableArray *urls = [NSMutableArray array];
        for (NSString *t in toks) {
            if ([[t lowercaseString] hasPrefix:@"http"] || [[t lowercaseString] hasPrefix:@"rtmp"] || [[t lowercaseString] hasPrefix:@"rtsp"]) {
                [urls addObject:t];
            }
        }
        if (urls.count > 0) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [MPConfig sendIPC:@{@"action": @"enqueue_batch", @"urls": urls, @"mode": @([MPConfig defaultOutputMode])} timeoutSeconds:5];
                dispatch_async(dispatch_get_main_queue(), ^{ [self reloadRemote]; });
            });
        }
    }]];
    [p addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:p animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.timer invalidate];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(reloadRemote) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}

- (void)reloadRemote {
    NSInteger idx = self.seg.selectedSegmentIndex;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (idx == 0) {
            NSDictionary *res = [MPConfig sendIPC:@{@"action": @"status"} timeoutSeconds:3];
            NSArray *t = [res[@"tasks"] isKindOfClass:[NSArray class]] ? res[@"tasks"] : @[];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.tasks = t;
                [self.tableView reloadData];
            });
        } else {
            NSDictionary *res = [MPConfig sendIPC:@{@"action": @"list_files"} timeoutSeconds:3];
            NSArray *f = [res[@"files"] isKindOfClass:[NSArray class]] ? res[@"files"] : @[];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.files = f;
                [self.tableView reloadData];
            });
        }
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (self.seg.selectedSegmentIndex == 0) ? self.tasks.count : self.files.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"PCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"PCell"];
    if (self.seg.selectedSegmentIndex == 0) {
        NSDictionary *t = self.tasks[indexPath.row];
        cell.textLabel.text = t[@"title"] ?: @"Task";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %.1f%% • %@ • ETA %@",
                                     t[@"status"] ?: @"", [t[@"progress"] doubleValue], t[@"speed"] ?: @"--", t[@"eta"] ?: @"--"];
    } else {
        NSDictionary *f = self.files[indexPath.row];
        cell.textLabel.text = f[@"name"] ?: @"File";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"[%@] • %@", f[@"ext"] ?: @"", f[@"sizeFormatted"] ?: @""];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.seg.selectedSegmentIndex == 0 && indexPath.row < (NSInteger)self.tasks.count) {
        NSDictionary *t = self.tasks[indexPath.row];
        NSString *tid = t[@"id"];
        NSString *st = t[@"status"] ?: @"";
        NSString *du = t[@"directUrl"] ?: t[@"url"] ?: @"";
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:t[@"title"] message:st preferredStyle:UIAlertControllerStyleActionSheet];
        NSString *prTitle = [st isEqualToString:@"paused"] ? [MPConfig localized:@"RESUME"] : [MPConfig localized:@"PAUSE"];
        NSString *prAction = [st isEqualToString:@"paused"] ? @"resume" : @"pause";
        [sheet addAction:[UIAlertAction actionWithTitle:prTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [MPConfig sendIPC:@{@"action": prAction, @"id": tid} timeoutSeconds:3];
            [self reloadRemote];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"STOP"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [MPConfig sendIPC:@{@"action": @"cancel", @"id": tid} timeoutSeconds:3];
            [self reloadRemote];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"COPY_DIRECT_LINK"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = du;
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DELETE"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [MPConfig sendIPC:@{@"action": @"delete_task", @"id": tid} timeoutSeconds:3];
            [self reloadRemote];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
        [self presentViewController:sheet animated:YES completion:nil];
    } else if (self.seg.selectedSegmentIndex == 1 && indexPath.row < (NSInteger)self.files.count) {
        NSDictionary *f = self.files[indexPath.row];
        NSString *path = f[@"path"] ?: @"";
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:f[@"name"] message:f[@"sizeFormatted"] preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SAVE_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [MPConfig sendIPC:@{@"action": @"save_photos", @"path": path} timeoutSeconds:4];
        }]];
        if ([[NSFileManager defaultManager] isReadableFileAtPath:path]) {
            [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"EXPORT_FILES"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                UIDocumentPickerViewController *dp = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[[NSURL fileURLWithPath:path]] asCopy:YES];
                [self presentViewController:dp animated:YES completion:nil];
            }]];
            [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SHARE_FILE"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
                avc.popoverPresentationController.sourceView = self.view;
                avc.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
                [self presentViewController:avc animated:YES completion:nil];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DELETE"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [MPConfig sendIPC:@{@"action": @"delete_file", @"path": path} timeoutSeconds:3];
            [self reloadRemote];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
        [self presentViewController:sheet animated:YES completion:nil];
    }
}

@end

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

- (void)openDownloadsManager {
    MPPrefsDownloadsController *vc = [[MPPrefsDownloadsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)testDaemonConnection {
    NSDictionary *res = [MPConfig sendIPC:@{@"action": @"ping"} timeoutSeconds:4];
    NSString *msg;
    if (res && [res[@"ok"] boolValue]) {
        msg = [NSString stringWithFormat:@"Daemon: Active (v%@)\nSave Dir: %@\nConcurrent: %@\nyt-dlp: %@\nFFmpeg: %@\naria2c: %@",
               res[@"version"] ?: @"1.2.0",
               res[@"saveDir"] ?: MP_DEFAULT_DL_DIR,
               res[@"concurrentLimit"] ?: @2,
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
    [MPConfig sendIPC:@{@"action": @"update_engines"} timeoutSeconds:4];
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
