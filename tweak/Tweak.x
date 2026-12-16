#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#import <notify.h>
#import "MPSharedConfig.h"

@class MPMediaManager;
@class MPMediaHubViewController;
@class MPLiveProgressHUD;

static const void *kMPScriptInjectedKey = &kMPScriptInjectedKey;

static void MPSaveMediaToPhotosUI(NSString *filePath, void (^completion)(BOOL ok, NSString *errMsg)) {
    if (!filePath || filePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:filePath]) {
        if (completion) completion(NO, @"File not found");
        return;
    }
    NSURL *fileURL = [NSURL fileURLWithPath:filePath];
    void (^performSave)(void) = ^{
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(success, error.localizedDescription ?: @"");
            });
        }];
    };

    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited) {
        performSave();
    } else {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
            if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) performSave();
            else dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO, @"Photos permission denied"); });
        }];
    }
}

static void MPExportNetscapeCookiesForWebView(WKWebView *wv, void (^completion)(NSString *cookieText)) {
    if (!wv || ![MPConfig isCookiesSyncEnabled]) { if (completion) completion(@""); return; }
    WKHTTPCookieStore *store = wv.configuration.websiteDataStore.httpCookieStore;
    if (!store) { if (completion) completion(@""); return; }
    NSString *pageHost = [wv.URL.host lowercaseString] ?: @"";
    [store getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        NSMutableString *out = [NSMutableString stringWithString:@"# Netscape HTTP Cookie File\n"];
        for (NSHTTPCookie *c in cookies) {
            NSString *dom = [c.domain lowercaseString] ?: @"";
            NSString *cleanDom = [dom hasPrefix:@"."] ? [dom substringFromIndex:1] : dom;
            if (pageHost.length > 0 && cleanDom.length > 0) {
                BOOL match = [pageHost isEqualToString:cleanDom] ||
                             [pageHost hasSuffix:[NSString stringWithFormat:@".%@", cleanDom]] ||
                             [cleanDom hasSuffix:[NSString stringWithFormat:@".%@", pageHost]];
                if (!match) continue;
            }
            NSString *incSub = [c.domain hasPrefix:@"."] ? @"TRUE" : @"FALSE";
            NSString *secure = c.isSecure ? @"TRUE" : @"FALSE";
            long long exp = c.expiresDate ? (long long)[c.expiresDate timeIntervalSince1970] : 0;
            [out appendFormat:@"%@\t%@\t%@\t%@\t%lld\t%@\t%@\n", c.domain ?: @"", incSub, c.path ?: @"/", secure, exp, c.name ?: @"", c.value ?: @""];
        }
        if (completion) completion(out);
    }];
}

static NSString *MPStageDisplayText(NSString *stage, NSString *status) {
    NSString *s = (stage.length > 0) ? stage : (status ?: @"queued");
    if ([s isEqualToString:@"starting"]) return [MPConfig localized:@"STAGE_STARTING"];
    if ([s isEqualToString:@"downloading"]) return [MPConfig localized:@"STAGE_DOWNLOADING"];
    if ([s isEqualToString:@"merging"]) return [MPConfig localized:@"STAGE_MERGING"];
    if ([s isEqualToString:@"paused"]) return [MPConfig localized:@"STAGE_PAUSED"];
    if ([s isEqualToString:@"completed"]) return [MPConfig localized:@"STAGE_COMPLETED"];
    if ([s isEqualToString:@"failed"]) return [MPConfig localized:@"STAGE_FAILED"];
    if ([s isEqualToString:@"cancelled"]) return [MPConfig localized:@"STAGE_CANCELLED"];
    return [MPConfig localized:@"STAGE_QUEUED"];
}

static UIColor *MPStageAccentColor(NSString *stage, NSString *status) {
    NSString *s = (stage.length > 0) ? stage : (status ?: @"queued");
    if ([s isEqualToString:@"completed"]) return [UIColor systemGreenColor];
    if ([s isEqualToString:@"failed"]) return [UIColor systemRedColor];
    if ([s isEqualToString:@"paused"]) return [UIColor systemOrangeColor];
    if ([s isEqualToString:@"merging"]) return [UIColor systemPurpleColor];
    if ([s isEqualToString:@"starting"]) return [UIColor systemTealColor];
    return [UIColor colorWithRed:0.06 green:0.55 blue:0.98 alpha:1.0];
}

@interface MPLiveProgressHUD : UIView
@property (nonatomic, strong) UILabel *stageBadge;
@property (nonatomic, strong) UILabel *countBadge;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UILabel *metricsLabel;
@property (nonatomic, copy) void (^onTap)(void);
- (void)updateWithTask:(NSDictionary *)task activeCount:(NSInteger)activeCount;
@end

@implementation MPLiveProgressHUD

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithRed:0.09 green:0.10 blue:0.13 alpha:0.95];
        self.layer.cornerRadius = 16;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.14] CGColor];
        self.layer.shadowColor = [[UIColor blackColor] CGColor];
        self.layer.shadowOpacity = 0.35;
        self.layer.shadowRadius = 12;
        self.layer.shadowOffset = CGSizeMake(0, 6);

        _stageBadge = [[UILabel alloc] init];
        _stageBadge.font = [UIFont boldSystemFontOfSize:11];
        _stageBadge.textColor = [UIColor whiteColor];
        _stageBadge.backgroundColor = [UIColor colorWithRed:0.06 green:0.55 blue:0.98 alpha:1.0];
        _stageBadge.layer.cornerRadius = 6;
        _stageBadge.layer.masksToBounds = YES;
        _stageBadge.textAlignment = NSTextAlignmentCenter;

        _countBadge = [[UILabel alloc] init];
        _countBadge.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
        _countBadge.textColor = [UIColor colorWithWhite:0.80 alpha:1.0];

        _percentLabel = [[UILabel alloc] init];
        _percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightBold];
        _percentLabel.textColor = [UIColor whiteColor];
        _percentLabel.textAlignment = NSTextAlignmentRight;

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont boldSystemFontOfSize:13];
        _titleLabel.textColor = [UIColor whiteColor];
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _progressBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _progressBar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
        _progressBar.layer.cornerRadius = 4;
        _progressBar.clipsToBounds = YES;

        _metricsLabel = [[UILabel alloc] init];
        _metricsLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium];
        _metricsLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
        _metricsLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        for (UIView *v in @[_stageBadge, _countBadge, _percentLabel, _titleLabel, _progressBar, _metricsLabel]) {
            v.translatesAutoresizingMaskIntoConstraints = NO;
            [self addSubview:v];
        }

        [NSLayoutConstraint activateConstraints:@[
            [_stageBadge.topAnchor constraintEqualToAnchor:self.topAnchor constant:9],
            [_stageBadge.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
            [_stageBadge.heightAnchor constraintEqualToConstant:19],
            [_stageBadge.widthAnchor constraintGreaterThanOrEqualToConstant:92],
            [_countBadge.centerYAnchor constraintEqualToAnchor:_stageBadge.centerYAnchor],
            [_countBadge.leadingAnchor constraintEqualToAnchor:_stageBadge.trailingAnchor constant:8],
            [_percentLabel.centerYAnchor constraintEqualToAnchor:_stageBadge.centerYAnchor],
            [_percentLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
            [_percentLabel.widthAnchor constraintGreaterThanOrEqualToConstant:52],
            [_titleLabel.topAnchor constraintEqualToAnchor:_stageBadge.bottomAnchor constant:5],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
            [_progressBar.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:7],
            [_progressBar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
            [_progressBar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
            [_progressBar.heightAnchor constraintEqualToConstant:7],
            [_metricsLabel.topAnchor constraintEqualToAnchor:_progressBar.bottomAnchor constant:6],
            [_metricsLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
            [_metricsLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
            [_metricsLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-9]
        ]];

        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap)]];
    }
    return self;
}

- (void)handleTap { if (self.onTap) self.onTap(); }

- (void)updateWithTask:(NSDictionary *)task activeCount:(NSInteger)activeCount {
    NSString *stage = task[@"stage"] ?: task[@"status"] ?: @"downloading";
    NSString *status = task[@"status"] ?: @"downloading";
    double pct = [task[@"progress"] doubleValue];
    NSString *spd = task[@"speed"] ?: @"--";
    NSString *eta = task[@"eta"] ?: @"--";
    NSString *elapsed = task[@"elapsedFormatted"] ?: @"00:00";
    NSString *dl = task[@"downloadedSize"] ?: @"";
    NSString *tot = task[@"totalSize"] ?: @"";

    self.stageBadge.text = [NSString stringWithFormat:@"  %@  ", MPStageDisplayText(stage, status)];
    UIColor *accent = MPStageAccentColor(stage, status);
    self.stageBadge.backgroundColor = accent;
    self.progressBar.progressTintColor = accent;
    self.countBadge.text = (activeCount > 1) ? [NSString stringWithFormat:@"+%ld %@", (long)(activeCount - 1), [MPConfig localized:@"HUD_MORE_ACTIVE"]] : @"";
    self.titleLabel.text = task[@"title"] ?: @"Media";
    self.percentLabel.text = [NSString stringWithFormat:@"%.1f%%", pct];
    [self.progressBar setProgress:(float)(pct / 100.0) animated:YES];

    NSString *szPart = (dl.length > 0 && ![dl isEqualToString:@"--"])
        ? ((tot.length > 0 && ![tot isEqualToString:@"--"]) ? [NSString stringWithFormat:@" • %@/%@", dl, tot] : [NSString stringWithFormat:@" • %@", dl])
        : @"";
    self.metricsLabel.text = [NSString stringWithFormat:@"⚡ %@  •  ⏱ %@  •  ⏳ %@%@", spd, elapsed, eta, szPart];
}

@end

@interface MPActiveTaskCell : UITableViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *stagePill;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UILabel *telemetryLabel;
@property (nonatomic, strong) UILabel *subTelemetryLabel;
@property (nonatomic, strong) UIButton *pauseResumeBtn;
@property (nonatomic, strong) UIButton *stopBtn;
@property (nonatomic, copy) void (^onPauseResume)(void);
@property (nonatomic, copy) void (^onStop)(void);
- (void)configureWithTask:(NSDictionary *)task;
@end

@implementation MPActiveTaskCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont boldSystemFontOfSize:13.5];
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _stagePill = [[UILabel alloc] init];
        _stagePill.font = [UIFont boldSystemFontOfSize:10.5];
        _stagePill.textColor = [UIColor whiteColor];
        _stagePill.layer.cornerRadius = 6;
        _stagePill.layer.masksToBounds = YES;
        _stagePill.textAlignment = NSTextAlignmentCenter;

        _percentLabel = [[UILabel alloc] init];
        _percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightBold];
        _percentLabel.textAlignment = NSTextAlignmentRight;

        _progressBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _progressBar.layer.cornerRadius = 3.5;
        _progressBar.clipsToBounds = YES;

        _telemetryLabel = [[UILabel alloc] init];
        _telemetryLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
        _telemetryLabel.textColor = [UIColor secondaryLabelColor];

        _subTelemetryLabel = [[UILabel alloc] init];
        _subTelemetryLabel.font = [UIFont systemFontOfSize:11];
        _subTelemetryLabel.textColor = [UIColor tertiaryLabelColor];
        _subTelemetryLabel.numberOfLines = 2;

        _pauseResumeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _pauseResumeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        [_pauseResumeBtn addTarget:self action:@selector(tapPauseResume) forControlEvents:UIControlEventTouchUpInside];

        _stopBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        _stopBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        [_stopBtn setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
        [_stopBtn addTarget:self action:@selector(tapStop) forControlEvents:UIControlEventTouchUpInside];

        for (UIView *v in @[_titleLabel, _stagePill, _percentLabel, _progressBar, _telemetryLabel, _subTelemetryLabel, _pauseResumeBtn, _stopBtn]) {
            v.translatesAutoresizingMaskIntoConstraints = NO;
            [self.contentView addSubview:v];
        }

        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:_percentLabel.leadingAnchor constant:-8],
            [_percentLabel.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
            [_percentLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_percentLabel.widthAnchor constraintGreaterThanOrEqualToConstant:48],
            [_stagePill.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:5],
            [_stagePill.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_stagePill.heightAnchor constraintEqualToConstant:18],
            [_progressBar.topAnchor constraintEqualToAnchor:_stagePill.bottomAnchor constant:7],
            [_progressBar.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_progressBar.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_progressBar.heightAnchor constraintEqualToConstant:7],
            [_telemetryLabel.topAnchor constraintEqualToAnchor:_progressBar.bottomAnchor constant:6],
            [_telemetryLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_telemetryLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_subTelemetryLabel.topAnchor constraintEqualToAnchor:_telemetryLabel.bottomAnchor constant:3],
            [_subTelemetryLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_subTelemetryLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_pauseResumeBtn.topAnchor constraintEqualToAnchor:_subTelemetryLabel.bottomAnchor constant:6],
            [_pauseResumeBtn.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_pauseResumeBtn.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],
            [_stopBtn.centerYAnchor constraintEqualToAnchor:_pauseResumeBtn.centerYAnchor],
            [_stopBtn.leadingAnchor constraintEqualToAnchor:_pauseResumeBtn.trailingAnchor constant:18]
        ]];
    }
    return self;
}

- (void)tapPauseResume { if (self.onPauseResume) self.onPauseResume(); }
- (void)tapStop { if (self.onStop) self.onStop(); }

- (void)configureWithTask:(NSDictionary *)task {
    NSString *status = task[@"status"] ?: @"queued";
    NSString *stage = task[@"stage"] ?: status;
    double pct = [task[@"progress"] doubleValue];
    NSString *spd = task[@"speed"] ?: @"--";
    NSString *eta = task[@"eta"] ?: @"--";
    NSString *elapsed = task[@"elapsedFormatted"] ?: @"00:00";
    NSString *dl = task[@"downloadedSize"] ?: @"--";
    NSString *tot = task[@"totalSize"] ?: @"--";
    NSString *qLabel = task[@"qualityLabel"] ?: @"";
    NSString *errMsg = task[@"errorMessage"] ?: @"";

    self.titleLabel.text = task[@"title"] ?: task[@"url"] ?: @"Media";
    self.percentLabel.text = [NSString stringWithFormat:@"%.1f%%", pct];
    UIColor *accent = MPStageAccentColor(stage, status);
    self.stagePill.text = [NSString stringWithFormat:@"  %@  ", MPStageDisplayText(stage, status)];
    self.stagePill.backgroundColor = accent;
    self.progressBar.progressTintColor = accent;
    [self.progressBar setProgress:(float)(pct / 100.0) animated:NO];

    if ([status isEqualToString:@"completed"]) {
        self.telemetryLabel.text = [NSString stringWithFormat:@"✓ %@ %@  •  %@", [MPConfig localized:@"ELAPSED"], elapsed, qLabel];
        self.subTelemetryLabel.text = task[@"filePath"] ?: @"";
        self.subTelemetryLabel.textColor = [UIColor secondaryLabelColor];
        self.pauseResumeBtn.hidden = YES;
        [self.stopBtn setTitle:[MPConfig localized:@"DELETE"] forState:UIControlStateNormal];
    } else if ([status isEqualToString:@"failed"]) {
        self.telemetryLabel.text = [NSString stringWithFormat:@"✕ %@ %@", [MPConfig localized:@"ELAPSED"], elapsed];
        self.subTelemetryLabel.text = errMsg.length > 0 ? [NSString stringWithFormat:@"⚠️ %@", errMsg] : @"";
        self.subTelemetryLabel.textColor = [UIColor systemRedColor];
        self.pauseResumeBtn.hidden = NO;
        [self.pauseResumeBtn setTitle:[MPConfig localized:@"RESUME"] forState:UIControlStateNormal];
        [self.stopBtn setTitle:[MPConfig localized:@"DELETE"] forState:UIControlStateNormal];
    } else {
        self.telemetryLabel.text = [NSString stringWithFormat:@"⚡ %@  •  ⏱ %@  •  ⏳ %@", spd, elapsed, eta];
        self.subTelemetryLabel.text = [NSString stringWithFormat:@"📦 %@ / %@  •  %@", dl, tot, qLabel];
        self.subTelemetryLabel.textColor = [UIColor secondaryLabelColor];
        self.pauseResumeBtn.hidden = NO;
        BOOL isPaused = [status isEqualToString:@"paused"] || [status isEqualToString:@"cancelled"];
        [self.pauseResumeBtn setTitle:(isPaused ? [MPConfig localized:@"RESUME"] : [MPConfig localized:@"PAUSE"]) forState:UIControlStateNormal];
        [self.stopBtn setTitle:[MPConfig localized:@"STOP"] forState:UIControlStateNormal];
    }
}

@end

@interface MPMediaManager : NSObject <WKScriptMessageHandler>
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *detectedItems;
@property (nonatomic, weak) WKWebView *activeWebView;
@property (nonatomic, copy) NSString *currentUserAgent;
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) MPLiveProgressHUD *liveHud;
@property (nonatomic, strong) NSTimer *hudPollTimer;
@property (nonatomic, assign) NSInteger lastEventSeq;
@property (nonatomic, copy) NSString *lastClipboardURL;
@property (nonatomic, assign) BOOL fabUserPositioned;
+ (instancetype)shared;
- (void)registerMediaURL:(NSString *)url title:(NSString *)title type:(NSString *)type referer:(NSString *)referer userAgent:(NSString *)ua;
- (void)attachOverlayToKeyWindow;
- (void)updateOverlayVisibility;
- (void)openHubAtTab:(NSInteger)tabIndex;
- (void)showToast:(NSString *)msg accent:(UIColor *)color;
- (void)pollEventsNow;
- (void)checkClipboardForMedia;
@end

@interface MPMediaHubViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UISegmentedControl *segment;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *activeTasks;
@property (nonatomic, strong) NSArray<NSDictionary *> *downloadedFiles;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) NSInteger initialTab;
@end

@implementation MPMediaHubViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = [MPConfig localized:@"APP_TITLE"];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(openAddURLModal)];
    UIBarButtonItem *clearBtn = [[UIBarButtonItem alloc] initWithTitle:[MPConfig localized:@"CLEAR_DONE"] style:UIBarButtonItemStylePlain target:self action:@selector(clearDoneTasks)];
    UIBarButtonItem *closeBtn = [[UIBarButtonItem alloc] initWithTitle:[MPConfig localized:@"CANCEL"] style:UIBarButtonItemStyleDone target:self action:@selector(closeSelf)];
    self.navigationItem.rightBarButtonItems = @[closeBtn, clearBtn];

    self.segment = [[UISegmentedControl alloc] initWithItems:@[[MPConfig localized:@"TAB_DETECTED"], [MPConfig localized:@"TAB_ACTIVE"], [MPConfig localized:@"TAB_FOLDER"]]];
    self.segment.selectedSegmentIndex = (self.initialTab >= 0 && self.initialTab <= 2) ? self.initialTab : 0;
    [self.segment addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
    self.segment.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.segment];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 112;
    [self.tableView registerClass:[MPActiveTaskCell class] forCellReuseIdentifier:@"MPActiveCell"];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.tableView];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    self.emptyLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.segment.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.segment.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:14],
        [self.segment.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-14],
        [self.tableView.topAnchor constraintEqualToAnchor:self.segment.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:self.tableView.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.tableView.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:30],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-30]
    ]];

    [self refreshCurrentTab];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollLiveStatus) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)closeSelf { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)segmentChanged { [self refreshCurrentTab]; }

- (void)openAddURLModal {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"ADD_URL_TITLE"] message:[MPConfig localized:@"ADD_URL_MSG"] preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://...";
        NSString *pb = [UIPasteboard generalPasteboard].string;
        if ([pb hasPrefix:@"http://"] || [pb hasPrefix:@"https://"]) tf.text = pb;
    }];

    void (^submit)(BOOL) = ^(BOOL asPlaylist) {
        NSString *raw = ac.textFields.firstObject.text ?: @"";
        NSArray *lines = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        NSMutableArray *urls = [NSMutableArray array];
        for (NSString *l in lines) {
            NSString *t = [l stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length >= 8) [urls addObject:t];
        }
        if (urls.count == 0) return;
        MPExportNetscapeCookiesForWebView([MPMediaManager shared].activeWebView, ^(NSString *ck) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                NSDictionary *resp = [MPConfig sendIPC:@{@"action": @"enqueue_batch", @"urls": urls, @"playlist": @(asPlaylist), @"cookies": ck ?: @"", @"userAgent": [MPMediaManager shared].currentUserAgent ?: @"", @"referer": [MPMediaManager shared].activeWebView.URL.absoluteString ?: @"", @"mode": @([MPConfig defaultOutputMode])} timeoutSeconds:6];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([resp[@"ok"] boolValue]) { self.segment.selectedSegmentIndex = 1; [self refreshCurrentTab]; }
                    else [[MPMediaManager shared] showToast:[MPConfig localized:@"DAEMON_OFF"] accent:[UIColor systemRedColor]];
                });
            });
        });
    };

    [ac addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"START_BATCH"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { submit(NO); }]];
    [ac addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"START_PLAYLIST"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { submit(YES); }]];
    [ac addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)clearDoneTasks {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [MPConfig sendIPC:@{@"action": @"clear_done"} timeoutSeconds:4];
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshCurrentTab]; });
    });
}

- (void)pollLiveStatus { if (self.segment.selectedSegmentIndex == 1) [self fetchActiveTasks]; }

- (void)refreshCurrentTab {
    if (self.segment.selectedSegmentIndex == 0) {
        self.emptyLabel.text = [MPConfig localized:@"NO_MEDIA"];
        self.emptyLabel.hidden = ([MPMediaManager shared].detectedItems.count > 0);
        [self.tableView reloadData];
    } else if (self.segment.selectedSegmentIndex == 1) [self fetchActiveTasks];
    else [self fetchDownloadedFiles];
}

- (void)fetchActiveTasks {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"status"} timeoutSeconds:4];
        NSArray *tasks = [res[@"tasks"] isKindOfClass:[NSArray class]] ? res[@"tasks"] : @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.activeTasks = tasks;
            if (self.segment.selectedSegmentIndex == 1) {
                self.emptyLabel.text = [MPConfig localized:@"NO_ACTIVE"];
                self.emptyLabel.hidden = (tasks.count > 0);
                [self.tableView reloadData];
            }
        });
    });
}

- (void)fetchDownloadedFiles {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"list_files"} timeoutSeconds:4];
        NSArray *files = [res[@"files"] isKindOfClass:[NSArray class]] ? res[@"files"] : @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.downloadedFiles = files;
            if (self.segment.selectedSegmentIndex == 2) {
                self.emptyLabel.text = [MPConfig localized:@"NO_FILES"];
                self.emptyLabel.hidden = (files.count > 0);
                [self.tableView reloadData];
            }
        });
    });
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (self.segment.selectedSegmentIndex == 0) return [MPMediaManager shared].detectedItems.count;
    if (self.segment.selectedSegmentIndex == 1) return self.activeTasks.count;
    return self.downloadedFiles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (self.segment.selectedSegmentIndex == 1) {
        MPActiveTaskCell *cell = [tv dequeueReusableCellWithIdentifier:@"MPActiveCell" forIndexPath:ip];
        NSDictionary *t = self.activeTasks[ip.row];
        [cell configureWithTask:t];
        NSString *tid = t[@"id"], *status = t[@"status"];
        __weak typeof(self) weakSelf = self;
        cell.onPauseResume = ^{
            NSString *act = ([status isEqualToString:@"paused"] || [status isEqualToString:@"failed"] || [status isEqualToString:@"cancelled"]) ? @"resume" : @"pause";
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [MPConfig sendIPC:@{@"action": act, @"id": tid ?: @""} timeoutSeconds:4];
                dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf fetchActiveTasks]; });
            });
        };
        cell.onStop = ^{
            NSString *act = ([status isEqualToString:@"completed"] || [status isEqualToString:@"failed"] || [status isEqualToString:@"cancelled"]) ? @"delete_task" : @"cancel";
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [MPConfig sendIPC:@{@"action": act, @"id": tid ?: @""} timeoutSeconds:4];
                dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf fetchActiveTasks]; });
            });
        };
        return cell;
    }

    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"MPStdCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MPStdCell"];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.textLabel.font = [UIFont boldSystemFontOfSize:14];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    if (self.segment.selectedSegmentIndex == 0) {
        NSDictionary *item = [MPMediaManager shared].detectedItems[ip.row];
        cell.textLabel.text = item[@"title"] ?: @"Media";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"[%@] %@", item[@"type"] ?: @"MEDIA", item[@"url"] ?: @""];
    } else {
        NSDictionary *f = self.downloadedFiles[ip.row];
        cell.textLabel.text = f[@"name"] ?: @"File";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@", f[@"ext"] ?: @"", f[@"sizeFormatted"] ?: @""];
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (self.segment.selectedSegmentIndex == 0) [self probeAndShowQualityPickerForItem:[MPMediaManager shared].detectedItems[ip.row]];
    else if (self.segment.selectedSegmentIndex == 2) [self showFileActionsForFile:self.downloadedFiles[ip.row]];
}

- (void)probeAndShowQualityPickerForItem:(NSDictionary *)item {
    UIAlertController *loading = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"CHOOSE_QUALITY"] message:[MPConfig localized:@"PROBING_QUALITIES"] preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:loading animated:YES completion:nil];

    MPExportNetscapeCookiesForWebView([MPMediaManager shared].activeWebView, ^(NSString *cookiesStr) {
        NSString *ua = item[@"userAgent"] ?: [MPMediaManager shared].currentUserAgent ?: @"";
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSDictionary *probeRes = [MPConfig sendIPC:@{@"action": @"probe", @"url": item[@"url"] ?: @"", @"referer": item[@"referer"] ?: @"", @"cookies": cookiesStr ?: @"", @"userAgent": ua} timeoutSeconds:18];
            dispatch_async(dispatch_get_main_queue(), ^{
                [loading dismissViewControllerAnimated:YES completion:^{
                    if (!probeRes) { [[MPMediaManager shared] showToast:[MPConfig localized:@"DAEMON_OFF"] accent:[UIColor systemRedColor]]; return; }
                    if ([probeRes[@"drm"] boolValue]) {
                        UIAlertController *drmAlert = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"DRM_TITLE"] message:[MPConfig localized:@"DRM_MSG"] preferredStyle:UIAlertControllerStyleAlert];
                        [drmAlert addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
                        [self presentViewController:drmAlert animated:YES completion:nil];
                        return;
                    }
                    NSArray *qualities = [probeRes[@"qualities"] isKindOfClass:[NSArray class]] ? probeRes[@"qualities"] : @[];
                    if (qualities.count == 0) {
                        qualities = @[
                            @{@"label": [MPConfig localized:@"DOWNLOAD_ORIGINAL"], @"formatId": @"bv*+ba/b", @"directUrl": item[@"url"] ?: @"", @"mode": @(MPOutputModeOriginalCopy)},
                            @{@"label": [MPConfig localized:@"DOWNLOAD_PHOTOS"], @"formatId": @"", @"directUrl": item[@"url"] ?: @"", @"mode": @(MPOutputModePhotosMP4)},
                            @{@"label": [MPConfig localized:@"DOWNLOAD_AUDIO"], @"formatId": @"bestaudio/best", @"directUrl": item[@"url"] ?: @"", @"mode": @(MPOutputModeAudioOnly)}
                        ];
                    }
                    NSString *resolvedTitle = ([probeRes[@"title"] isKindOfClass:[NSString class]] && [probeRes[@"title"] length] > 0) ? probeRes[@"title"] : (item[@"title"] ?: @"Media");
                    NSString *directURL = ([probeRes[@"directUrl"] isKindOfClass:[NSString class]] && [probeRes[@"directUrl"] length] > 0) ? probeRes[@"directUrl"] : (item[@"url"] ?: @"");

                    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:resolvedTitle message:[MPConfig localized:@"SUBTITLES_INCLUDED"] preferredStyle:UIAlertControllerStyleActionSheet];
                    for (NSDictionary *q in qualities) {
                        NSString *lbl = q[@"label"] ?: @"Quality";
                        [sheet addAction:[UIAlertAction actionWithTitle:lbl style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                            NSString *targetURL = ([q[@"directUrl"] isKindOfClass:[NSString class]] && [q[@"directUrl"] length] > 0 && [q[@"formatId"] length] == 0) ? q[@"directUrl"] : (item[@"url"] ?: @"");
                            [self startDownloadForURL:targetURL title:resolvedTitle referer:item[@"referer"] formatId:q[@"formatId"] directUrl:q[@"directUrl"] ?: directURL qualityLabel:lbl playlist:[q[@"playlist"] boolValue] mode:[q[@"mode"] integerValue] cookies:cookiesStr userAgent:ua];
                        }]];
                    }
                    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"COPY_DIRECT_LINK"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        [UIPasteboard generalPasteboard].string = directURL;
                        [[MPMediaManager shared] showToast:[MPConfig localized:@"LINK_COPIED"] accent:[UIColor systemIndigoColor]];
                    }]];
                    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
                    sheet.popoverPresentationController.sourceView = self.view;
                    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
                    [self presentViewController:sheet animated:YES completion:nil];
                }];
            });
        });
    });
}

- (void)startDownloadForURL:(NSString *)url title:(NSString *)title referer:(NSString *)referer formatId:(NSString *)fid directUrl:(NSString *)durl qualityLabel:(NSString *)qlabel playlist:(BOOL)isPlaylist mode:(MPOutputMode)mode cookies:(NSString *)cookies userAgent:(NSString *)ua {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *resp = [MPConfig sendIPC:@{@"action": @"enqueue", @"url": url ?: @"", @"title": title ?: @"Media", @"referer": referer ?: @"", @"formatId": fid ?: @"", @"directUrl": durl ?: (url ?: @""), @"qualityLabel": qlabel ?: @"Max Quality", @"playlist": @(isPlaylist), @"cookies": cookies ?: @"", @"userAgent": ua ?: @"", @"mode": @(mode)} timeoutSeconds:6];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([resp[@"ok"] boolValue]) {
                self.segment.selectedSegmentIndex = 1;
                [self refreshCurrentTab];
                [[MPMediaManager shared] showToast:[MPConfig localized:@"QUEUED_SUCCESS"] accent:[UIColor systemGreenColor]];
            } else {
                [[MPMediaManager shared] showToast:[MPConfig localized:@"DAEMON_OFF"] accent:[UIColor systemRedColor]];
            }
        });
    });
}

- (void)showFileActionsForFile:(NSDictionary *)file {
    NSString *path = file[@"path"];
    if (!path) return;
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:file[@"name"] ?: @"File" message:file[@"sizeFormatted"] preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SAVE_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        MPSaveMediaToPhotosUI(path, ^(BOOL ok, NSString *errMsg) {
            [[MPMediaManager shared] showToast:(ok ? [MPConfig localized:@"SAVED_PHOTOS_OK"] : [MPConfig localized:@"SAVED_PHOTOS_FAIL"]) accent:(ok ? [UIColor systemGreenColor] : [UIColor systemRedColor])];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"EXPORT_FILES"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[fileURL] asCopy:YES];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SHARE_FILE"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
        avc.popoverPresentationController.sourceView = self.view;
        avc.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
        [self presentViewController:avc animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DELETE"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [MPConfig sendIPC:@{@"action": @"delete_file", @"path": path} timeoutSeconds:4];
            dispatch_async(dispatch_get_main_queue(), ^{ [self fetchDownloadedFiles]; });
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

@implementation MPMediaManager

+ (instancetype)shared {
    static MPMediaManager *s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _detectedItems = [NSMutableArray array];
        _lastEventSeq = 0;
        @try { [[UNUserNotificationCenter currentNotificationCenter] requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound) completionHandler:^(BOOL g, NSError *e) {}]; } @catch (NSException *ex) {}

        int tok1 = 0, tok2 = 0, tok3 = 0;
        notify_register_dispatch(MP_NOTIFY_RELOAD, &tok1, dispatch_get_main_queue(), ^(int token) { [self updateOverlayVisibility]; });
        notify_register_dispatch(MP_NOTIFY_TASK_DONE, &tok2, dispatch_get_main_queue(), ^(int token) { [self pollEventsNow]; });
        notify_register_dispatch(MP_NOTIFY_QUEUE_UPDATED, &tok3, dispatch_get_main_queue(), ^(int token) { [self pollHudStateNow]; });

        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(clampFloatingViews) name:UIDeviceOrientationDidChangeNotification object:nil];

        dispatch_async(dispatch_get_main_queue(), ^{
            self.hudPollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollHudStateNow) userInfo:nil repeats:YES];
        });
    }
    return self;
}

- (void)appDidBecomeActive {
    [self attachOverlayToKeyWindow];
    [self clampFloatingViews];
    [self checkClipboardForMedia];
    [self pollEventsNow];
}

- (void)checkClipboardForMedia {
    if (![MPConfig isMasterEnabled] || ![MPConfig isClipboardAutoDetectEnabled]) return;
    NSString *pb = [[UIPasteboard generalPasteboard].string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!pb || pb.length < 12 || [pb isEqualToString:self.lastClipboardURL]) return;
    NSString *low = [pb lowercaseString];
    if (![low hasPrefix:@"http://"] && ![low hasPrefix:@"https://"]) return;
    BOOL looksMedia = ([low containsString:@"youtube.com"] || [low containsString:@"youtu.be"] || [low containsString:@"tiktok.com"] || [low containsString:@"instagram.com"] || [low containsString:@"x.com/"] || [low containsString:@"twitter.com/"] || [low containsString:@"vimeo.com"] || [low containsString:@"twitch.tv"] || [low containsString:@"dailymotion.com"] || [low containsString:@"facebook.com"] || [low containsString:@".m3u8"] || [low containsString:@".mpd"] || [low containsString:@".mp4"]);
    if (!looksMedia) return;
    self.lastClipboardURL = pb;
    [self registerMediaURL:pb title:@"Clipboard Link" type:@"CLIPBOARD" referer:pb userAgent:self.currentUserAgent];
    [self showToast:[MPConfig localized:@"CLIPBOARD_FOUND"] accent:[UIColor systemBlueColor]];
}

- (void)pollEventsNow {
    if (![MPConfig isMasterEnabled]) return;
    NSInteger since = self.lastEventSeq;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"poll_events", @"sinceSeq": @(since)} timeoutSeconds:3];
        if (![res[@"ok"] boolValue]) return;
        NSInteger latest = [res[@"latestSeq"] integerValue];
        NSArray *evts = [res[@"events"] isKindOfClass:[NSArray class]] ? res[@"events"] : @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (latest > self.lastEventSeq) self.lastEventSeq = latest;
            for (NSDictionary *ev in evts) {
                NSString *type = ev[@"type"] ?: @"done";
                NSString *title = ev[@"title"] ?: @"Media";
                NSString *status = ev[@"status"] ?: @"";
                NSString *detail = ev[@"detail"] ?: @"";
                NSString *filePath = ev[@"filePath"] ?: @"";
                BOOL autoPhotos = [ev[@"autoSavePhotos"] boolValue];

                if ([type isEqualToString:@"started"]) {
                    if ([MPConfig isNotificationsEnabled]) [self showToast:[NSString stringWithFormat:@"%@: %@", [MPConfig localized:@"NOTIF_START_TITLE"], title] accent:[UIColor systemBlueColor]];
                    continue;
                }
                if ([status isEqualToString:@"completed"] && autoPhotos && filePath.length > 0) MPSaveMediaToPhotosUI(filePath, nil);
                if (![MPConfig isNotificationsEnabled]) continue;

                NSString *hdr = [status isEqualToString:@"completed"] ? [MPConfig localized:@"NOTIF_DONE_TITLE"] : ([ev[@"drm"] boolValue] ? [MPConfig localized:@"DRM_TITLE"] : [MPConfig localized:@"NOTIF_FAIL_TITLE"]);
                NSString *body = detail.length > 0 ? [NSString stringWithFormat:@"%@ (%@)", title, detail] : title;
                UIColor *accent = [status isEqualToString:@"completed"] ? [UIColor systemGreenColor] : [UIColor systemRedColor];
                [self showToast:[NSString stringWithFormat:@"%@ • %@", hdr, body] accent:accent];

                @try {
                    UNMutableNotificationContent *c = [[UNMutableNotificationContent alloc] init];
                    c.title = hdr;
                    c.body = body;
                    c.sound = [UNNotificationSound defaultSound];
                    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:[UNNotificationRequest requestWithIdentifier:[[NSUUID UUID] UUIDString] content:c trigger:nil] withCompletionHandler:nil];
                } @catch (NSException *ex) {}
            }
        });
    });
}

- (void)pollHudStateNow {
    if (![MPConfig isMasterEnabled] || ![MPConfig isLiveHudEnabled]) { self.liveHud.hidden = YES; return; }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"status"} timeoutSeconds:2];
        NSArray *tasks = [res[@"tasks"] isKindOfClass:[NSArray class]] ? res[@"tasks"] : @[];
        NSDictionary *primaryActive = nil;
        NSInteger activeCnt = 0;
        for (NSDictionary *t in tasks) {
            NSString *st = t[@"status"] ?: @"";
            if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"queued"]) {
                activeCnt++;
                if (!primaryActive || ([st isEqualToString:@"downloading"] && ![primaryActive[@"status"] isEqualToString:@"downloading"])) primaryActive = t;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self attachOverlayToKeyWindow];
            if (!self.liveHud) return;
            if (primaryActive) {
                [self.liveHud updateWithTask:primaryActive activeCount:activeCnt];
                if (self.liveHud.hidden) {
                    self.liveHud.alpha = 0.0;
                    self.liveHud.hidden = NO;
                    [UIView animateWithDuration:0.25 animations:^{ self.liveHud.alpha = 1.0; }];
                }
            } else if (!self.liveHud.hidden) {
                [UIView animateWithDuration:0.25 animations:^{ self.liveHud.alpha = 0.0; } completion:^(BOOL finished) { self.liveHud.hidden = YES; }];
            }
        });
    });
}

- (void)showToast:(NSString *)msg accent:(UIColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [self findKeyWindow];
        if (!win) return;
        UILabel *toast = [[UILabel alloc] init];
        toast.text = [NSString stringWithFormat:@"  %@  ", msg];
        toast.textColor = [UIColor whiteColor];
        toast.backgroundColor = [color colorWithAlphaComponent:0.95];
        toast.font = [UIFont boldSystemFontOfSize:13];
        toast.textAlignment = NSTextAlignmentCenter;
        toast.numberOfLines = 2;
        toast.layer.cornerRadius = 14;
        toast.layer.masksToBounds = YES;
        CGFloat topInset = win.safeAreaInsets.top + 8;
        toast.frame = CGRectMake(16, topInset - 60, win.bounds.size.width - 32, 46);
        toast.alpha = 0.0;
        [win addSubview:toast];
        [UIView animateWithDuration:0.25 animations:^{
            toast.frame = CGRectMake(16, topInset, win.bounds.size.width - 32, 46);
            toast.alpha = 1.0;
        } completion:^(BOOL f) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.25 animations:^{ toast.alpha = 0.0; } completion:^(BOOL fin) { [toast removeFromSuperview]; }];
            });
        }];
    });
}

- (void)registerMediaURL:(NSString *)url title:(NSString *)title type:(NSString *)type referer:(NSString *)referer userAgent:(NSString *)ua {
    if (![MPConfig isDeepSnifferEnabled] || !url || url.length < 8) return;
    NSString *low = [url lowercaseString];
    if (![low hasPrefix:@"http://"] && ![low hasPrefix:@"https://"] && ![low hasPrefix:@"rtmp://"] && ![low hasPrefix:@"rtmps://"] && ![low hasPrefix:@"rtsp://"]) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSDictionary *item in self.detectedItems) {
            if ([item[@"url"] isEqualToString:url]) return;
        }
        [self.detectedItems insertObject:@{@"url": url, @"title": (title.length > 0 ? title : (url.lastPathComponent ?: @"Media")), @"type": type ?: @"MEDIA", @"referer": referer ?: @"", @"userAgent": ua ?: (self.currentUserAgent ?: @"")} atIndex:0];
        if (self.detectedItems.count > 60) [self.detectedItems removeLastObject];
        [self refreshBadge];
    });
}

- (void)userContentController:(WKUserContentController *)ucc didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:@"mpSniffer"]) return;
    if ([message.body isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)message.body;
        if ([d[@"ua"] isKindOfClass:[NSString class]] && [d[@"ua"] length] > 0) self.currentUserAgent = d[@"ua"];
        [self registerMediaURL:d[@"url"] title:d[@"title"] type:d[@"type"] referer:d[@"referer"] userAgent:d[@"ua"]];
    }
}

- (UIWindow *)findKeyWindow {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    return nil;
}

- (void)clampFloatingViews {
    UIWindow *win = [self findKeyWindow];
    if (!win) return;
    if (self.floatingButton) {
        if (!self.fabUserPositioned) self.floatingButton.frame = CGRectMake(win.bounds.size.width - 70, win.bounds.size.height - 175, 54, 54);
        else {
            CGPoint c = self.floatingButton.center;
            c.x = MAX(32, MIN(win.bounds.size.width - 32, c.x));
            c.y = MAX(win.safeAreaInsets.top + 36, MIN(win.bounds.size.height - win.safeAreaInsets.bottom - 36, c.y));
            self.floatingButton.center = c;
        }
    }
    if (self.liveHud) {
        CGFloat hudW = MIN(win.bounds.size.width - 28, 420);
        self.liveHud.frame = CGRectMake((win.bounds.size.width - hudW) / 2.0, win.safeAreaInsets.top + 8, hudW, 92);
    }
}

- (void)attachOverlayToKeyWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [self findKeyWindow];
        if (!win) return;

        if (!self.floatingButton) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            btn.frame = CGRectMake(win.bounds.size.width - 70, win.bounds.size.height - 175, 54, 54);
            btn.backgroundColor = [UIColor colorWithRed:0.06 green:0.52 blue:0.96 alpha:0.95];
            btn.tintColor = [UIColor whiteColor];
            btn.layer.cornerRadius = 27;
            btn.layer.shadowColor = [[UIColor blackColor] CGColor];
            btn.layer.shadowOpacity = 0.35;
            btn.layer.shadowRadius = 8;
            btn.layer.shadowOffset = CGSizeMake(0, 4);
            btn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
            [btn setImage:[UIImage systemImageNamed:@"arrow.down.circle.fill"] forState:UIControlStateNormal];
            [btn addTarget:self action:@selector(onTapFAB) forControlEvents:UIControlEventTouchUpInside];
            [btn addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)]];

            UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(34, -4, 24, 24)];
            badge.backgroundColor = [UIColor systemRedColor];
            badge.textColor = [UIColor whiteColor];
            badge.font = [UIFont boldSystemFontOfSize:11];
            badge.textAlignment = NSTextAlignmentCenter;
            badge.layer.cornerRadius = 12;
            badge.layer.masksToBounds = YES;
            badge.hidden = YES;
            [btn addSubview:badge];

            self.floatingButton = btn;
            self.badgeLabel = badge;
        }
        if (self.floatingButton.superview != win) [win addSubview:self.floatingButton];

        if (!self.liveHud) {
            CGFloat hudW = MIN(win.bounds.size.width - 28, 420);
            MPLiveProgressHUD *hud = [[MPLiveProgressHUD alloc] initWithFrame:CGRectMake((win.bounds.size.width - hudW) / 2.0, win.safeAreaInsets.top + 8, hudW, 92)];
            hud.hidden = YES;
            hud.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
            __weak typeof(self) weakSelf = self;
            hud.onTap = ^{ [weakSelf openHubAtTab:1]; };
            self.liveHud = hud;
        }
        if (self.liveHud.superview != win) [win addSubview:self.liveHud];

        [self updateOverlayVisibility];
        [self refreshBadge];
    });
}

- (void)updateOverlayVisibility {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.floatingButton.hidden = ![MPConfig isSafariOverlayEnabled];
        if (![MPConfig isLiveHudEnabled]) self.liveHud.hidden = YES;
    });
}

- (void)refreshBadge {
    NSUInteger count = self.detectedItems.count;
    self.badgeLabel.hidden = (count == 0);
    self.badgeLabel.text = count > 99 ? @"99+" : [NSString stringWithFormat:@"%lu", (unsigned long)count];
}

- (void)handlePan:(UIPanGestureRecognizer *)gr {
    UIView *v = gr.view, *sv = v.superview;
    if (!sv) return;
    CGPoint t = [gr translationInView:sv];
    CGPoint nc = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    nc.x = MAX(30, MIN(sv.bounds.size.width - 30, nc.x));
    nc.y = MAX(sv.safeAreaInsets.top + 36, MIN(sv.bounds.size.height - sv.safeAreaInsets.bottom - 36, nc.y));
    v.center = nc;
    self.fabUserPositioned = YES;
    [gr setTranslation:CGPointZero inView:sv];
}

- (void)onTapFAB { [self openHubAtTab:0]; }

- (void)openHubAtTab:(NSInteger)tabIndex {
    if (self.activeWebView.URL.absoluteString.length > 8) {
        [self registerMediaURL:self.activeWebView.URL.absoluteString title:self.activeWebView.title ?: @"Current Page" type:@"PAGE" referer:self.activeWebView.URL.absoluteString userAgent:self.currentUserAgent];
    }
    UIWindow *win = [self findKeyWindow];
    UIViewController *root = win.rootViewController;
    while (root.presentedViewController) root = root.presentedViewController;
    if (!root) return;

    MPMediaHubViewController *hub = [[MPMediaHubViewController alloc] init];
    hub.initialTab = tabIndex;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:hub];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [root presentViewController:nav animated:YES completion:nil];
}

@end

static NSString * const kMPSnifferJS =
@"(function(){"
"  if(window.__mpProV13Injected) return;"
"  window.__mpProV13Injected = true;"
"  var ua = navigator.userAgent || '';"
"  var rx = /\\.(m3u8|mpd|mp4|m4v|mkv|webm|mov|avi|flv|wmv|asf|ts|m2ts|mts|3gp|3g2|ogv|vob|rmvb|rm|f4v|mp3|m4a|aac|flac|opus|ogg|oga|wav|wma|alac|aiff|srt|vtt|ass|ssa|ttml|sbv|lrc)(\\?|$|#)/i;"
"  var ctRx = /^(video\\/|audio\\/|application\\/(vnd\\.apple\\.mpegurl|x-mpegurl|dash\\+xml))/i;"
"  function report(u, type){"
"    if(!u || typeof u !== 'string') return;"
"    try { u = new URL(u, location.href).href; } catch(e){}"
"    if(u.indexOf('http') !== 0 && u.indexOf('rtmp') !== 0 && u.indexOf('rtsp') !== 0) return;"
"    try { window.webkit.messageHandlers.mpSniffer.postMessage({url:u, title:document.title || 'Media', type:type || 'STREAM', referer:location.href, ua:ua}); } catch(e){}"
"  }"
"  var origFetch = window.fetch;"
"  if(origFetch){"
"    window.fetch = function(input, init){"
"      var reqUrl = (typeof input === 'string') ? input : (input && input.url);"
"      if(reqUrl && rx.test(reqUrl)) report(reqUrl, 'FETCH');"
"      var p = origFetch.apply(this, arguments);"
"      if(p && p.then){"
"        p.then(function(resp){"
"          try {"
"            var ct = resp && resp.headers && resp.headers.get ? resp.headers.get('content-type') : '';"
"            var finalU = (resp && resp.url) ? resp.url : reqUrl;"
"            if(ct && ctRx.test(ct) && finalU) report(finalU, 'MEDIA-CT');"
"          } catch(e){}"
"        }).catch(function(){});"
"      }"
"      return p;"
"    };"
"  }"
"  var origOpen = XMLHttpRequest.prototype.open;"
"  XMLHttpRequest.prototype.open = function(m, u){"
"    this.__mpUrl = u;"
"    if(u && rx.test(u)) report(u, 'XHR');"
"    this.addEventListener('readystatechange', function(){"
"      if(this.readyState >= 2){"
"        try {"
"          var ct = this.getResponseHeader('content-type') || '';"
"          var fu = this.responseURL || this.__mpUrl;"
"          if(ct && ctRx.test(ct) && fu) report(fu, 'XHR-CT');"
"        } catch(e){}"
"      }"
"    });"
"    return origOpen.apply(this, arguments);"
"  };"
"  function scanDOM(){"
"    document.querySelectorAll('video, audio, source, track').forEach(function(el){"
"      if(el.currentSrc) report(el.currentSrc, el.tagName);"
"      if(el.src) report(el.src, el.tagName);"
"    });"
"    document.querySelectorAll('meta[property=\"og:video\"], meta[property=\"og:video:url\"], meta[property=\"og:video:secure_url\"]').forEach(function(m){"
"      if(m.content) report(m.content, 'OG-VIDEO');"
"    });"
"    document.querySelectorAll('iframe').forEach(function(fr){"
"      var s = fr.src || '';"
"      if(/(youtube|youtu\\.be|vimeo|dailymotion|twitch|streamable|rumble|ok\\.ru)/i.test(s)) report(s, 'EMBED');"
"    });"
"  }"
"  setInterval(scanDOM, 2500);"
"  document.addEventListener('play', scanDOM, true);"
"  scanDOM();"
"})();";

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    if ([MPConfig isDeepSnifferEnabled] && configuration && configuration.userContentController) {
        WKUserContentController *ucc = configuration.userContentController;
        if (!objc_getAssociatedObject(ucc, kMPScriptInjectedKey)) {
            objc_setAssociatedObject(ucc, kMPScriptInjectedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [ucc removeScriptMessageHandlerForName:@"mpSniffer"];
            [ucc addScriptMessageHandler:[MPMediaManager shared] name:@"mpSniffer"];
            WKUserScript *script = [[WKUserScript alloc] initWithSource:kMPSnifferJS injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO];
            [ucc addUserScript:script];
        }
    }
    WKWebView *wv = %orig;
    if (wv) {
        [MPMediaManager shared].activeWebView = wv;
        [[MPMediaManager shared] attachOverlayToKeyWindow];
    }
    return wv;
}

- (WKNavigation *)loadRequest:(NSURLRequest *)request {
    if ([MPConfig isMasterEnabled] && request.URL) {
        if ([[request.URL.scheme lowercaseString] isEqualToString:@"mediapulse"]) {
            NSURLComponents *comps = [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO];
            for (NSURLQueryItem *qi in comps.queryItems) {
                if ([qi.name isEqualToString:@"url"] && qi.value.length >= 8) {
                    [[MPMediaManager shared] registerMediaURL:qi.value title:@"Shortcut URL" type:@"SHORTCUT" referer:qi.value userAgent:[MPMediaManager shared].currentUserAgent];
                    dispatch_async(dispatch_get_main_queue(), ^{ [[MPMediaManager shared] openHubAtTab:0]; });
                    return nil;
                }
            }
        }
    }
    [MPMediaManager shared].activeWebView = self;
    [[MPMediaManager shared] attachOverlayToKeyWindow];
    return %orig;
}

%end

%hook AVURLAsset

+ (instancetype)URLAssetWithURL:(NSURL *)URL options:(NSDictionary<NSString *, id> *)options {
    if ([MPConfig isDeepSnifferEnabled] && URL.absoluteString.length >= 8) {
        NSDictionary *hdrs = options[@"AVURLAssetHTTPHeaderFieldsKey"];
        NSString *ref = [hdrs isKindOfClass:[NSDictionary class]] ? (hdrs[@"Referer"] ?: hdrs[@"referer"]) : nil;
        NSString *ua = [hdrs isKindOfClass:[NSDictionary class]] ? (hdrs[@"User-Agent"] ?: hdrs[@"user-agent"]) : nil;
        [[MPMediaManager shared] registerMediaURL:URL.absoluteString title:[MPMediaManager shared].activeWebView.title ?: URL.lastPathComponent type:@"AVPLAYER" referer:ref ?: [MPMediaManager shared].activeWebView.URL.absoluteString userAgent:ua ?: [MPMediaManager shared].currentUserAgent];
    }
    return %orig;
}

- (instancetype)initWithURL:(NSURL *)URL options:(NSDictionary<NSString *, id> *)options {
    if ([MPConfig isDeepSnifferEnabled] && URL.absoluteString.length >= 8) {
        NSDictionary *hdrs = options[@"AVURLAssetHTTPHeaderFieldsKey"];
        NSString *ref = [hdrs isKindOfClass:[NSDictionary class]] ? (hdrs[@"Referer"] ?: hdrs[@"referer"]) : nil;
        NSString *ua = [hdrs isKindOfClass:[NSDictionary class]] ? (hdrs[@"User-Agent"] ?: hdrs[@"user-agent"]) : nil;
        [[MPMediaManager shared] registerMediaURL:URL.absoluteString title:[MPMediaManager shared].activeWebView.title ?: URL.lastPathComponent type:@"AVPLAYER" referer:ref ?: [MPMediaManager shared].activeWebView.URL.absoluteString userAgent:ua ?: [MPMediaManager shared].currentUserAgent];
    }
    return %orig;
}

%end

%ctor {
    @autoreleasepool { [MPMediaManager shared]; }
}
