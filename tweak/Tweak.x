#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import "MPSharedConfig.h"
#import <notify.h>

#pragma mark - Sniffed Media Model & Registry

@interface MPMediaItem : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, copy) NSString *ext;
@property (nonatomic, copy) NSString *referer;
@property (nonatomic, copy) NSString *origin;
@property (nonatomic, assign) NSInteger priority;
@property (nonatomic, assign) BOOL isSubtitle;
@property (nonatomic, assign) NSTimeInterval detectedAt;
@end

@implementation MPMediaItem
@end

@interface MPMediaSnifferRegistry : NSObject
+ (instancetype)shared;
- (void)recordURL:(NSString *)urlStr
        pageTitle:(NSString *)title
          referer:(NSString *)referer
      contentType:(NSString * _Nullable)contentType
           source:(NSString *)source;
- (NSArray<MPMediaItem *> *)mediaItems;
- (NSArray<NSString *> *)subtitleURLsForReferer:(NSString *)referer;
- (void)clear;
@end

@interface MPMediaSnifferRegistry ()
@property (nonatomic, strong) NSMutableSet<NSString *> *seenURLs;
@property (nonatomic, strong) NSMutableArray<MPMediaItem *> *itemsStorage;
@end

@implementation MPMediaSnifferRegistry

+ (instancetype)shared {
    static MPMediaSnifferRegistry *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[self alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _seenURLs = [NSMutableSet set];
        _itemsStorage = [NSMutableArray array];
    }
    return self;
}

- (void)clear {
    @synchronized (self) {
        [self.seenURLs removeAllObjects];
        [self.itemsStorage removeAllObjects];
    }
    notify_post(MP_NOTIFY_DETECTED);
}

- (BOOL)isNoiseURL:(NSString *)lower {
    if ([lower hasPrefix:@"blob:"] || [lower hasPrefix:@"data:"]) return YES;
    // Skip raw HLS/DASH chunk segments and analytics
    if ([lower containsString:@".ts?"] || [lower hasSuffix:@".ts"] ||
        [lower containsString:@".m4s"] || [lower containsString:@".cmfv"] ||
        [lower containsString:@".cmfa"] || [lower containsString:@"/seg-"] ||
        [lower containsString:@"chunk_"] || [lower containsString:@"fragment"] ||
        [lower containsString:@"google-analytics"] || [lower containsString:@"doubleclick"] ||
        [lower containsString:@"googlesyndication"] || [lower containsString:@".jpg"] ||
        [lower containsString:@".jpeg"] || [lower containsString:@".png"] ||
        [lower containsString:@".webp"] || [lower containsString:@".gif"] ||
        [lower containsString:@".svg"] || [lower containsString:@".css"] ||
        [lower containsString:@".js?"] || [lower hasSuffix:@".js"] ||
        [lower containsString:@".woff"]) {
        return YES;
    }
    return NO;
}

- (void)recordURL:(NSString *)urlStr
        pageTitle:(NSString *)title
          referer:(NSString *)referer
      contentType:(NSString * _Nullable)contentType
           source:(NSString *)source {
    if (![MPConfig isDeepSnifferEnabled]) return;
    if (![urlStr isKindOfClass:[NSString class]] || urlStr.length < 10) return;
    if (![urlStr hasPrefix:@"http://"] && ![urlStr hasPrefix:@"https://"]) return;

    NSString *lower = [urlStr lowercaseString];
    if ([self isNoiseURL:lower]) return;

    NSString *ct = [contentType lowercaseString] ?: @"";
    NSString *kind = nil;
    NSString *ext = @"AUTO";
    NSInteger prio = 50;
    BOOL isSub = NO;

    // 1. Check manifests (HLS / DASH) with Master priority boosting!
    if ([lower containsString:@".m3u8"] || [ct containsString:@"mpegurl"]) {
        BOOL looksMaster = ([lower containsString:@"master"] || [lower containsString:@"playlist"] || [lower containsString:@"index"] || [lower containsString:@"manifest"]);
        BOOL looksSubOrAudioOnly = ([lower containsString:@"audio_"] || [lower containsString:@"sub_"] || [lower containsString:@"caption"]);
        if (looksMaster && !looksSubOrAudioOnly) {
            kind = @"Master HLS Stream";
            ext = @"HLS";
            prio = 100;
        } else if (looksSubOrAudioOnly) {
            kind = @"HLS Track";
            ext = @"M3U8";
            prio = 55;
        } else {
            kind = @"HLS Stream";
            ext = @"M3U8";
            prio = 85;
        }
    } else if ([lower containsString:@".mpd"] || [ct containsString:@"dash+xml"]) {
        kind = @"DASH 4K Stream";
        ext = @"MPD";
        prio = 100;
    }
    // 2. Subtitles (stored and auto-paired with page videos!)
    else if ([lower containsString:@".vtt"] || [ct containsString:@"text/vtt"]) {
        kind = @"Subtitle (VTT)"; ext = @"VTT"; prio = 30; isSub = YES;
    } else if ([lower containsString:@".srt"] || [ct containsString:@"subrip"]) {
        kind = @"Subtitle (SRT)"; ext = @"SRT"; prio = 30; isSub = YES;
    } else if ([lower containsString:@".ass"] || [lower containsString:@".ssa"]) {
        kind = @"Subtitle (ASS)"; ext = @"ASS"; prio = 30; isSub = YES;
    }
    // 3. Direct Video formats (by URL or Content-Type)
    else if ([lower containsString:@".mp4"] || [ct containsString:@"video/mp4"]) {
        kind = @"MP4 Video"; ext = @"MP4"; prio = 80;
    } else if ([lower containsString:@".mkv"] || [ct containsString:@"matroska"]) {
        kind = @"MKV Video"; ext = @"MKV"; prio = 80;
    } else if ([lower containsString:@".webm"] || [ct containsString:@"video/webm"]) {
        kind = @"WebM Video"; ext = @"WEBM"; prio = 80;
    } else if ([lower containsString:@".mov"] || [ct containsString:@"quicktime"]) {
        kind = @"MOV Video"; ext = @"MOV"; prio = 78;
    } else if ([lower containsString:@".avi"]) {
        kind = @"AVI Video"; ext = @"AVI"; prio = 76;
    } else if ([lower containsString:@".m4v"]) {
        kind = @"M4V Video"; ext = @"M4V"; prio = 76;
    } else if ([lower containsString:@".flv"]) {
        kind = @"FLV Video"; ext = @"FLV"; prio = 75;
    } else if ([ct hasPrefix:@"video/"]) {
        kind = @"Stream Video"; ext = @"VID"; prio = 82;
    }
    // 4. Audio formats
    else if ([lower containsString:@".m4a"] || [ct containsString:@"audio/mp4"]) {
        kind = @"M4A Audio"; ext = @"M4A"; prio = 60;
    } else if ([lower containsString:@".mp3"] || [ct containsString:@"audio/mpeg"]) {
        kind = @"MP3 Audio"; ext = @"MP3"; prio = 60;
    } else if ([lower containsString:@".flac"] || [ct containsString:@"audio/flac"]) {
        kind = @"FLAC Lossless"; ext = @"FLAC"; prio = 62;
    } else if ([lower containsString:@".opus"] || [ct containsString:@"audio/opus"]) {
        kind = @"Opus Audio"; ext = @"OPUS"; prio = 60;
    } else if ([lower containsString:@".wav"] || [ct containsString:@"audio/wav"]) {
        kind = @"WAV Audio"; ext = @"WAV"; prio = 60;
    } else if ([ct hasPrefix:@"audio/"]) {
        kind = @"Audio Stream"; ext = @"AUD"; prio = 58;
    }
    // 5. Native AVURLAsset capture even without extension
    else if ([source isEqualToString:@"AVAsset"]) {
        kind = @"Native Player Stream"; ext = @"AV"; prio = 92;
    }

    if (!kind) return;

    @synchronized (self) {
        if ([self.seenURLs containsObject:urlStr]) return;
        [self.seenURLs addObject:urlStr];

        MPMediaItem *item = [[MPMediaItem alloc] init];
        item.url = urlStr;
        item.title = (title.length > 0) ? title : ([NSURL URLWithString:urlStr].host ?: @"Media Stream");
        item.kind = kind;
        item.ext = ext;
        item.referer = referer ?: @"";
        NSURL *refURL = [NSURL URLWithString:item.referer];
        if (refURL.scheme && refURL.host) {
            item.origin = [NSString stringWithFormat:@"%@://%@", refURL.scheme, refURL.host];
        } else {
            item.origin = @"";
        }
        item.priority = prio;
        item.isSubtitle = isSub;
        item.detectedAt = [[NSDate date] timeIntervalSince1970];

        [self.itemsStorage addObject:item];
        if (self.itemsStorage.count > 50) {
            [self.itemsStorage removeObjectAtIndex:0];
        }
    }
    notify_post(MP_NOTIFY_DETECTED);
}

- (NSArray<MPMediaItem *> *)mediaItems {
    @synchronized (self) {
        NSArray *sorted = [self.itemsStorage sortedArrayUsingComparator:^NSComparisonResult(MPMediaItem *a, MPMediaItem *b) {
            if (a.priority != b.priority) {
                return (a.priority > b.priority) ? NSOrderedAscending : NSOrderedDescending;
            }
            return (a.detectedAt > b.detectedAt) ? NSOrderedAscending : NSOrderedDescending;
        }];
        return sorted;
    }
}

- (NSArray<NSString *> *)subtitleURLsForReferer:(NSString *)referer {
    NSMutableArray *res = [NSMutableArray array];
    @synchronized (self) {
        for (MPMediaItem *item in self.itemsStorage) {
            if (item.isSubtitle) {
                if (referer.length == 0 || [item.referer isEqualToString:referer]) {
                    [res addObject:item.url];
                }
            }
        }
    }
    return res;
}

@end

#pragma mark - Safari Cookie & User-Agent Extractor

static void MPExtractSafariSession(WKWebView * _Nullable webView, NSString *targetURL, void (^completion)(NSString *cookiesNetscape, NSString *userAgent)) {
    NSString *defaultUA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
    __block NSString *resolvedUA = defaultUA;
    NSMutableArray<NSHTTPCookie *> *allCookies = [NSMutableArray array];
    NSArray *shared = [NSHTTPCookieStorage sharedHTTPCookieStorage].cookies;
    if (shared) [allCookies addObjectsFromArray:shared];

    dispatch_group_t grp = dispatch_group_create();

    if (webView) {
        dispatch_group_enter(grp);
        dispatch_async(dispatch_get_main_queue(), ^{
            [webView.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
                if (cookies) {
                    @synchronized (allCookies) {
                        [allCookies addObjectsFromArray:cookies];
                    }
                }
                dispatch_group_leave(grp);
            }];
        });

        dispatch_group_enter(grp);
        dispatch_async(dispatch_get_main_queue(), ^{
            [webView evaluateJavaScript:@"navigator.userAgent" completionHandler:^(id res, NSError *err) {
                if ([res isKindOfClass:[NSString class]] && [res length] > 10) {
                    resolvedUA = res;
                }
                dispatch_group_leave(grp);
            }];
        });
    }

    dispatch_group_notify(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableString *netscape = [NSMutableString string];
        NSMutableSet *seen = [NSMutableSet set];
        NSURL *tUrl = [NSURL URLWithString:targetURL];
        NSString *targetHost = [tUrl.host lowercaseString] ?: @"";

        for (NSHTTPCookie *c in allCookies) {
            NSString *dom = [c.domain lowercaseString] ?: @"";
            NSString *cleanDom = [dom hasPrefix:@"."] ? [dom substringFromIndex:1] : dom;
            if (targetHost.length > 0 && cleanDom.length > 0) {
                if (![targetHost isEqualToString:cleanDom] && ![targetHost hasSuffix:[@"." stringByAppendingString:cleanDom]]) {
                    continue;
                }
            }
            NSString *dedup = [NSString stringWithFormat:@"%@|%@|%@", dom, c.path ?: @"/", c.name ?: @""];
            if ([seen containsObject:dedup]) continue;
            [seen addObject:dedup];

            BOOL includeSub = [dom hasPrefix:@"."];
            NSString *exp = c.expiresDate ? [NSString stringWithFormat:@"%.0f", [c.expiresDate timeIntervalSince1970]] : @"0";
            [netscape appendFormat:@"%@\t%@\t%@\t%@\t%@\t%@\t%@\n",
             dom,
             includeSub ? @"TRUE" : @"FALSE",
             c.path ?: @"/",
             c.isSecure ? @"TRUE" : @"FALSE",
             exp,
             c.name ?: @"",
             c.value ?: @""];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(netscape, resolvedUA);
        });
    });
}

#pragma mark - Live Dashboard Sheet (Zero-Freeze 2-Tab UI)

@interface MPDashboardViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, weak) WKWebView *webView;
@property (nonatomic, strong) UISegmentedControl *tabs;
@property (nonatomic, strong) UILabel *daemonStatusLabel;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSArray<MPMediaItem *> *detectedItems;
@property (nonatomic, strong) NSArray<NSDictionary *> *liveTasks;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) BOOL isFetchingStatus;
@property (nonatomic, assign) BOOL daemonOnline;
@property (nonatomic, assign) NSInteger initialTab;
@end

@implementation MPDashboardViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.detectedItems = [[MPMediaSnifferRegistry shared] mediaItems];
    self.liveTasks = @[];

    // Header Bar
    UIView *header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.text = [MPConfig localized:@"APP_TITLE"];
    titleLbl.font = [UIFont boldSystemFontOfSize:19];
    [header addSubview:titleLbl];

    self.daemonStatusLabel = [[UILabel alloc] init];
    self.daemonStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.daemonStatusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.daemonStatusLabel.textColor = [UIColor secondaryLabelColor];
    self.daemonStatusLabel.text = @"...";
    [header addSubview:self.daemonStatusLabel];

    UIButton *clearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clearBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [clearBtn setTitle:[MPConfig localized:@"CLEAR"] forState:UIControlStateNormal];
    [clearBtn addTarget:self action:@selector(clearTapped) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:clearBtn];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setTitle:[MPConfig localized:@"CLOSE"] forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [closeBtn addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:closeBtn];

    // Segmented Tabs
    self.tabs = [[UISegmentedControl alloc] initWithItems:@[
        [MPConfig localized:@"TAB_DETECTED"],
        [MPConfig localized:@"TAB_LIVE"]
    ]];
    self.tabs.translatesAutoresizingMaskIntoConstraints = NO;
    self.tabs.selectedSegmentIndex = self.initialTab;
    [self.tabs addTarget:self action:@selector(tabChanged) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:self.tabs];

    // TableView
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 86;
    [self.view addSubview:self.tableView];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    self.emptyLabel.font = [UIFont systemFontOfSize:14];
    self.tableView.backgroundView = self.emptyLabel;

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [header.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [header.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [header.heightAnchor constraintEqualToConstant:44],

        [titleLbl.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [titleLbl.topAnchor constraintEqualToAnchor:header.topAnchor],

        [self.daemonStatusLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [self.daemonStatusLabel.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:2],

        [closeBtn.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [closeBtn.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [clearBtn.trailingAnchor constraintEqualToAnchor:closeBtn.leadingAnchor constant:-14],
        [clearBtn.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [self.tabs.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:10],
        [self.tabs.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.tabs.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],

        [self.tableView.topAnchor constraintEqualToAnchor:self.tabs.bottomAnchor constant:10],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    [self checkDaemonHealthAsync];
    [self fetchLiveStatusAsync];
    [self startPolling];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)startPolling {
    [self.pollTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 repeats:YES block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) { [timer invalidate]; return; }
        if (s.tabs.selectedSegmentIndex == 0) {
            s.detectedItems = [[MPMediaSnifferRegistry shared] mediaItems];
            [s.tableView reloadData];
            [s updateEmptyState];
        } else {
            [s fetchLiveStatusAsync];
        }
    }];
}

- (void)checkDaemonHealthAsync {
    __weak typeof(self) weakSelf = self;
    [MPConfig sendDaemonRequestAsync:@{@"action": @"ping"} timeoutSeconds:1.8 completion:^(NSDictionary *res) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        BOOL ok = [res[@"ok"] boolValue];
        s.daemonOnline = ok;
        if (ok) {
            NSString *engines = [NSString stringWithFormat:@"● %@ (yt-dlp:%@ aria2:%@ ff:%@)",
                                 [MPConfig localized:@"DAEMON_ONLINE"],
                                 [res[@"yt_dlp"] boolValue] ? @"✓" : @"✗",
                                 [res[@"aria2c"] boolValue] ? @"✓" : @"✗",
                                 [res[@"ffmpeg"] boolValue] ? @"✓" : @"✗"];
            s.daemonStatusLabel.text = engines;
            s.daemonStatusLabel.textColor = [UIColor systemGreenColor];
        } else {
            s.daemonStatusLabel.text = [NSString stringWithFormat:@"● %@", [MPConfig localized:@"DAEMON_OFFLINE"]];
            s.daemonStatusLabel.textColor = [UIColor systemRedColor];
        }
    }];
}

- (void)fetchLiveStatusAsync {
    if (self.isFetchingStatus) return;
    self.isFetchingStatus = YES;
    __weak typeof(self) weakSelf = self;
    [MPConfig sendDaemonRequestAsync:@{@"action": @"status"} timeoutSeconds:1.8 completion:^(NSDictionary *res) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.isFetchingStatus = NO;
        if ([res[@"ok"] boolValue] && [res[@"tasks"] isKindOfClass:[NSArray class]]) {
            s.daemonOnline = YES;
            s.liveTasks = res[@"tasks"];
            if (s.tabs.selectedSegmentIndex == 1) {
                [s.tableView reloadData];
                [s updateEmptyState];
            }
        }
    }];
}

- (void)tabChanged {
    // ZERO BLOCKING: immediately render cached data, refresh in background
    if (self.tabs.selectedSegmentIndex == 0) {
        self.detectedItems = [[MPMediaSnifferRegistry shared] mediaItems];
        [self.tableView reloadData];
        [self updateEmptyState];
    } else {
        [self.tableView reloadData];
        [self updateEmptyState];
        [self fetchLiveStatusAsync];
    }
}

- (void)updateEmptyState {
    if (self.tabs.selectedSegmentIndex == 0) {
        BOOL hasPage = (self.webView.URL.absoluteString.length > 8);
        self.emptyLabel.text = (self.detectedItems.count == 0 && !hasPage) ? [MPConfig localized:@"NO_MEDIA"] : @"";
    } else {
        self.emptyLabel.text = (self.liveTasks.count == 0) ? [MPConfig localized:@"NO_DOWNLOADS"] : @"";
    }
}

- (void)clearTapped {
    if (self.tabs.selectedSegmentIndex == 0) {
        [[MPMediaSnifferRegistry shared] clear];
        self.detectedItems = @[];
        [self.tableView reloadData];
        [self updateEmptyState];
    } else {
        __weak typeof(self) weakSelf = self;
        [MPConfig sendDaemonRequestAsync:@{@"action": @"clear_finished"} timeoutSeconds:2.0 completion:^(NSDictionary *res) {
            [weakSelf fetchLiveStatusAsync];
        }];
    }
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showToast:(NSString *)text {
    UILabel *toast = [[UILabel alloc] init];
    toast.text = text;
    toast.textColor = [UIColor whiteColor];
    toast.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.84];
    toast.font = [UIFont boldSystemFontOfSize:13];
    toast.textAlignment = NSTextAlignmentCenter;
    toast.numberOfLines = 2;
    toast.layer.cornerRadius = 12;
    toast.clipsToBounds = YES;
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:toast];
    [NSLayoutConstraint activateConstraints:@[
        [toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toast.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-22],
        [toast.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor constant:-40],
        [toast.heightAnchor constraintGreaterThanOrEqualToConstant:40]
    ]];
    toast.layoutMargins = UIEdgeInsetsMake(8, 16, 8, 16);
    toast.alpha = 0;
    [UIView animateWithDuration:0.2 animations:^{ toast.alpha = 1; } completion:^(BOOL f) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.25 animations:^{ toast.alpha = 0; } completion:^(BOOL fin) {
                [toast removeFromSuperview];
            }];
        });
    }];
}

#pragma mark - Enqueue & Quality Picker

- (void)enqueueURL:(NSString *)url
             title:(NSString *)title
           referer:(NSString *)referer
            origin:(NSString *)origin
              mode:(MPOutputMode)mode
         maxHeight:(NSInteger)maxHeight {
    NSArray<NSString *> *subs = [[MPMediaSnifferRegistry shared] subtitleURLsForReferer:referer];
    __weak typeof(self) weakSelf = self;
    MPExtractSafariSession(self.webView, url, ^(NSString *cookiesNetscape, NSString *userAgent) {
        NSDictionary *payload = @{
            @"action": @"enqueue",
            @"url": url ?: @"",
            @"title": title ?: @"Media",
            @"referer": referer ?: @"",
            @"origin": origin ?: @"",
            @"userAgent": userAgent ?: @"",
            @"cookies": cookiesNetscape ?: @"",
            @"subtitleUrls": subs ?: @[],
            @"mode": @(mode),
            @"maxHeight": @(maxHeight)
        };
        [MPConfig sendDaemonRequestAsync:payload timeoutSeconds:2.5 completion:^(NSDictionary *res) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if ([res[@"ok"] boolValue]) {
                [s showToast:[MPConfig localized:@"QUEUED_SUCCESS"]];
                s.tabs.selectedSegmentIndex = 1;
                [s tabChanged];
            } else {
                NSString *err = res[@"error"] ?: @"daemon_unreachable";
                NSString *msg = [err isEqualToString:@"daemon_disabled"]
                    ? [MPConfig localized:@"DAEMON_DISABLED"]
                    : [NSString stringWithFormat:@"%@ (%@)", [MPConfig localized:@"DAEMON_OFF"], err];
                UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"] message:msg preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [s presentViewController:a animated:YES completion:nil];
            }
        }];
    });
}

- (void)presentDownloadOptionsForURL:(NSString *)url title:(NSString *)title referer:(NSString *)referer origin:(NSString *)origin {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:(title.length > 60 ? [title substringToIndex:60] : title)
                                                                   message:[MPConfig localized:@"SUBTITLES_INCLUDED"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DOWNLOAD_ORIGINAL"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf enqueueURL:url title:title referer:referer origin:origin mode:MPOutputModeOriginalCopy maxHeight:0];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DOWNLOAD_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf enqueueURL:url title:title referer:referer origin:origin mode:MPOutputModePhotosMP4 maxHeight:0];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DOWNLOAD_AUDIO"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf enqueueURL:url title:title referer:referer origin:origin mode:MPOutputModeAudioOnly maxHeight:0];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"PROBE_QUALITIES"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf runQualityProbeForURL:url title:title referer:referer origin:origin];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)runQualityProbeForURL:(NSString *)url title:(NSString *)title referer:(NSString *)referer origin:(NSString *)origin {
    [self showToast:[MPConfig localized:@"PROBING"]];
    __weak typeof(self) weakSelf = self;
    MPExtractSafariSession(self.webView, url, ^(NSString *cookiesNetscape, NSString *userAgent) {
        NSDictionary *payload = @{
            @"action": @"probe",
            @"url": url ?: @"",
            @"title": title ?: @"",
            @"referer": referer ?: @"",
            @"userAgent": userAgent ?: @"",
            @"cookies": cookiesNetscape ?: @""
        };
        [MPConfig sendDaemonRequestAsync:payload timeoutSeconds:12.0 completion:^(NSDictionary *res) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (![res[@"ok"] boolValue]) {
                [s showToast:[MPConfig localized:@"DAEMON_OFF"]];
                return;
            }
            if ([res[@"isDRM"] boolValue]) {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"STATUS_DRM"]
                                                                           message:[NSString stringWithFormat:@"%@\n%@", [MPConfig localized:@"DRM_BLOCKED"], res[@"drmReason"] ?: @""]
                                                                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [s presentViewController:a animated:YES completion:nil];
                return;
            }
            NSArray *quals = [res[@"qualities"] isKindOfClass:[NSArray class]] ? res[@"qualities"] : @[];
            NSString *resolvedTitle = [res[@"title"] isKindOfClass:[NSString class]] ? res[@"title"] : title;
            UIAlertController *qSheet = [UIAlertController alertControllerWithTitle:resolvedTitle
                                                                            message:[MPConfig localized:@"SUBTITLES_INCLUDED"]
                                                                     preferredStyle:UIAlertControllerStyleActionSheet];
            for (NSDictionary *q in quals) {
                NSString *lbl = q[@"label"] ?: @"Best";
                NSInteger h = [q[@"height"] integerValue];
                [qSheet addAction:[UIAlertAction actionWithTitle:lbl style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                    [s enqueueURL:url title:resolvedTitle referer:referer origin:origin mode:[MPConfig defaultOutputMode] maxHeight:h];
                }]];
            }
            [qSheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
            qSheet.popoverPresentationController.sourceView = s.view;
            qSheet.popoverPresentationController.sourceRect = CGRectMake(s.view.bounds.size.width / 2.0, s.view.bounds.size.height / 2.0, 1, 1);
            [s presentViewController:qSheet animated:YES completion:nil];
        }];
    });
}

#pragma mark - UITableViewDataSource & Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (self.tabs.selectedSegmentIndex == 0) ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.tabs.selectedSegmentIndex == 0) {
        if (section == 0) return (self.webView.URL.absoluteString.length > 8) ? 1 : 0;
        return self.detectedItems.count;
    }
    return self.liveTasks.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.tabs.selectedSegmentIndex == 0) {
        return (section == 0) ? nil : (self.detectedItems.count > 0 ? [MPConfig localized:@"DETECTED_MEDIA"] : nil);
    }
    return nil;
}

- (NSString *)localizedStatus:(NSString *)st {
    if ([st isEqualToString:@"queued"]) return [MPConfig localized:@"STATUS_QUEUED"];
    if ([st isEqualToString:@"probing"]) return [MPConfig localized:@"STATUS_PROBING"];
    if ([st isEqualToString:@"downloading"]) return [MPConfig localized:@"STATUS_DOWNLOADING"];
    if ([st isEqualToString:@"merging"]) return [MPConfig localized:@"STATUS_MERGING"];
    if ([st isEqualToString:@"paused"]) return [MPConfig localized:@"STATUS_PAUSED"];
    if ([st isEqualToString:@"completed"]) return [MPConfig localized:@"STATUS_COMPLETED"];
    if ([st isEqualToString:@"failed"]) return [MPConfig localized:@"STATUS_FAILED"];
    if ([st isEqualToString:@"cancelled"]) return [MPConfig localized:@"STATUS_CANCELLED"];
    if ([st isEqualToString:@"drm_blocked"]) return [MPConfig localized:@"STATUS_DRM"];
    return st ?: @"";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.tabs.selectedSegmentIndex == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DetCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"DetCell"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        cell.textLabel.numberOfLines = 2;
        cell.detailTextLabel.numberOfLines = 1;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        if (indexPath.section == 0) {
            cell.textLabel.text = [NSString stringWithFormat:@"⚡ %@", [MPConfig localized:@"SMART_PAGE_TITLE"]];
            cell.textLabel.font = [UIFont boldSystemFontOfSize:15];
            cell.textLabel.textColor = [UIColor systemBlueColor];
            cell.detailTextLabel.text = self.webView.title.length > 0 ? self.webView.title : self.webView.URL.host;
        } else {
            MPMediaItem *item = self.detectedItems[indexPath.row];
            cell.textLabel.text = [NSString stringWithFormat:@"[%@] %@", item.ext, item.title];
            cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
            cell.textLabel.textColor = [UIColor labelColor];
            NSString *host = [NSURL URLWithString:item.url].host ?: @"";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@", item.kind, host];
        }
        return cell;
    }

    // Live Downloads Cell
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"LiveCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"LiveCell"];
    }
    NSDictionary *task = self.liveTasks[indexPath.row];
    NSString *title = task[@"title"] ?: @"Media";
    NSString *st = task[@"status"] ?: @"queued";
    double pct = [task[@"progress"] doubleValue];
    NSString *spd = task[@"speed"] ?: @"";
    NSString *eta = task[@"eta"] ?: @"";
    NSString *eng = task[@"engine"] ?: @"";
    NSInteger elapsed = [task[@"elapsed"] integerValue];
    NSString *err = task[@"error"] ?: @"";

    cell.textLabel.numberOfLines = 2;
    cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    cell.textLabel.text = title;

    NSMutableString *meta = [NSMutableString stringWithFormat:@"[%@] %@", eng, [self localizedStatus:st]];
    if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"merging"] || [st isEqualToString:@"paused"]) {
        [meta appendFormat:@" • %.1f%%", pct];
        if (spd.length > 0) [meta appendFormat:@" • %@", spd];
        if (eta.length > 0) [meta appendFormat:@" • ETA %@", eta];
        if (elapsed > 0) [meta appendFormat:@" • %lds", (long)elapsed];
    } else if (([st isEqualToString:@"failed"] || [st isEqualToString:@"drm_blocked"]) && err.length > 0) {
        [meta appendFormat:@" • %@", err];
    }
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.text = meta;

    if ([st isEqualToString:@"completed"]) {
        cell.detailTextLabel.textColor = [UIColor systemGreenColor];
    } else if ([st isEqualToString:@"failed"] || [st isEqualToString:@"drm_blocked"]) {
        cell.detailTextLabel.textColor = [UIColor systemRedColor];
    } else if ([st isEqualToString:@"paused"]) {
        cell.detailTextLabel.textColor = [UIColor systemOrangeColor];
    } else {
        cell.detailTextLabel.textColor = [UIColor systemBlueColor];
    }

    // Compact progress indicator accessory
    UIProgressView *pv = (UIProgressView *)cell.accessoryView;
    if (![pv isKindOfClass:[UIProgressView class]]) {
        pv = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        pv.frame = CGRectMake(0, 0, 74, 4);
        cell.accessoryView = pv;
    }
    pv.progress = (float)MAX(0.0, MIN(1.0, pct / 100.0));
    pv.hidden = !([st isEqualToString:@"downloading"] || [st isEqualToString:@"merging"] || [st isEqualToString:@"paused"]);
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.tabs.selectedSegmentIndex == 0) {
        if (indexPath.section == 0) {
            NSString *pageUrl = self.webView.URL.absoluteString ?: @"";
            NSString *pageTitle = self.webView.title.length > 0 ? self.webView.title : (self.webView.URL.host ?: @"Page Media");
            NSString *origin = (self.webView.URL.scheme && self.webView.URL.host)
                ? [NSString stringWithFormat:@"%@://%@", self.webView.URL.scheme, self.webView.URL.host] : @"";
            [self presentDownloadOptionsForURL:pageUrl title:pageTitle referer:pageUrl origin:origin];
        } else {
            MPMediaItem *item = self.detectedItems[indexPath.row];
            [self presentDownloadOptionsForURL:item.url title:item.title referer:item.referer origin:item.origin];
        }
        return;
    }

    // Live Task Actions
    NSDictionary *task = self.liveTasks[indexPath.row];
    NSString *tid = task[@"id"];
    NSString *st = task[@"status"];
    NSString *outPath = task[@"outputPath"];

    UIAlertController *act = [UIAlertController alertControllerWithTitle:task[@"title"]
                                                                 message:([task[@"error"] length] > 0 ? task[@"error"] : outPath)
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    if ([st isEqualToString:@"downloading"]) {
        [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"PAUSE"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            [MPConfig sendDaemonRequestAsync:@{@"action": @"pause", @"id": tid} timeoutSeconds:2.0 completion:^(NSDictionary *r) { [weakSelf fetchLiveStatusAsync]; }];
        }]];
    } else if ([st isEqualToString:@"paused"]) {
        [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"RESUME"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            [MPConfig sendDaemonRequestAsync:@{@"action": @"resume", @"id": tid} timeoutSeconds:2.0 completion:^(NSDictionary *r) { [weakSelf fetchLiveStatusAsync]; }];
        }]];
    }

    if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"paused"] || [st isEqualToString:@"queued"]) {
        [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull a) {
            [MPConfig sendDaemonRequestAsync:@{@"action": @"cancel", @"id": tid} timeoutSeconds:2.0 completion:^(NSDictionary *r) { [weakSelf fetchLiveStatusAsync]; }];
        }]];
    }

    if ([st isEqualToString:@"failed"] || [st isEqualToString:@"cancelled"]) {
        [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"RETRY"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            [MPConfig sendDaemonRequestAsync:@{@"action": @"retry", @"id": tid} timeoutSeconds:2.0 completion:^(NSDictionary *r) { [weakSelf fetchLiveStatusAsync]; }];
        }]];
    }

    if ([st isEqualToString:@"completed"] && outPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:outPath]) {
        if (UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(outPath)) {
            [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SAVE_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
                UISaveVideoAtPathToSavedPhotosAlbum(outPath, weakSelf, @selector(video:didFinishSavingWithError:contextInfo:), NULL);
            }]];
        }
        [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SHARE"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            NSURL *fUrl = [NSURL fileURLWithPath:outPath];
            UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[fUrl] applicationActivities:nil];
            avc.popoverPresentationController.sourceView = weakSelf.view;
            avc.popoverPresentationController.sourceRect = CGRectMake(weakSelf.view.bounds.size.width / 2.0, weakSelf.view.bounds.size.height / 2.0, 1, 1);
            [weakSelf presentViewController:avc animated:YES completion:nil];
        }]];
    }

    [act addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CLOSE"] style:UIAlertActionStyleCancel handler:nil]];
    act.popoverPresentationController.sourceView = self.view;
    act.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    [self presentViewController:act animated:YES completion:nil];
}

- (void)video:(NSString *)videoPath didFinishSavingWithError:(NSError *)error contextInfo:(void *)contextInfo {
    [self showToast:(error ? [MPConfig localized:@"SAVE_FAILED"] : [MPConfig localized:@"SAVED_OK"])];
}

@end

#pragma mark - Floating FAB & Live Progress Pill Controller

@interface MPFloatingController : NSObject <WKScriptMessageHandler>
@property (nonatomic, strong) UIButton *fabButton;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIButton *hudPill;
@property (nonatomic, weak) WKWebView *activeWebView;
@property (nonatomic, strong) NSTimer *hudTimer;
@property (nonatomic, strong) NSMutableSet<NSString *> *autoSavedTaskIds;
+ (instancetype)shared;
- (void)attachToWindowIfNeeded;
- (void)refreshVisibility;
@end

@implementation MPFloatingController

+ (instancetype)shared {
    static MPFloatingController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[self alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _autoSavedTaskIds = [NSMutableSet set];
    }
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"mpMediaSniffer"] && [message.body isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = message.body;
        NSString *url = dict[@"url"];
        NSString *title = dict[@"title"] ?: @"";
        NSString *referer = dict[@"referer"] ?: @"";
        NSString *ct = dict[@"ct"];
        [[MPMediaSnifferRegistry shared] recordURL:url pageTitle:title referer:referer contentType:ct source:@"JS"];
    }
}

- (UIWindow *)keyWindow {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

- (void)attachToWindowIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [self keyWindow];
        if (!win) return;

        if (!self.fabButton) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(win.bounds.size.width - 66, win.bounds.size.height - 170, 52, 52);
            btn.backgroundColor = [UIColor colorWithRed:0.06 green:0.48 blue:0.96 alpha:0.95];
            btn.layer.cornerRadius = 26;
            btn.layer.shadowColor = [UIColor blackColor].CGColor;
            btn.layer.shadowOpacity = 0.28;
            btn.layer.shadowOffset = CGSizeMake(0, 4);
            btn.layer.shadowRadius = 8;

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightBold];
            UIImage *icon = [UIImage systemImageNamed:@"arrow.down.circle.fill" withConfiguration:cfg];
            [btn setImage:icon forState:UIControlStateNormal];
            btn.tintColor = [UIColor whiteColor];

            [btn addTarget:self action:@selector(fabTapped) forControlEvents:UIControlEventTouchUpInside];
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
            [btn addGestureRecognizer:pan];

            UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(32, -4, 22, 22)];
            badge.backgroundColor = [UIColor systemRedColor];
            badge.textColor = [UIColor whiteColor];
            badge.font = [UIFont boldSystemFontOfSize:11];
            badge.textAlignment = NSTextAlignmentCenter;
            badge.layer.cornerRadius = 11;
            badge.clipsToBounds = YES;
            badge.hidden = YES;
            [btn addSubview:badge];

            self.fabButton = btn;
            self.badgeLabel = badge;
            [win addSubview:btn];
        } else if (self.fabButton.superview != win) {
            [win addSubview:self.fabButton];
        }

        if (!self.hudPill) {
            UIButton *pill = [UIButton buttonWithType:UIButtonTypeCustom];
            pill.frame = CGRectMake((win.bounds.size.width - 230) / 2.0, 56, 230, 32);
            pill.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.84];
            pill.layer.cornerRadius = 16;
            pill.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
            [pill setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            pill.hidden = YES;
            [pill addTarget:self action:@selector(hudTapped) forControlEvents:UIControlEventTouchUpInside];
            self.hudPill = pill;
            [win addSubview:pill];
        } else if (self.hudPill.superview != win) {
            [win addSubview:self.hudPill];
        }

        [self ensureHudPolling];
        [self refreshVisibility];
    });
}

- (void)ensureHudPolling {
    if (self.hudTimer) return;
    __weak typeof(self) weakSelf = self;
    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || ![MPConfig isLiveHudEnabled]) {
            s.hudPill.hidden = YES;
            return;
        }
        [MPConfig sendDaemonRequestAsync:@{@"action": @"status"} timeoutSeconds:1.2 completion:^(NSDictionary *res) {
            if (![res[@"ok"] boolValue] || ![res[@"tasks"] isKindOfClass:[NSArray class]]) {
                s.hudPill.hidden = YES;
                return;
            }
            NSArray *tasks = res[@"tasks"];
            NSDictionary *active = nil;
            for (NSDictionary *t in tasks) {
                NSString *st = t[@"status"];
                if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"merging"]) {
                    active = t;
                    break;
                }
                // Safe Safari-side auto-save to Photos for newly completed PhotosMP4 tasks
                if ([st isEqualToString:@"completed"] && [MPConfig autoSaveToPhotos] && [t[@"mode"] integerValue] == MPOutputModePhotosMP4) {
                    NSString *tid = t[@"id"];
                    NSString *p = t[@"outputPath"];
                    if (tid && p.length > 0 && ![s.autoSavedTaskIds containsObject:tid]) {
                        [s.autoSavedTaskIds addObject:tid];
                        if (UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(p)) {
                            UISaveVideoAtPathToSavedPhotosAlbum(p, nil, nil, NULL);
                        }
                    }
                }
            }
            if (active) {
                double pct = [active[@"progress"] doubleValue];
                NSString *spd = active[@"speed"] ?: @"";
                NSString *eta = active[@"eta"] ?: @"";
                NSMutableString *txt = [NSMutableString stringWithFormat:@"⬇ %.0f%%", pct];
                if (spd.length > 0) [txt appendFormat:@" • %@", spd];
                if (eta.length > 0) [txt appendFormat:@" • %@", eta];
                [s.hudPill setTitle:txt forState:UIControlStateNormal];
                s.hudPill.hidden = NO;
            } else {
                s.hudPill.hidden = YES;
            }
        }];
    }];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!sup) return;
    CGPoint delta = [pan translationInView:sup];
    CGPoint center = CGPointMake(v.center.x + delta.x, v.center.y + delta.y);
    center.x = MAX(32, MIN(sup.bounds.size.width - 32, center.x));
    center.y = MAX(64, MIN(sup.bounds.size.height - 64, center.y));
    v.center = center;
    [pan setTranslation:CGPointZero inView:sup];
}

- (void)refreshVisibility {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL show = [MPConfig isSafariOverlayEnabled];
        self.fabButton.hidden = !show;
        NSUInteger count = [[MPMediaSnifferRegistry shared] mediaItems].count;
        if (count > 0) {
            self.badgeLabel.hidden = NO;
            self.badgeLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)count];
        } else {
            self.badgeLabel.hidden = YES;
        }
    });
}

- (void)presentDashboardWithTab:(NSInteger)tabIdx {
    UIWindow *win = [self keyWindow];
    UIViewController *rootVC = win.rootViewController;
    while (rootVC.presentedViewController) {
        if ([rootVC.presentedViewController isKindOfClass:[MPDashboardViewController class]]) {
            return;
        }
        rootVC = rootVC.presentedViewController;
    }
    if (!rootVC) return;

    MPDashboardViewController *dash = [[MPDashboardViewController alloc] init];
    dash.webView = self.activeWebView;
    dash.initialTab = tabIdx;
    if (@available(iOS 15.0, *)) {
        dash.modalPresentationStyle = UIModalPresentationPageSheet;
        UISheetPresentationController *sheet = dash.sheetPresentationController;
        if (sheet) {
            sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
            sheet.prefersGrabberVisible = YES;
        }
    }
    [rootVC presentViewController:dash animated:YES completion:nil];
}

- (void)fabTapped {
    [self presentDashboardWithTab:0];
}

- (void)hudTapped {
    [self presentDashboardWithTab:1];
}

@end

#pragma mark - Hooks (WKWebView + AVURLAsset + UIWindow)

static NSString *MPGetSnifferJS(void) {
    return @"(function(){"
            "if(window.__mpHookedV2) return; window.__mpHookedV2=true;"
            "const seen = new Set();"
            "function emit(u, ct){"
            "  try{"
            "    if(!u || typeof u!=='string' || u.startsWith('blob:') || u.startsWith('data:')) return;"
            "    const abs = new URL(u, location.href).href;"
            "    const key = abs + '|' + (ct||'');"
            "    if(seen.has(key)) return; seen.add(key);"
            "    window.webkit.messageHandlers.mpMediaSniffer.postMessage({url: abs, title: document.title || '', referer: location.href, ct: ct || ''});"
            "  }catch(e){}"
            "}"
            "const origFetch = window.fetch;"
            "window.fetch = function(input, init){"
            "  const reqUrl = (typeof input==='string') ? input : (input && input.url);"
            "  emit(reqUrl, '');"
            "  return origFetch.apply(this, arguments).then(function(resp){"
            "    try{"
            "      const ct = resp.headers && resp.headers.get ? (resp.headers.get('content-type') || '') : '';"
            "      if(ct && /video|audio|mpegurl|dash|vtt|subrip/i.test(ct)){ emit(resp.url || reqUrl, ct); }"
            "    }catch(e){}"
            "    return resp;"
            "  });"
            "};"
            "const origOpen = XMLHttpRequest.prototype.open;"
            "XMLHttpRequest.prototype.open = function(m, u){ this.__mpUrl = u; emit(u, ''); return origOpen.apply(this, arguments); };"
            "const origSend = XMLHttpRequest.prototype.send;"
            "XMLHttpRequest.prototype.send = function(){"
            "  this.addEventListener('readystatechange', function(){"
            "    if(this.readyState >= 2){"
            "      try{"
            "        const ct = this.getResponseHeader('content-type') || '';"
            "        if(ct && /video|audio|mpegurl|dash|vtt|subrip/i.test(ct)){ emit(this.responseURL || this.__mpUrl, ct); }"
            "      }catch(e){}"
            "    }"
            "  });"
            "  return origSend.apply(this, arguments);"
            "};"
            "function scanDOM(){"
            "  try{"
            "    document.querySelectorAll('video,source,audio,track').forEach(function(el){"
            "      if(el.src) emit(el.src, el.tagName==='TRACK' ? 'text/vtt' : '');"
            "      if(el.currentSrc) emit(el.currentSrc, '');"
            "    });"
            "  }catch(e){}"
            "}"
            "let scanTimer = null;"
            "const mo = new MutationObserver(function(){ if(!scanTimer){ scanTimer=setTimeout(function(){ scanTimer=null; scanDOM(); }, 900); } });"
            "if(document.documentElement){ mo.observe(document.documentElement, {childList:true, subtree:true, attributes:true, attributeFilter:['src']}); }"
            "document.addEventListener('DOMContentLoaded', scanDOM);"
            "setTimeout(scanDOM, 1500);"
            "})();";
}

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    if (configuration && configuration.userContentController) {
        @try {
            [configuration.userContentController removeScriptMessageHandlerForName:@"mpMediaSniffer"];
        } @catch (NSException *e) {}
        [configuration.userContentController addScriptMessageHandler:[MPFloatingController shared] name:@"mpMediaSniffer"];

        WKUserScript *script = [[WKUserScript alloc] initWithSource:MPGetSnifferJS()
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                   forMainFrameOnly:NO];
        [configuration.userContentController addUserScript:script];
    }
    WKWebView *wv = %orig;
    [MPFloatingController shared].activeWebView = wv;
    [[MPFloatingController shared] attachToWindowIfNeeded];
    return wv;
}

- (WKNavigation *)loadRequest:(NSURLRequest *)request {
    [MPFloatingController shared].activeWebView = self;
    [[MPFloatingController shared] attachToWindowIfNeeded];
    return %orig;
}

%end

%hook AVURLAsset

- (instancetype)initWithURL:(NSURL *)URL options:(NSDictionary<NSString *, id> *)options {
    if (URL && ([URL.scheme isEqualToString:@"http"] || [URL.scheme isEqualToString:@"https"])) {
        WKWebView *wv = [MPFloatingController shared].activeWebView;
        [[MPMediaSnifferRegistry shared] recordURL:URL.absoluteString
                                         pageTitle:wv.title ?: URL.host ?: @"Native Stream"
                                           referer:wv.URL.absoluteString ?: @""
                                       contentType:nil
                                            source:@"AVAsset"];
    }
    return %orig;
}

%end

%hook UIWindow

- (void)makeKeyAndVisible {
    %orig;
    [[MPFloatingController shared] attachToWindowIfNeeded];
}

%end

%ctor {
    int token1 = 0, token2 = 0;
    notify_register_dispatch(MP_NOTIFY_RELOAD, &token1, dispatch_get_main_queue(), ^(int token) {
        [[MPFloatingController shared] refreshVisibility];
    });
    notify_register_dispatch(MP_NOTIFY_DETECTED, &token2, dispatch_get_main_queue(), ^(int token) {
        [[MPFloatingController shared] refreshVisibility];
    });
}
