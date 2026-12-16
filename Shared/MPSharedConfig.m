#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>

@implementation MPConfig

+ (NSDictionary *)loadSettings {
    return MPLoadSettingsDict();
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

+ (BOOL)isCookiesSyncEnabled {
    return MPGetBoolSetting(@"cookiesSync", YES);
}

+ (BOOL)isNotificationsEnabled {
    return MPGetBoolSetting(@"localNotifications", YES);
}

+ (BOOL)isClipboardAutoDetectEnabled {
    return MPGetBoolSetting(@"clipboardDetect", YES);
}

+ (BOOL)isCompatRetryEnabled {
    return MPGetBoolSetting(@"compatRetry", YES);
}

+ (BOOL)isPlaylistModeEnabled {
    return MPGetBoolSetting(@"allowPlaylists", NO);
}

+ (NSInteger)maxConcurrentDownloads {
    NSInteger c = MPGetIntSetting(@"maxConcurrent", 2);
    if (c < 1) c = 1;
    if (c > 3) c = 3;
    return c;
}

+ (BOOL)isMultiThreadEnabled {
    return MPGetBoolSetting(@"multiThread", YES);
}

+ (NSInteger)threadCount {
    NSInteger count = MPGetIntSetting(@"threadCount", 12);
    if (count < 1) count = 1;
    if (count > 16) count = 16;
    return count;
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
    return MPGetStringSetting(@"proxyAddress", @"http://127.0.0.1:8899");
}

+ (MPOutputMode)defaultOutputMode {
    return (MPOutputMode)MPGetIntSetting(@"outputMode", MPOutputModeOriginalCopy);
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

+ (NSString *)downloadsDirectory {
    NSString *preset = MPGetStringSetting(@"saveLocationPreset", @"rootless");
    if ([preset isEqualToString:@"mobile"]) {
        return MP_MOBILE_DL_DIR;
    } else if ([preset isEqualToString:@"custom"]) {
        NSString *custom = [MPGetStringSetting(@"customSavePath", MP_DEFAULT_DL_DIR) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([custom hasPrefix:@"/var/mobile/"] || [custom hasPrefix:@"/var/jb/var/mobile/"]) {
            return custom;
        }
    }
    return MP_DEFAULT_DL_DIR;
}

+ (NSString *)filenameTemplate {
    NSString *tpl = MPGetStringSetting(@"filenameTemplate", @"title_id");
    if ([tpl isEqualToString:@"title_quality"]) {
        return @"%(title).100B [%(height)sp].%(ext)s";
    } else if ([tpl isEqualToString:@"title_date"]) {
        return @"%(upload_date)s - %(title).100B.%(ext)s";
    } else if ([tpl isEqualToString:@"title_only"]) {
        return @"%(title).120B.%(ext)s";
    }
    return @"%(title).120B [%(id)s].%(ext)s";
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
    BOOL isAr = [self isArabicUI];

    NSDictionary *ar = @{
        @"APP_TITLE": @"MediaPulse Pro",
        @"TAB_DETECTED": @"المكتشفة",
        @"TAB_ACTIVE": @"التحميل الحي",
        @"TAB_FOLDER": @"مجلد التحميلات",
        @"DETECTED_MEDIA": @"الوسائط المكتشفة في الصفحة",
        @"DOWNLOAD_ORIGINAL": @"أفضل جودة أصلية (Stream Copy)",
        @"DOWNLOAD_PHOTOS": @"جودة متوافقة مع ألبوم الصور (MP4)",
        @"DOWNLOAD_AUDIO": @"استخراج الصوت فقط",
        @"DOWNLOAD_PLAYLIST": @"تحميل القائمة كاملة (Playlist)",
        @"CHOOSE_QUALITY": @"اختيار الجودة والصيغة",
        @"PROBING_QUALITIES": @"جاري فحص الجودات المتاحة والروابط المباشرة...",
        @"COPY_DIRECT_LINK": @"نسخ الرابط المباشر",
        @"LINK_COPIED": @"تم نسخ الرابط المباشر إلى الحافظة",
        @"SUBTITLES_INCLUDED": @"مع تضمين الترجمات تلقائياً (SRT/VTT/ASS/TTML)",
        @"QUEUED_SUCCESS": @"تم بدء التحميل في الخلفية بنجاح",
        @"DAEMON_OFF": @"الخدمة الخلفية غير متصلة أو متوقفة من الإعدادات",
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
        @"SAVED_PHOTOS_OK": @"تم إرسال الفيديو للحفظ في ألبوم الصور",
        @"SPEED": @"السرعة",
        @"ETA": @"المتبقي",
        @"STATUS_QUEUED": @"في الانتظار",
        @"STATUS_DOWNLOADING": @"جاري التحميل",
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
        @"NOTIF_DONE_TITLE": @"اكتمل التحميل ✓",
        @"NOTIF_FAIL_TITLE": @"فشل التحميل ✕"
    };

    NSDictionary *en = @{
        @"APP_TITLE": @"MediaPulse Pro",
        @"TAB_DETECTED": @"Detected",
        @"TAB_ACTIVE": @"Live Queue",
        @"TAB_FOLDER": @"Downloads",
        @"DETECTED_MEDIA": @"Detected Media on Page",
        @"DOWNLOAD_ORIGINAL": @"Best Original Quality (Stream Copy)",
        @"DOWNLOAD_PHOTOS": @"Photos-Ready MP4 (H.264/HEVC)",
        @"DOWNLOAD_AUDIO": @"Extract Audio Only",
        @"DOWNLOAD_PLAYLIST": @"Download Full Playlist",
        @"CHOOSE_QUALITY": @"Select Quality & Format",
        @"PROBING_QUALITIES": @"Fetching available qualities & direct links...",
        @"COPY_DIRECT_LINK": @"Copy Direct Link",
        @"LINK_COPIED": @"Direct link copied to clipboard",
        @"SUBTITLES_INCLUDED": @"Subtitles auto-embedded (SRT/VTT/ASS/TTML)",
        @"QUEUED_SUCCESS": @"Added to Live Background Downloader",
        @"DAEMON_OFF": @"Background Daemon is disabled or unreachable",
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
        @"SAVED_PHOTOS_OK": @"Sent video to Photos Library",
        @"SPEED": @"Speed",
        @"ETA": @"ETA",
        @"STATUS_QUEUED": @"Queued",
        @"STATUS_DOWNLOADING": @"Downloading",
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
        @"NOTIF_DONE_TITLE": @"Download Completed ✓",
        @"NOTIF_FAIL_TITLE": @"Download Failed ✕"
    };

    return (isAr ? ar[key] : en[key]) ?: key;
}

+ (NSDictionary *)sendIPC:(NSDictionary *)payload timeoutSeconds:(int)timeoutSec {
    if (!payload) return nil;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;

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

    NSData *reqData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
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
