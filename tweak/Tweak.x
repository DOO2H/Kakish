#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <UserNotifications/UserNotifications.h>
#import "MPSharedConfig.h"
#import <notify.h>

// ============================================================================
// 1. Domain-Scoped Safari Cookies Exporter (Feature 1: Cookies Sync)
// ============================================================================
static void MPExportNetscapeCookiesForWebView(WKWebView *webView, NSString *targetURLStr, void (^completion)(NSString *netscapeText)) {
    if (![MPConfig isCookiesSyncEnabled] || !webView || !webView.configuration.websiteDataStore.httpCookieStore) {
        if (completion) completion(@"");
        return;
    }
    NSURL *targetURL = [NSURL URLWithString:targetURLStr ?: @""];
    NSString *targetHost = [targetURL.host lowercaseString] ?: @"";
    NSString *pageHost = [webView.URL.host lowercaseString] ?: @"";

    [webView.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        NSMutableString *out = [NSMutableString stringWithString:@"# Netscape HTTP Cookie File\n"];
        NSInteger count = 0;
        for (NSHTTPCookie *c in cookies) {
            NSString *dom = [c.domain lowercaseString] ?: @"";
            NSString *cleanDom = [dom hasPrefix:@"."] ? [dom substringFromIndex:1] : dom;
            BOOL matchesTarget = (targetHost.length > 0 && ([targetHost isEqualToString:cleanDom] || [targetHost hasSuffix:[NSString stringWithFormat:@".%@", cleanDom]]));
            BOOL matchesPage = (pageHost.length > 0 && ([pageHost isEqualToString:cleanDom] || [pageHost hasSuffix:[NSString stringWithFormat:@".%@", cleanDom]]));
            if (!matchesTarget && !matchesPage) continue;

            NSString *includeSub = [dom hasPrefix:@"."] ? @"TRUE" : @"FALSE";
            NSString *path = c.path.length > 0 ? c.path : @"/";
            NSString *sec = c.isSecure ? @"TRUE" : @"FALSE";
            long long exp = c.expiresDate ? (long long)[c.expiresDate timeIntervalSince1970] : 0;
            [out appendFormat:@"%@\t%@\t%@\t%@\t%lld\t%@\t%@\n", dom, includeSub, path, sec, exp, c.name ?: @"", c.value ?: @""];
            count++;
        }
        if (completion) completion(count > 0 ? out : @"");
    }];
}

// ============================================================================
// 2. Detected Media Registry (All Extended Video, Audio & Subtitle Formats)
// ============================================================================
@interface MPMediaItem : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, copy) NSString *ext;
@property (nonatomic, copy) NSString *referer;
@end

@implementation MPMediaItem
@end

@interface MPMediaSnifferRegistry : NSObject
+ (instancetype)shared;
- (void)recordURL:(NSString *)urlStr pageTitle:(NSString *)title referer:(NSString *)referer;
- (NSArray<MPMediaItem *> *)items;
- (void)clear;
@end

@interface MPMediaSnifferRegistry ()
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *seenURLs;
@property (nonatomic, strong) NSMutableArray<MPMediaItem *> *detectedItems;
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
        _seenURLs = [NSMutableOrderedSet orderedSet];
        _detectedItems = [NSMutableArray array];
    }
    return self;
}

- (void)clear {
    @synchronized (self) {
        [self.seenURLs removeAllObjects];
        [self.detectedItems removeAllObjects];
    }
    notify_post(MP_NOTIFY_DETECTED);
}

- (void)recordURL:(NSString *)urlStr pageTitle:(NSString *)title referer:(NSString *)referer {
    if (![MPConfig isDeepSnifferEnabled]) return;
    if (![urlStr isKindOfClass:[NSString class]] || urlStr.length < 8) return;

    NSString *lower = [urlStr lowercaseString];
    BOOL validScheme = [lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"] ||
                       [lower hasPrefix:@"rtmp://"] || [lower hasPrefix:@"rtmps://"] ||
                       [lower hasPrefix:@"rtsp://"] || [lower hasPrefix:@"mms://"];
    if (!validScheme) return;

    // Ignore tiny media transport chunks; capture manifests & full files
    if ([lower containsString:@".m4s"] || [lower containsString:@"/seg-"] || [lower containsString:@"chunk_"]) {
        return;
    }

    NSString *kind = nil;
    NSString *ext = @"AUTO";

    // Live / Streaming Protocols
    if ([lower hasPrefix:@"rtmp://"] || [lower hasPrefix:@"rtmps://"]) { kind = @"RTMP Live Stream"; ext = @"RTMP"; }
    else if ([lower hasPrefix:@"rtsp://"]) { kind = @"RTSP Stream"; ext = @"RTSP"; }
    else if ([lower hasPrefix:@"mms://"]) { kind = @"MMS Stream"; ext = @"MMS"; }
    else if ([lower containsString:@".m3u8"]) { kind = @"HLS Stream"; ext = @"M3U8"; }
    else if ([lower containsString:@".mpd"]) { kind = @"DASH Stream"; ext = @"MPD"; }
    // Extended Video Containers
    else if ([lower containsString:@".mp4"]) { kind = @"Video"; ext = @"MP4"; }
    else if ([lower containsString:@".mkv"]) { kind = @"Matroska Video"; ext = @"MKV"; }
    else if ([lower containsString:@".webm"]) { kind = @"WebM Video"; ext = @"WEBM"; }
    else if ([lower containsString:@".mov"]) { kind = @"QuickTime Video"; ext = @"MOV"; }
    else if ([lower containsString:@".avi"]) { kind = @"AVI Video"; ext = @"AVI"; }
    else if ([lower containsString:@".m4v"]) { kind = @"M4V Video"; ext = @"M4V"; }
    else if ([lower containsString:@".flv"]) { kind = @"Flash Video"; ext = @"FLV"; }
    else if ([lower containsString:@".3gp"]) { kind = @"3GP Video"; ext = @"3GP"; }
    else if ([lower containsString:@".wmv"]) { kind = @"WMV Video"; ext = @"WMV"; }
    else if ([lower containsString:@".asf"]) { kind = @"ASF Video"; ext = @"ASF"; }
    else if ([lower containsString:@".ogv"]) { kind = @"Ogg Video"; ext = @"OGV"; }
    else if ([lower containsString:@".rmvb"]) { kind = @"RealMedia Video"; ext = @"RMVB"; }
    // Extended Audio Formats
    else if ([lower containsString:@".m4a"]) { kind = @"AAC Audio"; ext = @"M4A"; }
    else if ([lower containsString:@".mp3"]) { kind = @"MP3 Audio"; ext = @"MP3"; }
    else if ([lower containsString:@".opus"]) { kind = @"Opus Audio"; ext = @"OPUS"; }
    else if ([lower containsString:@".flac"]) { kind = @"FLAC Lossless"; ext = @"FLAC"; }
    else if ([lower containsString:@".alac"]) { kind = @"ALAC Lossless"; ext = @"ALAC"; }
    else if ([lower containsString:@".aiff"] || [lower containsString:@".aif"]) { kind = @"AIFF Audio"; ext = @"AIFF"; }
    else if ([lower containsString:@".wav"]) { kind = @"WAV PCM Audio"; ext = @"WAV"; }
    else if ([lower containsString:@".aac"]) { kind = @"AAC Audio"; ext = @"AAC"; }
    else if ([lower containsString:@".wma"]) { kind = @"WMA Audio"; ext = @"WMA"; }
    else if ([lower containsString:@".ogg"]) { kind = @"Ogg Audio"; ext = @"OGG"; }
    else if ([lower containsString:@".dts"]) { kind = @"DTS Surround"; ext = @"DTS"; }
    else if ([lower containsString:@".ac3"] || [lower containsString:@".eac3"]) { kind = @"Dolby Audio"; ext = @"AC3"; }
    // Extended Subtitle Formats
    else if ([lower containsString:@".srt"]) { kind = @"Subtitle"; ext = @"SRT"; }
    else if ([lower containsString:@".vtt"]) { kind = @"WebVTT Subtitle"; ext = @"VTT"; }
    else if ([lower containsString:@".ass"] || [lower containsString:@".ssa"]) { kind = @"Styled Subtitle"; ext = @"ASS"; }
    else if ([lower containsString:@".ttml"]) { kind = @"TTML Subtitle"; ext = @"TTML"; }
    else if ([lower containsString:@".dfxp"]) { kind = @"DFXP Subtitle"; ext = @"DFXP"; }
    else if ([lower containsString:@".sbv"]) { kind = @"SBV Subtitle"; ext = @"SBV"; }
    else if ([lower containsString:@".lrc"]) { kind = @"Synced Lyrics"; ext = @"LRC"; }
    // Animated & Major Multi-Quality Video Platforms
    else if ([lower containsString:@".gif"]) { kind = @"Animated GIF"; ext = @"GIF"; }
    else if ([lower containsString:@"youtube.com/watch"] ||
             [lower containsString:@"youtube.com/playlist"] ||
             [lower containsString:@"youtu.be/"] ||
             [lower containsString:@"tiktok.com/"] ||
             [lower containsString:@"instagram.com/reel"] ||
             [lower containsString:@"instagram.com/p/"] ||
             [lower containsString:@"x.com/"] ||
             [lower containsString:@"twitter.com/"] ||
             [lower containsString:@"facebook.com/"] ||
             [lower containsString:@"vimeo.com/"] ||
             [lower containsString:@"dailymotion.com/"] ||
             [lower containsString:@"twitch.tv/"] ||
             [lower containsString:@"soundcloud.com/"] ||
             [lower containsString:@"reddit.com/"]) {
        kind = ([lower containsString:@"playlist"] || [lower containsString:@"list="]) ? @"Playlist / Video" : @"Multi-Quality Media";
        ext = @"SMART";
    }

    if (!kind) return;

    @synchronized (self) {
        if ([self.seenURLs containsObject:urlStr]) return;
        [self.seenURLs addObject:urlStr];

        MPMediaItem *item = [[MPMediaItem alloc] init];
        item.url = urlStr;
        item.title = title.length > 0 ? title : @"Media Stream";
        item.kind = kind;
        item.ext = ext;
        item.referer = referer ?: @"";
        [self.detectedItems insertObject:item atIndex:0];
        if (self.detectedItems.count > 50) {
            [self.detectedItems removeLastObject];
        }
    }
    notify_post(MP_NOTIFY_DETECTED);
}

- (NSArray<MPMediaItem *> *)items {
    @synchronized (self) {
        return [self.detectedItems copy];
    }
}

@end

// ============================================================================
// 3. Live Download Task Cell
// ============================================================================
@interface MPActiveTaskCell : UITableViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statsLabel;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UIButton *pauseResumeBtn;
@property (nonatomic, strong) UIButton *stopBtn;
@property (nonatomic, strong) UIButton *copyActionButton;
@property (nonatomic, strong) UIButton *deleteBtn;
@property (nonatomic, copy) void (^onPauseResume)(void);
@property (nonatomic, copy) void (^onStop)(void);
@property (nonatomic, copy) void (^onCopy)(void);
@property (nonatomic, copy) void (^onDelete)(void);
- (void)configureWithTask:(NSDictionary *)task;
@end

@implementation MPActiveTaskCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont boldSystemFontOfSize:14];
        _titleLabel.numberOfLines = 1;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _statsLabel = [[UILabel alloc] init];
        _statsLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        _statsLabel.textColor = [UIColor secondaryLabelColor];
        _statsLabel.numberOfLines = 1;
        _statsLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _progressBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _progressBar.translatesAutoresizingMaskIntoConstraints = NO;
        _progressBar.tintColor = [UIColor systemBlueColor];

        _pauseResumeBtn = [self makeActionButtonWithSymbol:@"pause.fill" color:[UIColor systemOrangeColor] action:@selector(tapPauseResume)];
        _stopBtn = [self makeActionButtonWithSymbol:@"stop.fill" color:[UIColor systemRedColor] action:@selector(tapStop)];
        _copyActionButton = [self makeActionButtonWithSymbol:@"doc.on.doc" color:[UIColor systemBlueColor] action:@selector(tapCopy)];
        _deleteBtn = [self makeActionButtonWithSymbol:@"trash.fill" color:[UIColor systemGrayColor] action:@selector(tapDelete)];

        UIStackView *btnStack = [[UIStackView alloc] initWithArrangedSubviews:@[_pauseResumeBtn, _stopBtn, _copyActionButton, _deleteBtn]];
        btnStack.axis = UILayoutConstraintAxisHorizontal;
        btnStack.spacing = 10;
        btnStack.distribution = UIStackViewDistributionFillEqually;
        btnStack.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_titleLabel];
        [self.contentView addSubview:_progressBar];
        [self.contentView addSubview:_statsLabel];
        [self.contentView addSubview:btnStack];

        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],

            [_progressBar.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:8],
            [_progressBar.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
            [_progressBar.trailingAnchor constraintEqualToAnchor:_titleLabel.trailingAnchor],

            [_statsLabel.topAnchor constraintEqualToAnchor:_progressBar.bottomAnchor constant:6],
            [_statsLabel.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
            [_statsLabel.trailingAnchor constraintEqualToAnchor:_titleLabel.trailingAnchor],

            [btnStack.topAnchor constraintEqualToAnchor:_statsLabel.bottomAnchor constant:8],
            [btnStack.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
            [btnStack.trailingAnchor constraintEqualToAnchor:_titleLabel.trailingAnchor],
            [btnStack.heightAnchor constraintEqualToConstant:30],
            [btnStack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10]
        ]];
    }
    return self;
}

- (UIButton *)makeActionButtonWithSymbol:(NSString *)symbol color:(UIColor *)color action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
    b.tintColor = color;
    b.backgroundColor = [color colorWithAlphaComponent:0.12];
    b.layer.cornerRadius = 8;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)tapPauseResume { if (self.onPauseResume) self.onPauseResume(); }
- (void)tapStop { if (self.onStop) self.onStop(); }
- (void)tapCopy { if (self.onCopy) self.onCopy(); }
- (void)tapDelete { if (self.onDelete) self.onDelete(); }

- (void)configureWithTask:(NSDictionary *)task {
    NSString *title = task[@"title"] ?: @"Video";
    NSString *qual = task[@"qualityLabel"] ?: @"Original";
    NSString *status = task[@"status"] ?: @"queued";
    double pct = [task[@"progress"] doubleValue];
    NSString *spd = task[@"speed"] ?: @"--";
    NSString *eta = task[@"eta"] ?: @"--";
    NSString *tot = task[@"totalSize"] ?: @"";

    self.titleLabel.text = [NSString stringWithFormat:@"[%@] %@", qual, title];
    self.progressBar.progress = (float)(MAX(0.0, MIN(100.0, pct)) / 100.0);

    NSString *statusText = [MPConfig localized:@"STATUS_QUEUED"];
    UIColor *tint = [UIColor systemBlueColor];
    BOOL isPaused = NO;
    if ([status isEqualToString:@"downloading"]) {
        statusText = [MPConfig localized:@"STATUS_DOWNLOADING"];
        tint = [UIColor systemBlueColor];
    } else if ([status isEqualToString:@"paused"]) {
        statusText = [MPConfig localized:@"STATUS_PAUSED"];
        tint = [UIColor systemOrangeColor];
        isPaused = YES;
    } else if ([status isEqualToString:@"completed"]) {
        statusText = [MPConfig localized:@"STATUS_COMPLETED"];
        tint = [UIColor systemGreenColor];
    } else if ([status isEqualToString:@"failed"]) {
        statusText = [MPConfig localized:@"STATUS_FAILED"];
        tint = [UIColor systemRedColor];
    } else if ([status isEqualToString:@"cancelled"]) {
        statusText = [MPConfig localized:@"STATUS_CANCELLED"];
        tint = [UIColor systemGrayColor];
    }
    self.progressBar.tintColor = tint;

    NSString *sizePart = (tot.length > 0 && ![tot isEqualToString:@"--"]) ? [NSString stringWithFormat:@" • %@", tot] : @"";
    self.statsLabel.text = [NSString stringWithFormat:@"%@ • %.1f%% • %@: %@ • %@: %@%@",
                            statusText, pct, [MPConfig localized:@"SPEED"], spd, [MPConfig localized:@"ETA"], eta, sizePart];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
    NSString *sym = (isPaused || [status isEqualToString:@"failed"] || [status isEqualToString:@"cancelled"]) ? @"play.fill" : @"pause.fill";
    [self.pauseResumeBtn setImage:[UIImage systemImageNamed:sym withConfiguration:cfg] forState:UIControlStateNormal];
}

@end

// ============================================================================
// 4. Quality Selector Modal Controller (Cookies Sync + Direct Link Copy + Playlist)
// ============================================================================
@interface MPQualityPickerController : UITableViewController
@property (nonatomic, strong) MPMediaItem *mediaItem;
@property (nonatomic, weak) WKWebView *sourceWebView;
@property (nonatomic, copy) NSString *exportedCookies;
@property (nonatomic, strong) NSArray<NSDictionary *> *qualities;
@property (nonatomic, copy) NSString *resolvedTitle;
@property (nonatomic, copy) NSString *resolvedDirectURL;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, copy) void (^onDownloadQueued)(void);
@end

@implementation MPQualityPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [MPConfig localized:@"CHOOSE_QUALITY"];
    self.tableView.rowHeight = 62;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:[MPConfig localized:@"COPY_DIRECT_LINK"]
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(copyPrimaryLink)];
    self.isLoading = YES;
    MPExportNetscapeCookiesForWebView(self.sourceWebView, self.mediaItem.url, ^(NSString *netscapeText) {
        self.exportedCookies = netscapeText ?: @"";
        [self probeQualities];
    });
}

- (void)copyPrimaryLink {
    NSString *u = self.resolvedDirectURL.length > 0 ? self.resolvedDirectURL : self.mediaItem.url;
    [UIPasteboard generalPasteboard].string = u ?: @"";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"]
                                                               message:[MPConfig localized:@"LINK_COPIED"]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)probeQualities {
    NSString *url = self.mediaItem.url;
    NSString *ref = self.mediaItem.referer ?: @"";
    NSString *ck = self.exportedCookies ?: @"";
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"probe", @"url": url, @"referer": ref, @"cookies": ck} timeoutSeconds:18];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isLoading = NO;
            if (res && [res[@"ok"] boolValue] && [res[@"qualities"] isKindOfClass:[NSArray class]]) {
                self.qualities = res[@"qualities"];
                NSString *t = res[@"title"];
                if ([t isKindOfClass:[NSString class]] && t.length > 0) self.resolvedTitle = t;
                NSString *du = res[@"directUrl"];
                if ([du isKindOfClass:[NSString class]] && du.length > 0) self.resolvedDirectURL = du;
            } else {
                self.qualities = @[
                    @{@"label": [MPConfig localized:@"DOWNLOAD_ORIGINAL"], @"formatId": @"bv*+ba/b", @"directUrl": url, @"mode": @(MPOutputModeOriginalCopy)},
                    @{@"label": [MPConfig localized:@"DOWNLOAD_PHOTOS"], @"formatId": @"", @"directUrl": url, @"mode": @(MPOutputModePhotosMP4)},
                    @{@"label": [MPConfig localized:@"DOWNLOAD_AUDIO"], @"formatId": @"bestaudio/best", @"directUrl": url, @"mode": @(MPOutputModeAudioOnly)}
                ];
            }
            [self.tableView reloadData];
        });
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.isLoading ? 1 : self.qualities.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"QCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"QCell"];
    }
    if (self.isLoading) {
        cell.textLabel.text = [MPConfig localized:@"PROBING_QUALITIES"];
        cell.detailTextLabel.text = self.mediaItem.title;
        UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spin startAnimating];
        cell.accessoryView = spin;
        return cell;
    }

    NSDictionary *q = self.qualities[indexPath.row];
    cell.textLabel.text = q[@"label"] ?: @"Original";
    cell.textLabel.font = [UIFont boldSystemFontOfSize:14];
    cell.detailTextLabel.text = [MPConfig localized:@"SUBTITLES_INCLUDED"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
    [copyBtn setImage:[UIImage systemImageNamed:@"doc.on.doc" withConfiguration:cfg] forState:UIControlStateNormal];
    copyBtn.frame = CGRectMake(0, 0, 36, 36);
    copyBtn.tag = indexPath.row;
    [copyBtn addTarget:self action:@selector(copyRowDirectLink:) forControlEvents:UIControlEventTouchUpInside];
    cell.accessoryView = copyBtn;
    return cell;
}

- (void)copyRowDirectLink:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.qualities.count) return;
    NSDictionary *q = self.qualities[sender.tag];
    NSString *du = q[@"directUrl"] ?: self.mediaItem.url;
    [UIPasteboard generalPasteboard].string = du ?: @"";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"]
                                                               message:[MPConfig localized:@"LINK_COPIED"]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.isLoading || indexPath.row >= (NSInteger)self.qualities.count) return;

    NSDictionary *q = self.qualities[indexPath.row];
    NSString *targetURL = self.mediaItem.url;
    if ([q[@"formatId"] length] == 0 && [q[@"directUrl"] isKindOfClass:[NSString class]] && [[q[@"directUrl"] lowercaseString] containsString:@".m3u8"]) {
        targetURL = q[@"directUrl"];
    }

    NSDictionary *payload = @{
        @"action": @"enqueue",
        @"url": targetURL,
        @"directUrl": q[@"directUrl"] ?: targetURL,
        @"referer": self.mediaItem.referer ?: @"",
        @"cookies": self.exportedCookies ?: @"",
        @"title": self.resolvedTitle.length > 0 ? self.resolvedTitle : (self.mediaItem.title ?: @"Video"),
        @"formatId": q[@"formatId"] ?: @"",
        @"qualityLabel": q[@"label"] ?: @"Original",
        @"playlist": q[@"playlist"] ?: @NO,
        @"mode": q[@"mode"] ?: @(MPOutputModeOriginalCopy)
    };

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:payload timeoutSeconds:5];
        BOOL ok = (res && [res[@"ok"] boolValue]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) {
                if (self.onDownloadQueued) self.onDownloadQueued();
                [self.navigationController popViewControllerAnimated:YES];
            } else {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"]
                                                                           message:[MPConfig localized:@"DAEMON_OFF"]
                                                                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            }
        });
    });
}

@end

// ============================================================================
// 5. Main In-App Downloads Hub (Detected + Live Queue + Folder + Clipboard + Files Export)
// ============================================================================
@interface MPDownloadsHubController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, weak) WKWebView *sourceWebView;
@property (nonatomic, strong) UISegmentedControl *segmentControl;
@property (nonatomic, strong) UIButton *clipboardBannerBtn;
@property (nonatomic, strong) NSLayoutConstraint *clipBannerHeight;
@property (nonatomic, copy) NSString *clipboardURL;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSArray<MPMediaItem *> *detectedList;
@property (nonatomic, strong) NSArray<NSDictionary *> *activeTasks;
@property (nonatomic, strong) NSArray<NSDictionary *> *folderFiles;
@end

@implementation MPDownloadsHubController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [MPConfig localized:@"APP_TITLE"];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:[MPConfig localized:@"CANCEL"]
                                                                             style:UIBarButtonItemStyleDone
                                                                            target:self
                                                                            action:@selector(closeModal)];

    UIBarButtonItem *addBtn = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                            target:self
                                                                            action:@selector(showBatchAddURLPrompt)];
    UIBarButtonItem *clearBtn = [[UIBarButtonItem alloc] initWithTitle:[MPConfig localized:@"CLEAR_DONE"]
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(clearDoneTapped)];
    self.navigationItem.rightBarButtonItems = @[addBtn, clearBtn];

    self.segmentControl = [[UISegmentedControl alloc] initWithItems:@[
        [MPConfig localized:@"TAB_DETECTED"],
        [MPConfig localized:@"TAB_ACTIVE"],
        [MPConfig localized:@"TAB_FOLDER"]
    ]];
    self.segmentControl.selectedSegmentIndex = 0;
    self.segmentControl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.segmentControl addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];

    self.clipboardBannerBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.clipboardBannerBtn.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.14];
    self.clipboardBannerBtn.layer.cornerRadius = 10;
    self.clipboardBannerBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    self.clipboardBannerBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.clipboardBannerBtn addTarget:self action:@selector(tapClipboardBanner) forControlEvents:UIControlEventTouchUpInside];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.tableView registerClass:[MPActiveTaskCell class] forCellReuseIdentifier:@"ActiveCell"];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    self.emptyLabel.font = [UIFont systemFontOfSize:14];
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:self.segmentControl];
    [self.view addSubview:self.clipboardBannerBtn];
    [self.view addSubview:self.tableView];
    [self.view addSubview:self.emptyLabel];

    self.clipBannerHeight = [self.clipboardBannerBtn.heightAnchor constraintEqualToConstant:0];

    [NSLayoutConstraint activateConstraints:@[
        [self.segmentControl.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.segmentControl.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.segmentControl.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],

        [self.clipboardBannerBtn.topAnchor constraintEqualToAnchor:self.segmentControl.bottomAnchor constant:8],
        [self.clipboardBannerBtn.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.clipboardBannerBtn.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        self.clipBannerHeight,

        [self.tableView.topAnchor constraintEqualToAnchor:self.clipboardBannerBtn.bottomAnchor constant:6],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:self.tableView.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.tableView.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:28],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-28]
    ]];

    [self inspectClipboard];
    [self refreshAllData];
}

- (void)inspectClipboard {
    if (![MPConfig isClipboardAutoDetectEnabled]) {
        self.clipBannerHeight.constant = 0;
        self.clipboardBannerBtn.hidden = YES;
        return;
    }
    NSString *pb = [[UIPasteboard generalPasteboard].string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *low = [pb lowercaseString];
    if (pb.length >= 10 && ([low hasPrefix:@"http://"] || [low hasPrefix:@"https://"] || [low hasPrefix:@"rtmp://"] || [low hasPrefix:@"rtsp://"])) {
        self.clipboardURL = [[pb componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] firstObject];
        [self.clipboardBannerBtn setTitle:[MPConfig localized:@"CLIPBOARD_FOUND"] forState:UIControlStateNormal];
        self.clipboardBannerBtn.hidden = NO;
        self.clipBannerHeight.constant = 36;
    } else {
        self.clipboardURL = nil;
        self.clipboardBannerBtn.hidden = YES;
        self.clipBannerHeight.constant = 0;
    }
}

- (void)tapClipboardBanner {
    if (self.clipboardURL.length < 8) return;
    MPMediaItem *item = [[MPMediaItem alloc] init];
    item.url = self.clipboardURL;
    item.title = self.clipboardURL.lastPathComponent ?: @"Clipboard Media";
    item.kind = @"Clipboard Link";
    item.ext = @"CLIP";
    item.referer = @"";

    MPQualityPickerController *picker = [[MPQualityPickerController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    picker.mediaItem = item;
    picker.sourceWebView = self.sourceWebView;
    __weak typeof(self) weakSelf = self;
    picker.onDownloadQueued = ^{
        weakSelf.segmentControl.selectedSegmentIndex = 1;
        [weakSelf refreshAllData];
    };
    [self.navigationController pushViewController:picker animated:YES];
}

- (void)showBatchAddURLPrompt {
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"ADD_URL_TITLE"]
                                                                    message:[MPConfig localized:@"ADD_URL_MSG"]
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"https://...";
        tf.keyboardType = UIKeyboardTypeURL;
        NSString *pb = [[UIPasteboard generalPasteboard].string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([[pb lowercaseString] hasPrefix:@"http"]) {
            tf.text = pb;
        }
    }];

    void (^submitBatch)(BOOL) = ^(BOOL asPlaylist) {
        NSString *raw = prompt.textFields.firstObject.text ?: @"";
        NSArray *rawLines = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSMutableArray *urls = [NSMutableArray array];
        for (NSString *tok in rawLines) {
            NSString *l = [tok lowercaseString];
            if ([l hasPrefix:@"http://"] || [l hasPrefix:@"https://"] || [l hasPrefix:@"rtmp://"] || [l hasPrefix:@"rtsp://"]) {
                [urls addObject:tok];
            }
        }
        if (urls.count == 0) return;

        if (urls.count == 1 && !asPlaylist) {
            MPMediaItem *item = [[MPMediaItem alloc] init];
            item.url = urls.firstObject;
            item.title = [urls.firstObject lastPathComponent] ?: @"URL Media";
            item.kind = @"Direct URL";
            item.ext = @"URL";
            item.referer = @"";
            MPQualityPickerController *picker = [[MPQualityPickerController alloc] initWithStyle:UITableViewStyleInsetGrouped];
            picker.mediaItem = item;
            picker.sourceWebView = self.sourceWebView;
            __weak typeof(self) weakSelf = self;
            picker.onDownloadQueued = ^{
                weakSelf.segmentControl.selectedSegmentIndex = 1;
                [weakSelf refreshAllData];
            };
            [self.navigationController pushViewController:picker animated:YES];
            return;
        }

        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [MPConfig sendIPC:@{
                @"action": @"enqueue_batch",
                @"urls": urls,
                @"playlist": @(asPlaylist),
                @"mode": @([MPConfig defaultOutputMode])
            } timeoutSeconds:6];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.segmentControl.selectedSegmentIndex = 1;
                [self refreshAllData];
            });
        });
    };

    [prompt addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"START_BATCH"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        submitBatch(NO);
    }]];
    [prompt addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"START_PLAYLIST"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        submitBatch(YES);
    }]];
    [prompt addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self inspectClipboard];
    [self.pollTimer invalidate];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollLiveUpdates) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)closeModal {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)clearDoneTapped {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [MPConfig sendIPC:@{@"action": @"clear_done"} timeoutSeconds:4];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshAllData];
        });
    });
}

- (void)segmentChanged {
    [self refreshAllData];
}

- (void)pollLiveUpdates {
    if (self.segmentControl.selectedSegmentIndex == 1 || self.segmentControl.selectedSegmentIndex == 2) {
        [self refreshAllData];
    }
}

- (void)refreshAllData {
    self.detectedList = [[MPMediaSnifferRegistry shared] items];
    NSInteger seg = self.segmentControl.selectedSegmentIndex;

    if (seg == 0) {
        self.emptyLabel.hidden = (self.detectedList.count > 0);
        self.emptyLabel.text = [MPConfig localized:@"NO_MEDIA"];
        [self.tableView reloadData];
        return;
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (seg == 1) {
            NSDictionary *res = [MPConfig sendIPC:@{@"action": @"status"} timeoutSeconds:3];
            NSArray *tasks = ([res[@"tasks"] isKindOfClass:[NSArray class]]) ? res[@"tasks"] : @[];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.activeTasks = tasks;
                self.emptyLabel.hidden = (tasks.count > 0);
                self.emptyLabel.text = [MPConfig localized:@"NO_ACTIVE"];
                [self.tableView reloadData];
            });
        } else {
            NSDictionary *res = [MPConfig sendIPC:@{@"action": @"list_files"} timeoutSeconds:3];
            NSArray *files = ([res[@"files"] isKindOfClass:[NSArray class]]) ? res[@"files"] : @[];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.folderFiles = files;
                self.emptyLabel.hidden = (files.count > 0);
                self.emptyLabel.text = [MPConfig localized:@"NO_FILES"];
                [self.tableView reloadData];
            });
        }
    });
}

- (void)sendTaskAction:(NSString *)action taskID:(NSString *)tid {
    if (!tid) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [MPConfig sendIPC:@{@"action": action, @"id": tid} timeoutSeconds:4];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshAllData];
        });
    });
}

- (void)showCopiedAlert {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"]
                                                               message:[MPConfig localized:@"LINK_COPIED"]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSInteger seg = self.segmentControl.selectedSegmentIndex;
    if (seg == 0) return self.detectedList.count;
    if (seg == 1) return self.activeTasks.count;
    return self.folderFiles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger seg = self.segmentControl.selectedSegmentIndex;

    if (seg == 1) {
        MPActiveTaskCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ActiveCell" forIndexPath:indexPath];
        NSDictionary *task = self.activeTasks[indexPath.row];
        [cell configureWithTask:task];
        NSString *tid = task[@"id"];
        NSString *st = task[@"status"] ?: @"";
        NSString *directUrl = task[@"directUrl"] ?: task[@"url"] ?: @"";
        __weak typeof(self) weakSelf = self;
        cell.onPauseResume = ^{
            NSString *act = ([st isEqualToString:@"paused"] || [st isEqualToString:@"failed"] || [st isEqualToString:@"cancelled"]) ? @"resume" : @"pause";
            [weakSelf sendTaskAction:act taskID:tid];
        };
        cell.onStop = ^{
            [weakSelf sendTaskAction:@"cancel" taskID:tid];
        };
        cell.onCopy = ^{
            [UIPasteboard generalPasteboard].string = directUrl;
            [weakSelf showCopiedAlert];
        };
        cell.onDelete = ^{
            [weakSelf sendTaskAction:@"delete_task" taskID:tid];
        };
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"StdCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"StdCell"];
    }

    if (seg == 0) {
        MPMediaItem *item = self.detectedList[indexPath.row];
        cell.textLabel.text = [NSString stringWithFormat:@"[%@] %@", item.ext, item.title];
        cell.textLabel.font = [UIFont boldSystemFontOfSize:14];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@", item.kind, item.url];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
        [copyBtn setImage:[UIImage systemImageNamed:@"doc.on.doc" withConfiguration:cfg] forState:UIControlStateNormal];
        copyBtn.frame = CGRectMake(0, 0, 36, 36);
        copyBtn.tag = indexPath.row;
        [copyBtn addTarget:self action:@selector(copyDetectedRow:) forControlEvents:UIControlEventTouchUpInside];
        cell.accessoryView = copyBtn;
    } else {
        NSDictionary *f = self.folderFiles[indexPath.row];
        cell.textLabel.text = f[@"name"] ?: @"File";
        cell.textLabel.font = [UIFont boldSystemFontOfSize:14];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"[%@] • %@", f[@"ext"] ?: @"FILE", f[@"sizeFormatted"] ?: @""];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDetailButton;
    }
    return cell;
}

- (void)copyDetectedRow:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.detectedList.count) return;
    MPMediaItem *item = self.detectedList[sender.tag];
    [UIPasteboard generalPasteboard].string = item.url ?: @"";
    [self showCopiedAlert];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger seg = self.segmentControl.selectedSegmentIndex;

    if (seg == 0 && indexPath.row < (NSInteger)self.detectedList.count) {
        MPMediaItem *item = self.detectedList[indexPath.row];
        MPQualityPickerController *picker = [[MPQualityPickerController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        picker.mediaItem = item;
        picker.sourceWebView = self.sourceWebView;
        __weak typeof(self) weakSelf = self;
        picker.onDownloadQueued = ^{
            weakSelf.segmentControl.selectedSegmentIndex = 1;
            [weakSelf refreshAllData];
        };
        [self.navigationController pushViewController:picker animated:YES];
    } else if (seg == 2 && indexPath.row < (NSInteger)self.folderFiles.count) {
        [self showFileActionsForIndex:indexPath.row];
    }
}

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath {
    if (self.segmentControl.selectedSegmentIndex == 2 && indexPath.row < (NSInteger)self.folderFiles.count) {
        [self showFileActionsForIndex:indexPath.row];
    }
}

- (void)showFileActionsForIndex:(NSInteger)row {
    NSDictionary *f = self.folderFiles[row];
    NSString *path = f[@"path"] ?: @"";
    NSString *name = f[@"name"] ?: @"File";

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
                                                                   message:f[@"sizeFormatted"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SAVE_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [MPConfig sendIPC:@{@"action": @"save_photos", @"path": path} timeoutSeconds:5];
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertController *a = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"]
                                                                           message:[MPConfig localized:@"SAVED_PHOTOS_OK"]
                                                                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            });
        });
    }]];

    if ([[NSFileManager defaultManager] isReadableFileAtPath:path]) {
        // Feature 7: Native Export directly to Apple Files App ("On My iPhone" / iCloud Drive)
        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"EXPORT_FILES"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            NSURL *fileURL = [NSURL fileURLWithPath:path];
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[fileURL] asCopy:YES];
            [self presentViewController:picker animated:YES completion:nil];
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"SHARE_FILE"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            NSURL *fileURL = [NSURL fileURLWithPath:path];
            UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
            avc.popoverPresentationController.sourceView = self.view;
            avc.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
            [self presentViewController:avc animated:YES completion:nil];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DELETE"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [MPConfig sendIPC:@{@"action": @"delete_file", @"path": path} timeoutSeconds:4];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshAllData];
            });
        });
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

// ============================================================================
// 6. Floating Button Overlay + Feature 2 Local Notifications & In-App Toast Banner
// ============================================================================
@interface MPFloatingController : NSObject <WKScriptMessageHandler>
@property (nonatomic, strong) UIButton *fabButton;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, weak) WKWebView *activeWebView;
+ (instancetype)shared;
- (void)attachToWindowIfNeeded;
- (void)refreshVisibility;
- (void)handleTaskCompletionNotification;
- (void)openHubWithInitialURL:(NSString *)urlStr;
@end

@implementation MPFloatingController

+ (instancetype)shared {
    static MPFloatingController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[self alloc] init];
        if ([MPConfig isNotificationsEnabled]) {
            [[UNUserNotificationCenter currentNotificationCenter] requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                                                                                completionHandler:^(BOOL granted, NSError * _Nullable error) {}];
        }
    });
    return inst;
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"mpMediaSniffer"] && [message.body isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = message.body;
        NSString *url = dict[@"url"];
        NSString *title = dict[@"title"] ?: @"";
        NSString *referer = dict[@"referer"] ?: @"";
        [[MPMediaSnifferRegistry shared] recordURL:url pageTitle:title referer:referer];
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

- (void)showInAppToast:(NSString *)title subtitle:(NSString *)subtitle isSuccess:(BOOL)isSuccess {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [self keyWindow];
        if (!win) return;

        UIView *banner = [[UIView alloc] initWithFrame:CGRectMake(16, -90, win.bounds.size.width - 32, 64)];
        banner.backgroundColor = isSuccess ? [UIColor colorWithRed:0.10 green:0.62 blue:0.32 alpha:0.96] : [UIColor colorWithRed:0.82 green:0.20 blue:0.20 alpha:0.96];
        banner.layer.cornerRadius = 14;
        banner.layer.shadowColor = [UIColor blackColor].CGColor;
        banner.layer.shadowOpacity = 0.25;
        banner.layer.shadowOffset = CGSizeMake(0, 4);
        banner.layer.shadowRadius = 8;

        UILabel *lbl1 = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, banner.bounds.size.width - 28, 20)];
        lbl1.text = title;
        lbl1.textColor = [UIColor whiteColor];
        lbl1.font = [UIFont boldSystemFontOfSize:14];

        UILabel *lbl2 = [[UILabel alloc] initWithFrame:CGRectMake(14, 32, banner.bounds.size.width - 28, 20)];
        lbl2.text = subtitle;
        lbl2.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.92];
        lbl2.font = [UIFont systemFontOfSize:12];

        [banner addSubview:lbl1];
        [banner addSubview:lbl2];
        [win addSubview:banner];

        CGFloat topY = win.safeAreaInsets.top + 8;
        [UIView animateWithDuration:0.35 animations:^{
            banner.frame = CGRectMake(16, topY, win.bounds.size.width - 32, 64);
        } completion:^(BOOL finished) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.3 animations:^{
                    banner.alpha = 0.0;
                    banner.frame = CGRectMake(16, -90, win.bounds.size.width - 32, 64);
                } completion:^(BOOL done) {
                    [banner removeFromSuperview];
                }];
            });
        }];
    });
}

- (void)handleTaskCompletionNotification {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *res = [MPConfig sendIPC:@{@"action": @"take_events"} timeoutSeconds:3];
        NSArray *events = [res[@"events"] isKindOfClass:[NSArray class]] ? res[@"events"] : @[];
        if (![MPConfig isNotificationsEnabled]) return;

        for (id candidate in events) {
            if (![candidate isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *ev = candidate;
            NSString *status = ev[@"status"] ?: @"";
            NSString *title = ev[@"title"] ?: @"Media";
            BOOL ok = [status isEqualToString:@"completed"];
            NSString *hdr = ok ? [MPConfig localized:@"NOTIF_DONE_TITLE"] : [MPConfig localized:@"NOTIF_FAIL_TITLE"];

            UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
            content.title = [NSString stringWithFormat:@"MediaPulse Pro — %@", hdr];
            content.body = title;
            content.sound = [UNNotificationSound defaultSound];
            UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[[NSUUID UUID] UUIDString] content:content trigger:nil];
            [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req withCompletionHandler:nil];

            [self showInAppToast:hdr subtitle:title isSuccess:ok];
        }
    });
}

- (void)attachToWindowIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [self keyWindow];
        if (!win) return;

        if (!self.fabButton) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(win.bounds.size.width - 68, win.bounds.size.height - 165, 54, 54);
            btn.backgroundColor = [UIColor colorWithRed:0.06 green:0.48 blue:0.98 alpha:0.95];
            btn.layer.cornerRadius = 27;
            btn.layer.shadowColor = [UIColor blackColor].CGColor;
            btn.layer.shadowOpacity = 0.30;
            btn.layer.shadowOffset = CGSizeMake(0, 4);
            btn.layer.shadowRadius = 8;

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightBold];
            UIImage *icon = [UIImage systemImageNamed:@"arrow.down.circle.fill" withConfiguration:cfg];
            [btn setImage:icon forState:UIControlStateNormal];
            btn.tintColor = [UIColor whiteColor];

            [btn addTarget:self action:@selector(fabTapped) forControlEvents:UIControlEventTouchUpInside];
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
            [btn addGestureRecognizer:pan];

            UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(34, -4, 22, 22)];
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
        [self refreshVisibility];
    });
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
        NSUInteger count = [[MPMediaSnifferRegistry shared] items].count;
        if (count > 0) {
            self.badgeLabel.hidden = NO;
            self.badgeLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)count];
        } else {
            self.badgeLabel.hidden = YES;
        }
    });
}

- (void)openHubWithInitialURL:(NSString *)urlStr {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (urlStr.length >= 8) {
            [[MPMediaSnifferRegistry shared] recordURL:urlStr pageTitle:@"Shared Link" referer:@""];
        }
        [self fabTapped];
    });
}

- (void)fabTapped {
    UIWindow *win = [self keyWindow];
    UIViewController *rootVC = win.rootViewController;
    while (rootVC.presentedViewController) {
        rootVC = rootVC.presentedViewController;
    }
    if (!rootVC) return;

    if (self.activeWebView.URL.absoluteString.length > 0) {
        [[MPMediaSnifferRegistry shared] recordURL:self.activeWebView.URL.absoluteString
                                         pageTitle:self.activeWebView.title ?: @"Current Page"
                                           referer:self.activeWebView.URL.absoluteString];
    }

    MPDownloadsHubController *hub = [[MPDownloadsHubController alloc] init];
    hub.sourceWebView = self.activeWebView;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:hub];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [rootVC presentViewController:nav animated:YES completion:nil];
}

@end

// ============================================================================
// 7. WebKit, Safari & URL Scheme Hooks
// ============================================================================
%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    if (configuration && configuration.userContentController) {
        @try {
            [configuration.userContentController removeScriptMessageHandlerForName:@"mpMediaSniffer"];
        } @catch (NSException *e) {}
        [configuration.userContentController addScriptMessageHandler:[MPFloatingController shared] name:@"mpMediaSniffer"];

        NSString *js = @"(function(){"
                        "if(window.__mpHooked) return; window.__mpHooked=true;"
                        "function emit(u){ try{ if(u && typeof u==='string'){ window.webkit.messageHandlers.mpMediaSniffer.postMessage({url: new URL(u, location.href).href, title: document.title, referer: location.href}); } }catch(e){} }"
                        "const origFetch = window.fetch;"
                        "window.fetch = function(input, init){ try{ emit(typeof input==='string'?input:(input&&input.url)); }catch(e){} return origFetch.apply(this, arguments); };"
                        "const origOpen = XMLHttpRequest.prototype.open;"
                        "XMLHttpRequest.prototype.open = function(m, u){ try{ emit(u); }catch(e){} return origOpen.apply(this, arguments); };"
                        "setInterval(function(){ document.querySelectorAll('video,source,audio,track').forEach(function(el){ if(el.src) emit(el.src); if(el.currentSrc) emit(el.currentSrc); }); }, 2000);"
                        "})();";
        WKUserScript *script = [[WKUserScript alloc] initWithSource:js injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO];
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
    NSString *abs = request.URL.absoluteString;
    if ([abs hasPrefix:@"mediapulse://download?url="]) {
        NSString *encoded = [abs substringFromIndex:[@"mediapulse://download?url=" length]];
        NSString *decoded = [encoded stringByRemovingPercentEncoding] ?: encoded;
        [[MPFloatingController shared] openHubWithInitialURL:decoded];
        return nil;
    }
    if (abs) {
        [[MPMediaSnifferRegistry shared] recordURL:abs
                                         pageTitle:self.title ?: @""
                                           referer:abs];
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
    int token1 = 0, token2 = 0, token3 = 0;
    notify_register_dispatch(MP_NOTIFY_RELOAD, &token1, dispatch_get_main_queue(), ^(int token) {
        [[MPFloatingController shared] refreshVisibility];
    });
    notify_register_dispatch(MP_NOTIFY_DETECTED, &token2, dispatch_get_main_queue(), ^(int token) {
        [[MPFloatingController shared] refreshVisibility];
    });
    notify_register_dispatch(MP_NOTIFY_TASK_DONE, &token3, dispatch_get_main_queue(), ^(int token) {
        [[MPFloatingController shared] handleTaskCompletionNotification];
    });
}
