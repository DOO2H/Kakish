#import <Foundation/Foundation.h>

#define MP_BUNDLE_ID            @"com.mediapulse.pro"
#define MP_PREFS_DOMAIN         @"com.mediapulse.pro"
#define MP_PREFS_PLIST          @"/var/jb/var/mobile/Library/Preferences/com.mediapulse.pro.plist"
#define MP_PREFS_PLIST_FALLBACK @"/var/mobile/Library/Preferences/com.mediapulse.pro.plist"
#define MP_IPC_PORT             18899
#define MP_QUEUE_DIR            @"/var/jb/var/mobile/Media/MediaPulse/Queue"
#define MP_DOWNLOADS_DIR        @"/var/mobile/Media/Downloads/MediaPulse"
#define MP_TMP_DIR              @"/var/jb/tmp"
#define MP_NOTIFY_RELOAD        "com.mediapulse.pro/reloadPrefs"
#define MP_NOTIFY_DETECTED      "com.mediapulse.pro/mediaDetected"
#define MP_NOTIFY_QUEUE_UPDATED "com.mediapulse.pro/queueUpdated"

typedef NS_ENUM(NSInteger, MPOutputMode) {
    MPOutputModeOriginalCopy = 0, // Best original quality + all audio & subtitles
    MPOutputModePhotosMP4    = 1, // Photos App compatible MP4 (H.264/HEVC + AAC)
    MPOutputModeAudioOnly    = 2  // Extract audio (M4A / MP3 / FLAC / Opus / WAV)
};

@interface MPConfig : NSObject
+ (NSDictionary *)loadSettings;
+ (void)saveSettingValue:(id)value forKey:(NSString *)key;
+ (void)resetSettings;

+ (BOOL)isMasterEnabled;
+ (BOOL)isSafariOverlayEnabled;
+ (BOOL)isDeepSnifferEnabled;
+ (BOOL)isBackgroundDaemonEnabled;
+ (BOOL)isLiveHudEnabled;
+ (BOOL)isMultiThreadEnabled;
+ (NSInteger)threadCount;
+ (NSInteger)maxConcurrentDownloads;
+ (BOOL)isAutoSubtitleEnabled;
+ (NSString *)preferredSubtitleLang;
+ (BOOL)isSpeedPulseProxyEnabled;
+ (NSString *)proxyAddress;
+ (MPOutputMode)defaultOutputMode;
+ (NSString *)preferredContainer;
+ (NSString *)preferredAudioFormat;
+ (BOOL)autoSaveToPhotos;
+ (NSString *)uiLanguage;
+ (BOOL)isArabicUI;
+ (NSString *)localized:(NSString *)key;

// Timeout-protected, full-framing IPC helpers (never block main thread if async)
+ (NSDictionary *)sendDaemonRequestSync:(NSDictionary *)payload timeoutSeconds:(double)timeoutSec;
+ (void)sendDaemonRequestAsync:(NSDictionary *)payload
                timeoutSeconds:(double)timeoutSec
                    completion:(void (^)(NSDictionary * _Nullable response))completion;
@end

static inline NSDictionary *MPLoadSettingsDict(void) {
    return [MPConfig loadSettings];
}

static inline BOOL MPGetBoolSetting(NSString *key, BOOL fallback) {
    NSDictionary *dict = [MPConfig loadSettings];
    id val = dict[key];
    return val ? [val boolValue] : fallback;
}

static inline NSInteger MPGetIntSetting(NSString *key, NSInteger fallback) {
    NSDictionary *dict = [MPConfig loadSettings];
    id val = dict[key];
    return val ? [val integerValue] : fallback;
}

static inline NSString *MPGetStringSetting(NSString *key, NSString *fallback) {
    NSDictionary *dict = [MPConfig loadSettings];
    id val = dict[key];
    return ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0) ? val : fallback;
}
