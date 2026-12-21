#import "MPSharedConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/socket.h>
#import <sys/select.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <notify.h>

@implementation MPConfig

+ (NSDictionary *)loadSettings {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];

    // 1. Try CFPreferences domain first
    CFPreferencesAppSynchronize((__bridge CFStringRef)MP_PREFS_DOMAIN);
    CFArrayRef keys = CFPreferencesCopyKeyList((__bridge CFStringRef)MP_PREFS_DOMAIN,
                                               kCFPreferencesCurrentUser,
                                               kCFPreferencesAnyHost);
    if (keys) {
        CFDictionaryRef cfDict = CFPreferencesCopyMultiple(keys,
                                                           (__bridge CFStringRef)MP_PREFS_DOMAIN,
                                                           kCFPreferencesCurrentUser,
                                                           kCFPreferencesAnyHost);
        if (cfDict) {
            [merged addEntriesFromDictionary:(__bridge NSDictionary *)cfDict];
            CFRelease(cfDict);
        }
        CFRelease(keys);
    }

    // 2. Overlay fallback mobile plist
    NSDictionary *fallbackDict = [NSDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST_FALLBACK];
    if ([fallbackDict isKindOfClass:[NSDictionary class]]) {
        [merged addEntriesFromDictionary:fallbackDict];
    }

    // 3. Overlay primary rootless plist (authoritative)
    NSDictionary *jbDict = [NSDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST];
    if ([jbDict isKindOfClass:[NSDictionary class]]) {
        [merged addEntriesFromDictionary:jbDict];
    }

    return [merged copy];
}

+ (void)saveSettingValue:(id)value forKey:(NSString *)key {
    if (!key) return;

    // Update CFPreferences
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)MP_PREFS_DOMAIN);
    CFPreferencesAppSynchronize((__bridge CFStringRef)MP_PREFS_DOMAIN);

    // Update both plist locations so Safari, Settings, and Daemon always stay in sync
    NSArray<NSString *> *paths = @[MP_PREFS_PLIST, MP_PREFS_PLIST_FALLBACK];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:path] ?: [NSMutableDictionary dictionary];
        if (value) {
            prefs[key] = value;
        } else {
            [prefs removeObjectForKey:key];
        }
        if ([prefs writeToFile:path atomically:YES]) {
            [fm setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:path error:nil];
        }
    }
    notify_post(MP_NOTIFY_RELOAD);
}

+ (void)resetSettings {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:MP_PREFS_PLIST error:nil];
    [fm removeItemAtPath:MP_PREFS_PLIST_FALLBACK error:nil];
    CFArrayRef keys = CFPreferencesCopyKeyList((__bridge CFStringRef)MP_PREFS_DOMAIN,
                                               kCFPreferencesCurrentUser,
                                               kCFPreferencesAnyHost);
    if (keys) {
        CFIndex count = CFArrayGetCount(keys);
        for (CFIndex i = 0; i < count; i++) {
            CFStringRef k = CFArrayGetValueAtIndex(keys, i);
            CFPreferencesSetAppValue(k, NULL, (__bridge CFStringRef)MP_PREFS_DOMAIN);
        }
        CFRelease(keys);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)MP_PREFS_DOMAIN);
    notify_post(MP_NOTIFY_RELOAD);
}

+ (BOOL)isMasterEnabled {
    return MPGetBoolSetting(@"enabled", YES);
}

+ (BOOL)isSafariOverlayEnabled {
    return [self isMasterEnabled] && MPGetBoolSetting(@"safariOverlay", YES);
}

+ (BOOL)isDeepSnifferEnabled {
    return [self isMasterEnabled] && MPGetBoolSetting(@"deepSniffer", YES);
}

+ (BOOL)isBackgroundDaemonEnabled {
    return [self isMasterEnabled] && MPGetBoolSetting(@"backgroundDaemon", YES);
}

+ (BOOL)isLiveHudEnabled {
    return [self isMasterEnabled] && MPGetBoolSetting(@"liveHudEnabled", YES);
}

+ (BOOL)isMultiThreadEnabled {
    return MPGetBoolSetting(@"multiThread", YES);
}

+ (NSInteger)threadCount {
    NSInteger c = MPGetIntSetting(@"threadCount", 16);
    if (c < 1) c = 1;
    if (c > 16) c = 16;
    return c;
}

+ (NSInteger)maxConcurrentDownloads {
    NSInteger c = MPGetIntSetting(@"maxConcurrent", 2);
    if (c < 1) c = 1;
    if (c > 4) c = 4;
    return c;
}

+ (BOOL)isAutoSubtitleEnabled {
    return MPGetBoolSetting(@"autoSubtitles", YES);
}

+ (NSString *)preferredSubtitleLang {
    return MPGetStringSetting(@"subtitleLang", @"ar,en");
}

+ (BOOL)isSpeedPulseProxyEnabled {
    return MPGetBoolSetting(@"useSpeedPulseProxy", NO);
}

+ (NSString *)proxyAddress {
    return MPGetStringSetting(@"proxyAddress", @"http://127.0.0.1:7890");
}

+ (MPOutputMode)defaultOutputMode {
    NSInteger raw = MPGetIntSetting(@"outputMode", MPOutputModeOriginalCopy);
    if (raw < 0 || raw > 2) raw = MPOutputModeOriginalCopy;
    return (MPOutputMode)raw;
}

+ (NSString *)preferredContainer {
    return MPGetStringSetting(@"containerFormat", @"auto");
}

+ (NSString *)preferredAudioFormat {
    return MPGetStringSetting(@"audioFormat", @"m4a");
}

+ (BOOL)autoSaveToPhotos {
    return MPGetBoolSetting(@"autoSavePhotos", YES);
}

+ (NSString *)uiLanguage {
    return MPGetStringSetting(@"uiLanguage", @"auto");
}

+ (BOOL)isArabicUI {
    NSString *lang = [self uiLanguage];
    if ([lang isEqualToString:@"ar"]) return YES;
    if ([lang isEqualToString:@"en"]) return NO;
    NSString *sys = [[NSLocale preferredLanguages] firstObject] ?: @"en";
    return [sys hasPrefix:@"ar"];
}

+ (NSString *)localized:(NSString *)key {
    BOOL ar = [self isArabicUI];
    static NSDictionary *enMap = nil;
    static NSDictionary *arMap = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enMap = @{
            @"APP_TITLE": @"MediaPulse Pro",
            @"TAB_DETECTED": @"Detected",
            @"TAB_LIVE": @"Live Downloads",
            @"SMART_PAGE_TITLE": @"Download Current Page (Smart Extract)",
            @"SMART_PAGE_SUB": @"Best Video + Audio + Subtitles via yt-dlp",
            @"DETECTED_MEDIA": @"Detected Media Streams",
            @"NO_MEDIA": @"No media detected yet. Play a video or use Smart Page Extract.",
            @"NO_DOWNLOADS": @"No active or recent downloads.",
            @"SUBTITLES_INCLUDED": @"Audio & subtitles included automatically",
            @"DOWNLOAD_ORIGINAL": @"Max Quality (Original + Audio + Subs)",
            @"DOWNLOAD_PHOTOS": @"Photos-Ready MP4 (H.264/HEVC + AAC)",
            @"DOWNLOAD_AUDIO": @"Audio Only (Best Quality)",
            @"PROBE_QUALITIES": @"Inspect Qualities (4K/1080p/720p + DRM)",
            @"PROBING": @"Inspecting stream & checking DRM...",
            @"QUEUED_SUCCESS": @"Added to Turbo Download Queue",
            @"DAEMON_OFF": @"Background daemon is unreachable. Open Settings > MediaPulse Pro to verify.",
            @"DAEMON_DISABLED": @"Background daemon is disabled in Settings.",
            @"DAEMON_ONLINE": @"Engine Active",
            @"DAEMON_OFFLINE": @"Engine Offline",
            @"DRM_BLOCKED": @"Protected by DRM (cannot be downloaded)",
            @"PAUSE": @"Pause",
            @"RESUME": @"Resume",
            @"CANCEL": @"Cancel",
            @"RETRY": @"Retry",
            @"SAVE_PHOTOS": @"Save to Photos",
            @"SHARE": @"Share",
            @"SAVED_OK": @"Saved to Photos Library",
            @"SAVE_FAILED": @"Could not save to Photos. Use Share instead.",
            @"CLEAR": @"Clear",
            @"CLOSE": @"Close",
            @"STATUS_QUEUED": @"Queued",
            @"STATUS_PROBING": @"Probing",
            @"STATUS_DOWNLOADING": @"Downloading",
            @"STATUS_MERGING": @"Merging Audio/Subs",
            @"STATUS_PAUSED": @"Paused",
            @"STATUS_COMPLETED": @"Completed",
            @"STATUS_FAILED": @"Failed",
            @"STATUS_CANCELLED": @"Cancelled",
            @"STATUS_DRM": @"DRM Protected",
            @"BEST_AUTO": @"Best Available (4K/8K/HDR)"
        };
        arMap = @{
            @"APP_TITLE": @"MediaPulse Pro",
            @"TAB_DETECTED": @"المكتشفة",
            @"TAB_LIVE": @"التحميل الحي",
            @"SMART_PAGE_TITLE": @"تحميل الصفحة الحالية (استخراج ذكي)",
            @"SMART_PAGE_SUB": @"أفضل فيديو + صوت + ترجمة تلقائيًا عبر yt-dlp",
            @"DETECTED_MEDIA": @"الوسائط المكتشفة في الصفحة",
            @"NO_MEDIA": @"لم يُكتشف رابط مباشر بعد. شغّل الفيديو أو استخدم الاستخراج الذكي.",
            @"NO_DOWNLOADS": @"لا توجد تحميلات نشطة أو سابقة.",
            @"SUBTITLES_INCLUDED": @"يشمل دمج الصوت والترجمة تلقائيًا",
            @"DOWNLOAD_ORIGINAL": @"أقصى جودة أصلية (فيديو + صوت + ترجمة)",
            @"DOWNLOAD_PHOTOS": @"MP4 متوافق مع الصور (H.264/HEVC + AAC)",
            @"DOWNLOAD_AUDIO": @"صوت فقط (أعلى جودة)",
            @"PROBE_QUALITIES": @"فحص الجودات المتاحة (4K/1080p/720p + DRM)",
            @"PROBING": @"جارٍ فحص الجودات والتحقق من حماية DRM...",
            @"QUEUED_SUCCESS": @"تمت الإضافة إلى قائمة التحميل السريع",
            @"DAEMON_OFF": @"تعذر الاتصال بالخدمة الخلفية. تحقق من الإعدادات أو أعد تشغيل الجهاز.",
            @"DAEMON_DISABLED": @"الخدمة الخلفية معطّلة من الإعدادات.",
            @"DAEMON_ONLINE": @"المحرك متصل ونشط",
            @"DAEMON_OFFLINE": @"المحرك غير متصل",
            @"DRM_BLOCKED": @"محمي بنظام DRM (غير قابل للتحميل)",
            @"PAUSE": @"إيقاف مؤقت",
            @"RESUME": @"استئناف",
            @"CANCEL": @"إلغاء",
            @"RETRY": @"إعادة المحاولة",
            @"SAVE_PHOTOS": @"حفظ بالصور",
            @"SHARE": @"مشاركة",
            @"SAVED_OK": @"تم الحفظ في ألبوم الصور",
            @"SAVE_FAILED": @"تعذر الحفظ المباشر، استخدم زر المشاركة.",
            @"CLEAR": @"مسح",
            @"CLOSE": @"إغلاق",
            @"STATUS_QUEUED": @"في الانتظار",
            @"STATUS_PROBING": @"جارٍ الفحص",
            @"STATUS_DOWNLOADING": @"جارٍ التحميل",
            @"STATUS_MERGING": @"دمج الصوت والترجمة",
            @"STATUS_PAUSED": @"متوقف مؤقتًا",
            @"STATUS_COMPLETED": @"مكتمل",
            @"STATUS_FAILED": @"فشل التحميل",
            @"STATUS_CANCELLED": @"ملغى",
            @"STATUS_DRM": @"محمي DRM",
            @"BEST_AUTO": @"أعلى جودة متاحة (4K/8K/HDR)"
        };
    });
    NSDictionary *table = ar ? arMap : enMap;
    return table[key] ?: enMap[key] ?: key;
}

#pragma mark - Timeout-Protected Full-Framing IPC Client

static BOOL MPWriteAll(int fd, const uint8_t *bytes, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, bytes + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}

+ (NSDictionary *)sendDaemonRequestSync:(NSDictionary *)payload timeoutSeconds:(double)timeoutSec {
    if (![payload isKindOfClass:[NSDictionary class]]) {
        return @{@"ok": @NO, @"error": @"invalid_payload"};
    }
    if (timeoutSec <= 0.2) timeoutSec = 2.0;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return @{@"ok": @NO, @"error": @"socket_failed"};
    }

#ifdef SO_NOSIGPIPE
    int noSig = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, sizeof(noSig));
#endif

    // Non-blocking connect with strict timeout so caller NEVER hangs
    int origFlags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, origFlags | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    addr.sin_port = htons(MP_IPC_PORT);

    int connRes = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (connRes < 0) {
        if (errno != EINPROGRESS) {
            close(fd);
            return @{@"ok": @NO, @"error": @"daemon_unreachable"};
        }
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(fd, &wfds);
        struct timeval tv;
        tv.tv_sec = (long)timeoutSec;
        tv.tv_usec = (suseconds_t)((timeoutSec - (long)timeoutSec) * 1000000.0);

        int sel = select(fd + 1, NULL, &wfds, NULL, &tv);
        if (sel <= 0) {
            close(fd);
            return @{@"ok": @NO, @"error": @"connect_timeout"};
        }
        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen);
        if (soErr != 0) {
            close(fd);
            return @{@"ok": @NO, @"error": @"daemon_unreachable"};
        }
    }

    // Restore blocking mode with strict send/receive timeouts
    fcntl(fd, F_SETFL, origFlags);
    struct timeval ioTv;
    ioTv.tv_sec = (long)timeoutSec;
    ioTv.tv_usec = (suseconds_t)((timeoutSec - (long)timeoutSec) * 1000000.0);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &ioTv, sizeof(ioTv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &ioTv, sizeof(ioTv));

    NSError *jsonErr = nil;
    NSData *reqData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonErr];
    if (!reqData || jsonErr) {
        close(fd);
        return @{@"ok": @NO, @"error": @"json_encode_failed"};
    }

    const uint8_t nl = '\n';
    if (!MPWriteAll(fd, (const uint8_t *)reqData.bytes, reqData.length) || !MPWriteAll(fd, &nl, 1)) {
        close(fd);
        return @{@"ok": @NO, @"error": @"write_failed"};
    }

    // Read full response until newline or EOF (no 1024-byte truncation!)
    NSMutableData *respBuf = [NSMutableData dataWithCapacity:4096];
    uint8_t chunk[4096];
    const size_t maxRespBytes = 2 * 1024 * 1024;
    while (respBuf.length < maxRespBytes) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n > 0) {
            [respBuf appendBytes:chunk length:(size_t)n];
            if (memchr(chunk, '\n', (size_t)n) != NULL) break;
        } else if (n == 0) {
            break;
        } else {
            if (errno == EINTR) continue;
            break;
        }
    }
    close(fd);

    if (respBuf.length == 0) {
        return @{@"ok": @NO, @"error": @"empty_response"};
    }

    id parsed = [NSJSONSerialization JSONObjectWithData:respBuf options:0 error:nil];
    if ([parsed isKindOfClass:[NSDictionary class]]) {
        return (NSDictionary *)parsed;
    }
    return @{@"ok": @NO, @"error": @"bad_json_response"};
}

+ (void)sendDaemonRequestAsync:(NSDictionary *)payload
                timeoutSeconds:(double)timeoutSec
                    completion:(void (^)(NSDictionary * _Nullable response))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [self sendDaemonRequestSync:payload timeoutSeconds:timeoutSec];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(res);
            });
        }
    });
}

@end
