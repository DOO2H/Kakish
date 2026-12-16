#import "MPRootListController.h"
#import "MPSharedConfig.h"
#import <Photos/Photos.h>
#import <notify.h>

static void MPPrefsSaveToPhotos(NSString *filePath, void (^completion)(BOOL ok)) {
    if (!filePath || ![[NSFileManager defaultManager] fileExistsAtPath:filePath]) { if (completion) completion(NO); return; }
    NSURL *u = [NSURL fileURLWithPath:filePath];
    void (^doSave)(void) = ^{
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:u];
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(success); });
        }];
    };
    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited) doSave();
    else {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
            if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) doSave();
            else dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO); });
        }];
    }
}

@interface MPSettingsDownloadsController : UIViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UISegmentedControl *segment;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSArray<NSDictionary *> *activeTasks;
@property (nonatomic, strong) NSArray<NSDictionary *> *files;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation MPSettingsDownloadsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = [MPConfig isArabicUI] ? @"مدير التحميلات الحية" : @"Live Downloads Manager";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addManualURL)];

    self.segment = [[UISegmentedControl alloc] initWithItems:@[[MPConfig localized:@"TAB_ACTIVE"], [MPConfig localized:@"TAB_FOLDER"]]];
    self.segment.selectedSegmentIndex = 0;
    [self.segment addTarget:self action:@selector(reloadData) forControlEvents:UIControlEventValueChanged];
    self.segment.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.segment];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.tableView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.segment.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.segment.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:14],
        [self.segment.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-14],
        [self.tableView.topAnchor constraintEqualToAnchor:self.segment.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    [self reloadData];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollTick) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [self.timer invalidate]; self.timer = nil; }
- (void)pollTick { if (self.segment.selectedSegmentIndex == 0) [self reloadData]; }

- (void)addManualURL {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"ADD_URL_TITLE"] message:[MPConfig localized:@"ADD_URL_MSG"] preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"https://..."; }];
    [ac addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"START_BATCH"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *u = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (u.length < 8) return;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [MPConfig sendIPC:@{@"action": @"enqueue", @"url": u, @"mode": @([MPConfig defaultOutputMode])} timeoutSeconds:5];
            dispatch_async(dispatch_get_main_queue(), ^{ [self reloadData]; });
        });
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)reloadData {
    NSInteger idx = self.segment.selectedSegmentIndex;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (idx == 0) {
            NSDictionary *res = [MPConfig sendIPC:@{@"action": @"status"} timeoutSeconds:4];
            NSArray *t = [res[@"tasks"] isKindOfClass:[NSArray class]] ? res[@"tasks"] : @[];
            dispatch_async(dispatch_get_main_queue(), ^{ self.activeTasks = t; [self.tableView reloadData]; });
        } else {
            NSDictionary *res = [MPConfig sendIPC:@{@"action": @"list_files"} timeoutSeconds:4];
            NSArray *f = [res[@"files"] isKindOfClass:[NSArray class]] ? res[@"files"] : @[];
            dispatch_async(dispatch_get_main_queue(), ^{ self.files = f; [self.tableView reloadData]; });
        }
    });
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return (self.segment.selectedSegmentIndex == 0) ? self.activeTasks.count : self.files.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"MPSettingsRow"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MPSettingsRow"];
    cell.textLabel.font = [UIFont boldSystemFontOfSize:13.5];
    cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    cell.detailTextLabel.numberOfLines = 2;

    if (self.segment.selectedSegmentIndex == 0) {
        NSDictionary *t = self.activeTasks[ip.row];
        NSString *stage = t[@"stage"] ?: t[@"status"] ?: @"queued";
        double pct = [t[@"progress"] doubleValue];
        NSString *spd = t[@"speed"] ?: @"--", *elapsed = t[@"elapsedFormatted"] ?: @"00:00", *eta = t[@"eta"] ?: @"--", *err = t[@"errorMessage"] ?: @"";
        cell.textLabel.text = t[@"title"] ?: @"Media";
        if (err.length > 0 && [t[@"status"] isEqualToString:@"failed"]) {
            cell.detailTextLabel.textColor = [UIColor systemRedColor];
            cell.detailTextLabel.text = [NSString stringWithFormat:@"✕ %.0f%% • ⏱ %@ • %@", pct, elapsed, err];
        } else {
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            cell.detailTextLabel.text = [NSString stringWithFormat:@"[%@] %.1f%% • ⚡ %@ • ⏱ %@ • ⏳ %@", [stage uppercaseString], pct, spd, elapsed, eta];
        }
    } else {
        NSDictionary *f = self.files[ip.row];
        cell.textLabel.text = f[@"name"] ?: @"File";
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@", f[@"ext"] ?: @"", f[@"sizeFormatted"] ?: @""];
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (self.segment.selectedSegmentIndex == 0) {
        NSDictionary *t = self.activeTasks[ip.row];
        NSString *tid = t[@"id"], *st = t[@"status"];
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:t[@"title"] message:t[@"errorMessage"] preferredStyle:UIAlertControllerStyleActionSheet];
        NSString *prAct = ([st isEqualToString:@"paused"] || [st isEqualToString:@"failed"] || [st isEqualToString:@"cancelled"]) ? @"resume" : @"pause";
        NSString *prTitle = [prAct isEqualToString:@"resume"] ? [MPConfig localized:@"RESUME"] : [MPConfig localized:@"PAUSE"];
        if (![st isEqualToString:@"completed"]) {
            [sheet addAction:[UIAlertAction actionWithTitle:prTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    [MPConfig sendIPC:@{@"action": prAct, @"id": tid ?: @""} timeoutSeconds:4];
                    dispatch_async(dispatch_get_main_queue(), ^{ [self reloadData]; });
                });
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DELETE"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [MPConfig sendIPC:@{@"action": @"delete_task", @"id": tid ?: @""} timeoutSeconds:4];
                dispatch_async(dispatch_get_main_queue(), ^{ [self reloadData]; });
            });
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = self.view;
        [self presentViewController:sheet animated:YES completion:nil];
    } else {
        NSDictionary *f = self.files[ip.row];
        NSString *path = f[@"path"];
        if (!path) return;
        NSURL *u = [NSURL fileURLWithPath:path];
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:f[@"name"] message:f[@"sizeFormatted"] preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SAVE_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            MPPrefsSaveToPhotos(path, ^(BOOL ok) {
                UIAlertController *al = [UIAlertController alertControllerWithTitle:@"MediaPulse Pro" message:(ok ? [MPConfig localized:@"SAVED_PHOTOS_OK"] : [MPConfig localized:@"SAVED_PHOTOS_FAIL"]) preferredStyle:UIAlertControllerStyleAlert];
                [al addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:al animated:YES completion:nil];
            });
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"EXPORT_FILES"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[u] asCopy:YES];
            p.delegate = self;
            [self presentViewController:p animated:YES completion:nil];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SHARE_FILE"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
            av.popoverPresentationController.sourceView = self.view;
            [self presentViewController:av animated:YES completion:nil];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DELETE"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [MPConfig sendIPC:@{@"action": @"delete_file", @"path": path} timeoutSeconds:4];
                dispatch_async(dispatch_get_main_queue(), ^{ [self reloadData]; });
            });
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = self.view;
        [self presentViewController:sheet animated:YES completion:nil];
    }
}

@end

@implementation MPRootListController

- (NSArray *)specifiers {
    if (!_specifiers) _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST];
    id val = dict[specifier.properties[@"key"]];
    return val ?: specifier.properties[@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST] ?: [NSMutableDictionary dictionary];
    NSString *key = specifier.properties[@"key"];
    if (key && value) {
        dict[key] = value;
        [dict writeToFile:MP_PREFS_PLIST atomically:YES];
        notify_post(MP_NOTIFY_RELOAD);
    }
}

- (void)openDownloadsManager {
    [self.navigationController pushViewController:[[MPSettingsDownloadsController alloc] init] animated:YES];
}

- (void)testDaemonConnection {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"ping"} timeoutSeconds:5];
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL isAr = [MPConfig isArabicUI];
            NSString *msg;
            if ([res[@"ok"] boolValue]) {
                msg = [NSString stringWithFormat:
                    @"MediaPulse Pro v%@\nyt-dlp: %@ (%@)\nffmpeg: %@ | aria2c: %@ | python3: %@\nTurbo Max Speed: %@ | Active: %@\nFree Space: %@\nSave Dir: %@",
                    res[@"version"] ?: @"1.3.0",
                    [res[@"yt_dlp"] boolValue] ? @"✓" : @"✕ (Tap Update to Install)",
                    res[@"yt_dlp_ver"] ?: @"--",
                    [res[@"ffmpeg"] boolValue] ? @"✓" : @"✕",
                    [res[@"aria2c"] boolValue] ? @"✓" : @"✕",
                    [res[@"python3"] boolValue] ? @"✓" : @"✕",
                    [res[@"turboMaxSpeed"] boolValue] ? @"ON" : @"OFF",
                    res[@"activeCount"] ?: @0,
                    res[@"freeSpace"] ?: @"--",
                    res[@"saveDir"] ?: MP_DEFAULT_DL_DIR];
            } else {
                msg = isAr ? @"تعذر الاتصال بالخدمة الخلفية mediapulsed (المنفذ 18899). أعد تشغيل الخدمة أو تحقق من التثبيت." : @"Cannot reach mediapulsed on 127.0.0.1:18899. Restart daemon or verify installation.";
            }
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"MediaPulse Pro Diagnostics" message:msg preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:ac animated:YES completion:nil];
        });
    });
}

- (void)updateEnginesNow {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"update_engines"} timeoutSeconds:6];
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = ok
                ? ([MPConfig isArabicUI] ? @"بدأ تثبيت/تحديث yt-dlp في الخلفية. انتظر 10-20 ثانية ثم اضغط على زر التشخيص للتأكد." : @"Started yt-dlp installation/update in background. Wait 10-20s then tap Diagnostics to verify.")
                : ([MPConfig isArabicUI] ? @"فشل الاتصال بالخدمة الخلفية." : @"Daemon unreachable.");
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"MediaPulse Pro" message:msg preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:ac animated:YES completion:nil];
        });
    });
}

- (void)resetAllSettings {
    [[NSFileManager defaultManager] removeItemAtPath:MP_PREFS_PLIST error:nil];
    notify_post(MP_NOTIFY_RELOAD);
    [self reloadSpecifiers];
}

@end
