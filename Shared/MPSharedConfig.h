#import <Foundation/Foundation.h>

#define MP_BUNDLE_ID            @"com.mediapulse.pro"
#define MP_PREFS_DOMAIN         @"com.mediapulse.pro"
#define MP_PREFS_PLIST          @"/var/jb/var/mobile/Library/Preferences/com.mediapulse.pro.plist"
#define MP_IPC_PORT             18899
#define MP_BASE_DIR             @"/var/jb/var/mobile/Media/MediaPulse"
#define MP_QUEUE_DIR            @"/var/jb/var/mobile/Media/MediaPulse/Queue"
#define MP_LOGS_DIR             @"/var/jb/var/mobile/Media/MediaPulse/Logs"
#define MP_BIN_DIR              @"/var/jb/var/mobile/Media/MediaPulse/bin"
#define MP_TOKEN_FILE           @"/var/jb/var/mobile/Media/MediaPulse/Queue/.ipc_token"
#define MP_DEFAULT_DL_DIR       @"/var/jb/var/mobile/Media/Downloads/MediaPulse"
#define MP_MOBILE_DL_DIR        @"/var/mobile/Media/Downloads/MediaPulse"
#define MP_NOTIFY_RELOAD        "com.mediapulse.pro/reloadPrefs"
#define MP_NOTIFY_DETECTED      "com.mediapulse.pro/mediaDetected"
#define MP_NOTIFY_QUEUE_UPDATED "com.mediapulse.pro/queueUpdated"
#define MP_NOTIFY_TASK_DONE     "com.mediapulse.pro/taskCompleted"

typedef NS_ENUM(NSInteger, MPOutputMode) {
    MPOutputModeOriginalCopy = 0, // Best original quality (4K/8K/60fps/HDR stream copy)
    MPOutputModePhotosMP4    = 1, // Photos App compatible MP4 (H.264/HEVC + AAC, auto HW transcode)
    MPOutputModeAudioOnly    = 2  // Extract audio (M4A / MP3 / FLAC / Opus / WAV / ALAC / AIFF)
};

@interface MPConfig : NSObject
+ (NSDictionary *)loadSettings;
+ (BOOL)isMasterEnabled;
+ (BOOL)isSafariOverlayEnabled;
+ (BOOL)isLiveHudEnabled;
+ (BOOL)isDeepSnifferEnabled;
+ (BOOL)isBackgroundDaemonEnabled;
+ (BOOL)isCookiesSyncEnabled;
+ (BOOL)isNotificationsEnabled;
+ (BOOL)isClipboardAutoDetectEnabled;
+ (BOOL)isCompatRetryEnabled;
+ (BOOL)isPlaylistModeEnabled;
+ (BOOL)isTurboMaxSpeedEnabled;
+ (NSInteger)maxConcurrentDownloads;
+ (BOOL)isMultiThreadEnabled;
+ (NSInteger)threadCount;
+ (NSInteger)concurrentFragments;
+ (BOOL)isAutoSubtitleEnabled;
+ (NSString *)preferredSubtitleLang;
+ (BOOL)isSpeedPulseProxyEnabled;
+ (NSString *)proxyAddress;
+ (MPOutputMode)defaultOutputMode;
+ (NSString *)preferredContainer;
+ (NSString *)preferredAudioFormat;
+ (BOOL)autoSaveToPhotos;
+ (NSString *)downloadsDirectory;
+ (NSString *)filenameTemplate;
+ (NSString *)uiLanguage;
+ (BOOL)isArabicUI;
+ (NSString *)localized:(NSString *)key;
+ (NSString *)formatElapsedSeconds:(NSTimeInterval)seconds;
+ (NSString *)readIPCToken;
+ (NSDictionary *)sendIPC:(NSDictionary *)payload timeoutSeconds:(int)timeoutSec;
@end

static inline NSDictionary *MPLoadSettingsDict(void) {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:MP_PREFS_PLIST];
    return dict ?: @{};
}

static inline BOOL MPGetBoolSetting(NSString *key, BOOL fallback) {
    NSDictionary *dict = MPLoadSettingsDict();
    id val = dict[key];
    return val ? [val boolValue] : fallback;
}

static inline NSInteger MPGetIntSetting(NSString *key, NSInteger fallback) {
    NSDictionary *dict = MPLoadSettingsDict();
    id val = dict[key];
    return val ? [val integerValue] : fallback;
}

static inline NSString *MPGetStringSetting(NSString *key, NSString *fallback) {
    NSDictionary *dict = MPLoadSettingsDict();
    id val = dict[key];
    return ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0) ? val : fallback;
}
