#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <signal.h>

@implementation MPConfig

+ (NSDictionary *)loadSettings { return MPLoadSettingsDict(); }
+ (BOOL)isMasterEnabled { return MPGetBoolSetting(@"enabled", YES); }
+ (BOOL)isSafariOverlayEnabled { return [self isMasterEnabled] && MPGetBoolSetting(@"safariOverlay", YES); }
+ (BOOL)isLiveHudEnabled { return [self isMasterEnabled] && MPGetBoolSetting(@"liveHudEnabled", YES); }
+ (BOOL)isDeepSnifferEnabled { return [self isMasterEnabled] && MPGetBoolSetting(@"deepSniffer", YES); }
+ (BOOL)isBackgroundDaemonEnabled { return [self isMasterEnabled] && MPGetBoolSetting(@"backgroundDaemon", YES); }
+ (BOOL)isCookiesSyncEnabled { return MPGetBoolSetting(@"cookiesSync", YES); }
+ (BOOL)isNotificationsEnabled { return MPGetBoolSetting(@"localNotifications", YES); }
+ (BOOL)isClipboardAutoDetectEnabled { return MPGetBoolSetting(@"clipboardDetect", YES); }
+ (BOOL)isCompatRetryEnabled { return MPGetBoolSetting(@"compatRetry", YES); }
+ (BOOL)isPlaylistModeEnabled { return MPGetBoolSetting(@"allowPlaylists", NO); }
+ (BOOL)isTurboMaxSpeedEnabled { return MPGetBoolSetting(@"turboMaxSpeed", YES); }

+ (NSInteger)maxConcurrentDownloads {
    NSInteger c = MPGetIntSetting(@"maxConcurrent", 2);
    if (c < 1) c = 1;
    if (c > 3) c = 3;
    return c;
}

+ (BOOL)isMultiThreadEnabled { return MPGetBoolSetting(@"multiThread", YES); }

+ (NSInteger)threadCount {
    if ([self isTurboMaxSpeedEnabled]) {
        NSInteger count = MPGetIntSetting(@"threadCount", 16);
        if (count < 8) count = 16;
        if (count > 16) count = 16;
        return count;
    }
    NSInteger count = MPGetIntSetting(@"threadCount", 12);
    if (count < 1) count = 1;
    if (count > 16) count = 16;
    return count;
}

+ (NSInteger)concurrentFragments {
    if ([self isTurboMaxSpeedEnabled]) {
        NSInteger f = MPGetIntSetting(@"concurrentFragments", 12);
        if (f < 8) f = 12;
        if (f > 16) f = 16;
        return f;
    }
    NSInteger f = MPGetIntSetting(@"concurrentFragments", 8);
    if (f < 1) f = 1;
    if (f > 16) f = 16;
    return f;
}

+ (BOOL)isAutoSubtitleEnabled { return MPGetBoolSetting(@"autoSubtitles", YES); }
+ (NSString *)preferredSubtitleLang { return MPGetStringSetting(@"subtitleLang", @"ar,en"); }
+ (BOOL)isSpeedPulseProxyEnabled { return MPGetBoolSetting(@"useSpeedPulseProxy", NO); }
+ (NSString *)proxyAddress { return MPGetStringSetting(@"proxyAddress", @"http://127.0.0.1:8899"); }
+ (MPOutputMode)defaultOutputMode { return (MPOutputMode)MPGetIntSetting(@"outputMode", MPOutputModeOriginalCopy); }
+ (NSString *)preferredContainer { return MPGetStringSetting(@"containerFormat", @"auto"); }
+ (NSString *)preferredAudioFormat { return MPGetStringSetting(@"audioFormat", @"m4a"); }
+ (BOOL)autoSaveToPhotos { return MPGetBoolSetting(@"autoSavePhotos", YES); }

+ (NSString *)downloadsDirectory {
    NSString *preset = MPGetStringSetting(@"saveLocationPreset", @"rootless");
    if ([preset isEqualToString:@"mobile"]) {
        return MP_MOBILE_DL_DIR;
    } else if ([preset isEqualToString:@"custom"]) {
        NSString *custom = [MPGetStringSetting(@"customSavePath", MP_DEFAULT_DL_DIR) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *std = [custom stringByStandardizingPath];
        if ([std hasPrefix:@"/var/mobile/"] || [std hasPrefix:@"/var/jb/var/mobile/"]) {
            return std;
        }
    }
    return MP_DEFAULT_DL_DIR;
}

+ (NSString *)filenameTemplate {
    NSString *tpl = MPGetStringSetting(@"filenameTemplate", @"title_id");
    if ([tpl isEqualToString:@"title_quality"]) return @"%(title).100B [%(height)sp].%(ext)s";
    if ([tpl isEqualToString:@"title_date"]) return @"%(upload_date)s - %(title).100B.%(ext)s";
    if ([tpl isEqualToString:@"title_only"]) return @"%(title).120B.%(ext)s";
    return @"%(title).120B [%(id)s].%(ext)s";
}

+ (NSString *)uiLanguage { return MPGetStringSetting(@"uiLanguage", @"auto"); }

+ (BOOL)isArabicUI {
    NSString *lang = [self uiLanguage];
    if ([lang isEqualToString:@"ar"]) return YES;
    if ([lang isEqualToString:@"en"]) return NO;
    NSString *sys = [[NSLocale preferredLanguages] firstObject] ?: @"en";
    return [sys hasPrefix:@"ar"];
}

+ (NSString *)formatElapsedSeconds:(NSTimeInterval)seconds {
    if (seconds < 0) seconds = 0;
    NSInteger total = (NSInteger)llround(seconds);
    NSInteger h = total / 3600;
    NSInteger m = (total % 3600) / 60;
    NSInteger s = total % 60;
    if (h > 0) return [NSString stringWithFormat:@"%02ld:%02ld:%02ld", (long)h, (long)m, (long)s];
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)m, (long)s];
}

+ (NSString *)readIPCToken {
    NSString *tok = [NSString stringWithContentsOfFile:MP_TOKEN_FILE encoding:NSUTF8StringEncoding error:nil];
    return [tok stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

+ (NSString *)localized:(NSString *)key {
    BOOL isAr = [self isArabicUI];

    NSDictionary *ar = @{
        @"APP_TITLE": @"MediaPulse Pro",
        @"TAB_DETECTED": @"المكتشفة",
        @"TAB_ACTIVE": @"التحميل الحي",
        @"TAB_FOLDER": @"مجلد التحميلات",
        @"DETECTED_MEDIA": @"الوسائط المكتشفة في الصفحة",
        @"DOWNLOAD_ORIGINAL": @"أقصى جودة أصلية (4K/60fps/HDR)",
        @"DOWNLOAD_PHOTOS": @"أقصى جودة متوافقة مع ألبوم الصور (MP4)",
        @"DOWNLOAD_AUDIO": @"استخراج أعلى جودة صوت",
        @"DOWNLOAD_PLAYLIST": @"تحميل القائمة كاملة (Playlist)",
        @"CHOOSE_QUALITY": @"اختيار الجودة والصيغة",
        @"PROBING_QUALITIES": @"جاري فحص أقصى الجودات المتاحة والروابط...",
        @"COPY_DIRECT_LINK": @"نسخ الرابط المباشر",
        @"LINK_COPIED": @"تم نسخ الرابط المباشر إلى الحافظة",
        @"SUBTITLES_INCLUDED": @"تضمين الترجمات تلقائياً • سرعة Turbo القصوى",
        @"QUEUED_SUCCESS": @"بدأ التحميل بأقصى سرعة في الخلفية",
        @"DAEMON_OFF": @"الخدمة الخلفية غير متصلة أو متوقفة من الإعدادات",
        @"DRM_TITLE": @"محتوى محمي (DRM)",
        @"DRM_MSG": @"هذا الفيديو محمي بنظام حماية الحقوق الرقمية (DRM/FairPlay/Widevine) ولا يمكن تحميله.",
        @"NO_MEDIA": @"لم يتم رصد فيديو بعد — شغّل الفيديو لثانية أو أضف رابطاً من زر (+)",
        @"NO_ACTIVE": @"لا توجد تحميلات نشطة حالياً",
        @"NO_FILES": @"مجلد التحميلات فارغ حالياً",
        @"CANCEL": @"إغلاق",
        @"PAUSE": @"إيقاف مؤقت",
        @"RESUME": @"استئناف",
        @"STOP": @"إلغاء",
        @"DELETE": @"حذف",
        @"SAVE_PHOTOS": @"حفظ في ألبوم الصور",
        @"EXPORT_FILES": @"حفظ في تطبيق الملفات (Files)",
        @"SHARE_FILE": @"مشاركة / فتح في تطبيق آخر",
        @"SAVED_PHOTOS_OK": @"تم حفظ الفيديو في ألبوم الصور بنجاح ✓",
        @"SAVED_PHOTOS_FAIL": @"تعذّر الحفظ في ألبوم الصور — تأكد من منح إذن الصور",
        @"SPEED": @"السرعة",
        @"ELAPSED": @"المدة",
        @"ETA": @"المتبقي",
        @"SIZE": @"الحجم",
        @"STAGE_QUEUED": @"في الانتظار",
        @"STAGE_STARTING": @"جاري بدء التحميل...",
        @"STAGE_DOWNLOADING": @"جاري التحميل ⚡",
        @"STAGE_MERGING": @"جاري الدمج والمعالجة...",
        @"STAGE_PAUSED": @"متوقف مؤقتاً",
        @"STAGE_COMPLETED": @"مكتمل ✓",
        @"STAGE_FAILED": @"فشل التحميل ✕",
        @"STAGE_CANCELLED": @"ملغي",
        @"STATUS_QUEUED": @"في الانتظار",
        @"STATUS_STARTING": @"جاري البدء",
        @"STATUS_DOWNLOADING": @"جاري التحميل",
        @"STATUS_MERGING": @"جاري الدمج",
        @"STATUS_PAUSED": @"متوقف مؤقتاً",
        @"STATUS_COMPLETED": @"مكتمل",
        @"STATUS_FAILED": @"فشل التحميل",
        @"STATUS_CANCELLED": @"ملغي",
        @"CLEAR_DONE": @"تنظيف",
        @"ADD_URL_TITLE": @"إضافة رابط أو قائمة روابط",
        @"ADD_URL_MSG": @"الصق رابطاً واحداً أو عدة روابط (كل رابط في سطر) للتحميل بالدفعة أو القائمة:",
        @"START_BATCH": @"بدء التحميل",
        @"START_PLAYLIST": @"تحميل كقائمة تشغيل",
        @"CLIPBOARD_FOUND": @"تم رصد رابط في الحافظة — اضغط للتحميل",
        @"NOTIF_START_TITLE": @"بدأ التحميل 🚀",
        @"NOTIF_DONE_TITLE": @"اكتمل التحميل ✓",
        @"NOTIF_FAIL_TITLE": @"فشل التحميل ✕",
        @"HUD_TAP_OPEN": @"اضغط لفتح مدير التحميلات",
        @"HUD_MORE_ACTIVE": @"نشط"
    };

    NSDictionary *en = @{
        @"APP_TITLE": @"MediaPulse Pro",
        @"TAB_DETECTED": @"Detected",
        @"TAB_ACTIVE": @"Live Queue",
        @"TAB_FOLDER": @"Downloads",
        @"DETECTED_MEDIA": @"Detected Media on Page",
        @"DOWNLOAD_ORIGINAL": @"Max Original Quality (4K/60fps/HDR)",
        @"DOWNLOAD_PHOTOS": @"Max Photos-Ready MP4 (H.264/HEVC)",
        @"DOWNLOAD_AUDIO": @"Extract Best Audio Only",
        @"DOWNLOAD_PLAYLIST": @"Download Full Playlist",
        @"CHOOSE_QUALITY": @"Select Quality & Format",
        @"PROBING_QUALITIES": @"Probing maximum available qualities...",
        @"COPY_DIRECT_LINK": @"Copy Direct Link",
        @"LINK_COPIED": @"Direct link copied to clipboard",
        @"SUBTITLES_INCLUDED": @"Auto-subtitles • Turbo Max Speed",
        @"QUEUED_SUCCESS": @"Started Turbo Background Download",
        @"DAEMON_OFF": @"Background Daemon is disabled or unreachable",
        @"DRM_TITLE": @"DRM Protected Content",
        @"DRM_MSG": @"This stream is protected by DRM (FairPlay/Widevine) and cannot be downloaded.",
        @"NO_MEDIA": @"No streams detected yet — play video for 1s or tap (+) to paste URLs",
        @"NO_ACTIVE": @"No active or queued downloads",
        @"NO_FILES": @"Downloads folder is currently empty",
        @"CANCEL": @"Close",
        @"PAUSE": @"Pause",
        @"RESUME": @"Resume",
        @"STOP": @"Stop",
        @"DELETE": @"Delete",
        @"SAVE_PHOTOS": @"Save to Photos",
        @"EXPORT_FILES": @"Export to Files App",
        @"SHARE_FILE": @"Share / Open In...",
        @"SAVED_PHOTOS_OK": @"Saved video to Photos Library ✓",
        @"SAVED_PHOTOS_FAIL": @"Failed to save to Photos — check Photos permission",
        @"SPEED": @"Speed",
        @"ELAPSED": @"Time",
        @"ETA": @"ETA",
        @"SIZE": @"Size",
        @"STAGE_QUEUED": @"Queued",
        @"STAGE_STARTING": @"Starting download...",
        @"STAGE_DOWNLOADING": @"Downloading ⚡",
        @"STAGE_MERGING": @"Merging / Processing...",
        @"STAGE_PAUSED": @"Paused",
        @"STAGE_COMPLETED": @"Completed ✓",
        @"STAGE_FAILED": @"Failed ✕",
        @"STAGE_CANCELLED": @"Cancelled",
        @"STATUS_QUEUED": @"Queued",
        @"STATUS_STARTING": @"Starting",
        @"STATUS_DOWNLOADING": @"Downloading",
        @"STATUS_MERGING": @"Merging",
        @"STATUS_PAUSED": @"Paused",
        @"STATUS_COMPLETED": @"Completed",
        @"STATUS_FAILED": @"Failed",
        @"STATUS_CANCELLED": @"Cancelled",
        @"CLEAR_DONE": @"Clear",
        @"ADD_URL_TITLE": @"Add URL or Batch Links",
        @"ADD_URL_MSG": @"Paste one or multiple URLs (one per line) for batch or playlist download:",
        @"START_BATCH": @"Start Download",
        @"START_PLAYLIST": @"Download Playlist",
        @"CLIPBOARD_FOUND": @"Link found in clipboard — Tap to Download",
        @"NOTIF_START_TITLE": @"Download Started 🚀",
        @"NOTIF_DONE_TITLE": @"Download Completed ✓",
        @"NOTIF_FAIL_TITLE": @"Download Failed ✕",
        @"HUD_TAP_OPEN": @"Tap to open Live Queue",
        @"HUD_MORE_ACTIVE": @"active"
    };

    return (isAr ? ar[key] : en[key]) ?: key;
}

+ (NSDictionary *)sendIPC:(NSDictionary *)payload timeoutSeconds:(int)timeoutSec {
    if (!payload) return nil;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;

    int noSigPipe = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));

    struct timeval tv;
    tv.tv_sec = timeoutSec > 0 ? timeoutSec : 5;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, (const char *)&tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, (const char *)&tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    addr.sin_port = htons(MP_IPC_PORT);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return nil;
    }

    NSMutableDictionary *authPayload = [payload mutableCopy];
    NSString *tok = [self readIPCToken];
    if (tok.length > 0) authPayload[@"token"] = tok;

    NSData *reqData = [NSJSONSerialization dataWithJSONObject:authPayload options:0 error:nil];
    if (!reqData) {
        close(fd);
        return nil;
    }

    NSMutableData *wire = [reqData mutableCopy];
    [wire appendBytes:"\n" length:1];

    const uint8_t *ptr = (const uint8_t *)wire.bytes;
    size_t remaining = wire.length;
    while (remaining > 0) {
        ssize_t written = write(fd, ptr, remaining);
        if (written <= 0) {
            close(fd);
            return nil;
        }
        ptr += written;
        remaining -= (size_t)written;
    }

    NSMutableData *respData = [NSMutableData data];
    char buf[8192];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        [respData appendBytes:buf length:(NSUInteger)n];
        if (memchr(buf, '\n', (size_t)n) != NULL) break;
    }
    close(fd);

    if (respData.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

@end
