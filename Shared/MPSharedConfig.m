#import "MPSharedConfig.h"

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

+ (NSString *)uiLanguage {
    return MPGetStringSetting(@"uiLanguage", @"auto");
}

+ (NSString *)localized:(NSString *)key {
    NSString *lang = [self uiLanguage];
    BOOL isAr = NO;
    if ([lang isEqualToString:@"ar"]) {
        isAr = YES;
    } else if ([lang isEqualToString:@"en"]) {
        isAr = NO;
    } else {
        NSString *sys = [[NSLocale preferredLanguages] firstObject] ?: @"en";
        isAr = [sys hasPrefix:@"ar"];
    }

    NSDictionary *ar = @{
        @"APP_TITLE": @"MediaPulse Pro",
        @"DETECTED_MEDIA": @"الوسائط المكتشفة",
        @"DOWNLOAD_ORIGINAL": @"تحميل الجودة الأصلية (بدون فقدان)",
        @"DOWNLOAD_PHOTOS": @"تحميل متوافق مع ألبوم الصور (MP4)",
        @"DOWNLOAD_AUDIO": @"استخراج الصوت فقط",
        @"SUBTITLES_INCLUDED": @"مع الترجمات المتاحة (SRT/VTT/ASS)",
        @"QUEUED_SUCCESS": @"تمت الإضافة إلى قائمة التحميل في الخلفية",
        @"DAEMON_OFF": @"الخدمة الخلفية متوقفة من الإعدادات",
        @"NO_MEDIA": @"لم يتم رصد روابط فيديو أو صوت في هذه الصفحة بعد",
        @"CANCEL": @"إغلاق",
        @"OPEN_DOWNLOADS": @"فتح مجلد التحميلات",
        @"UPDATE_ENGINES": @"تحديث محركات الاستخراج"
    };

    NSDictionary *en = @{
        @"APP_TITLE": @"MediaPulse Pro",
        @"DETECTED_MEDIA": @"Detected Media Streams",
        @"DOWNLOAD_ORIGINAL": @"Download Original Quality (Stream Copy)",
        @"DOWNLOAD_PHOTOS": @"Download Photos-Ready MP4",
        @"DOWNLOAD_AUDIO": @"Extract Audio Only",
        @"SUBTITLES_INCLUDED": @"Include Subtitles (SRT/VTT/ASS)",
        @"QUEUED_SUCCESS": @"Queued in Background Download Engine",
        @"DAEMON_OFF": @"Background Engine is disabled in Settings",
        @"NO_MEDIA": @"No video or audio streams detected on this page yet",
        @"CANCEL": @"Close",
        @"OPEN_DOWNLOADS": @"Open Downloads Folder",
        @"UPDATE_ENGINES": @"Update Extractor Engines"
    };

    return (isAr ? ar[key] : en[key]) ?: key;
}

@end
