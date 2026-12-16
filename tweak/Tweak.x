#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <notify.h>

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
    if (![urlStr hasPrefix:@"http://"] && ![urlStr hasPrefix:@"https://"]) return;

    NSString *lower = [urlStr lowercaseString];
    if ([lower containsString:@".ts?"] || [lower hasSuffix:@".ts"] || [lower containsString:@".m4s"]) {
        return;
    }

    NSString *kind = nil;
    NSString *ext = @"AUTO";

    if ([lower containsString:@".m3u8"]) { kind = @"HLS Stream"; ext = @"M3U8"; }
    else if ([lower containsString:@".mpd"]) { kind = @"DASH 4K Stream"; ext = @"MPD"; }
    else if ([lower containsString:@".mp4"]) { kind = @"Video"; ext = @"MP4"; }
    else if ([lower containsString:@".mkv"]) { kind = @"Matroska Video"; ext = @"MKV"; }
    else if ([lower containsString:@".webm"]) { kind = @"WebM Video"; ext = @"WEBM"; }
    else if ([lower containsString:@".mov"]) { kind = @"QuickTime Video"; ext = @"MOV"; }
    else if ([lower containsString:@".avi"]) { kind = @"AVI Video"; ext = @"AVI"; }
    else if ([lower containsString:@".m4v"]) { kind = @"M4V Video"; ext = @"M4V"; }
    else if ([lower containsString:@".m4a"]) { kind = @"Audio"; ext = @"M4A"; }
    else if ([lower containsString:@".opus"]) { kind = @"Opus Audio"; ext = @"OPUS"; }
    else if ([lower containsString:@".flac"]) { kind = @"FLAC Lossless"; ext = @"FLAC"; }
    else if ([lower containsString:@".aac"]) { kind = @"AAC Audio"; ext = @"AAC"; }
    else if ([lower containsString:@".vtt"]) { kind = @"Subtitle"; ext = @"VTT"; }
    else if ([lower containsString:@".srt"]) { kind = @"Subtitle"; ext = @"SRT"; }
    else if ([lower containsString:@".ass"]) { kind = @"Styled Subtitle"; ext = @"ASS"; }
    else if ([lower containsString:@"youtube.com/watch"] ||
             [lower containsString:@"youtu.be/"] ||
             [lower containsString:@"tiktok.com/"] ||
             [lower containsString:@"instagram.com/reel"] ||
             [lower containsString:@"instagram.com/p/"] ||
             [lower containsString:@"x.com/"] ||
             [lower containsString:@"twitter.com/"]) {
        kind = @"Page Media";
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
        if (self.detectedItems.count > 30) {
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

static void MPSendTaskToDaemon(NSDictionary *payload, void (^completion)(BOOL ok)) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = inet_addr("127.0.0.1");
        addr.sin_port = htons(MP_IPC_PORT);

        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
            close(fd);
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        write(fd, data.bytes, data.length);
        write(fd, "\n", 1);

        char buf[1024];
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);

        BOOL ok = NO;
        if (n > 0) {
            buf[n] = '\0';
            NSString *s = [NSString stringWithUTF8String:buf];
            ok = [s containsString:@"\"ok\":true"] || [s containsString:@"\"ok\": true"];
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
        }
    });
}

@interface MPFloatingController : NSObject <WKScriptMessageHandler>
@property (nonatomic, strong) UIButton *fabButton;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, weak) WKWebView *activeWebView;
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

- (void)attachToWindowIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = [self keyWindow];
        if (!win) return;

        if (!self.fabButton) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(win.bounds.size.width - 68, win.bounds.size.height - 165, 52, 52);
            btn.backgroundColor = [UIColor colorWithRed:0.08 green:0.52 blue:0.98 alpha:0.94];
            btn.layer.cornerRadius = 26;
            btn.layer.shadowColor = [UIColor blackColor].CGColor;
            btn.layer.shadowOpacity = 0.28;
            btn.layer.shadowOffset = CGSizeMake(0, 4);
            btn.layer.shadowRadius = 8;

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:21 weight:UIImageSymbolWeightBold];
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

    NSArray<MPMediaItem *> *items = [[MPMediaSnifferRegistry shared] items];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"]
                                                                   message:(items.count > 0 ? [MPConfig localized:@"DETECTED_MEDIA"] : [MPConfig localized:@"NO_MEDIA"])
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    for (MPMediaItem *item in items) {
        NSString *label = [NSString stringWithFormat:@"[%@] %@ - %@", item.ext, item.kind, item.title];
        if (label.length > 68) {
            label = [[label substringToIndex:65] stringByAppendingString:@"..."];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [self showQualityOptionsForItem:item presenter:rootVC];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.fabButton;
    sheet.popoverPresentationController.sourceRect = self.fabButton.bounds;
    [rootVC presentViewController:sheet animated:YES completion:nil];
}

- (void)showQualityOptionsForItem:(MPMediaItem *)item presenter:(UIViewController *)presenter {
    UIAlertController *opts = [UIAlertController alertControllerWithTitle:item.title
                                                                  message:[MPConfig localized:@"SUBTITLES_INCLUDED"]
                                                           preferredStyle:UIAlertControllerStyleActionSheet];

    void (^dispatchDownload)(MPOutputMode) = ^(MPOutputMode mode) {
        NSDictionary *payload = @{
            @"action": @"enqueue",
            @"url": item.url,
            @"referer": item.referer ?: @"",
            @"mode": @(mode)
        };
        MPSendTaskToDaemon(payload, ^(BOOL ok) {
            NSString *msg = ok ? [MPConfig localized:@"QUEUED_SUCCESS"] : [MPConfig localized:@"DAEMON_OFF"];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:[MPConfig localized:@"APP_TITLE"] message:msg preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [presenter presentViewController:alert animated:YES completion:nil];
        });
    };

    [opts addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DOWNLOAD_ORIGINAL"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        dispatchDownload(MPOutputModeOriginalCopy);
    }]];
    [opts addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DOWNLOAD_PHOTOS"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        dispatchDownload(MPOutputModePhotosMP4);
    }]];
    [opts addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"DOWNLOAD_AUDIO"] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        dispatchDownload(MPOutputModeAudioOnly);
    }]];
    [opts addAction:[UIAlertAction actionWithTitle:[MPConfig localized:@"CANCEL"] style:UIAlertActionStyleCancel handler:nil]];

    opts.popoverPresentationController.sourceView = self.fabButton;
    opts.popoverPresentationController.sourceRect = self.fabButton.bounds;
    [presenter presentViewController:opts animated:YES completion:nil];
}

@end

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
                        "setInterval(function(){ document.querySelectorAll('video,source,audio,track').forEach(function(el){ if(el.src) emit(el.src); if(el.currentSrc) emit(el.currentSrc); }); }, 2500);"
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
    if (request.URL.absoluteString) {
        [[MPMediaSnifferRegistry shared] recordURL:request.URL.absoluteString
                                         pageTitle:self.title ?: @""
                                           referer:request.URL.absoluteString];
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
