#import "MPDaemonEngine.h"
#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <sys/wait.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <spawn.h>
#import <notify.h>
#import <Photos/Photos.h>

extern char **environ;

@interface MPDaemonEngine ()
@property (nonatomic, strong) dispatch_queue_t workerQueue;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *tasks;
@property (nonatomic, assign) int serverFD;
@property (nonatomic, assign) BOOL isProcessing;
@end

@implementation MPDaemonEngine

+ (instancetype)sharedEngine {
    static MPDaemonEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _workerQueue = dispatch_queue_create("com.mediapulse.pro.worker", DISPATCH_QUEUE_SERIAL);
        _tasks = [NSMutableArray array];
        _serverFD = -1;
        [self ensureDirectories];
    }
    return self;
}

- (void)ensureDirectories {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:MP_QUEUE_DIR withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:MP_DOWNLOADS_DIR withIntermediateDirectories:YES attributes:nil error:nil];
}

- (NSString *)resolveBinary:(NSString *)name {
    NSArray *candidates = @[
        [NSString stringWithFormat:@"/var/jb/usr/bin/%@", name],
        [NSString stringWithFormat:@"/var/jb/usr/local/bin/%@", name],
        [NSString stringWithFormat:@"/usr/bin/%@", name]
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) {
            return path;
        }
    }
    return nil;
}

- (int)runCommand:(NSString *)binPath args:(NSArray<NSString *> *)args env:(NSDictionary *)extraEnv {
    if (!binPath) return -1;

    NSUInteger argc = args.count + 1;
    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    if (!argv) return -1;

    argv[0] = strdup([binPath UTF8String]);
    for (NSUInteger i = 0; i < args.count; i++) {
        argv[i + 1] = strdup([args[i] UTF8String]);
    }
    argv[argc] = NULL;

    NSMutableDictionary *mergedEnv = [NSMutableDictionary dictionaryWithDictionary:[[NSProcessInfo processInfo] environment]];
    mergedEnv[@"PATH"] = @"/var/jb/usr/bin:/var/jb/usr/local/bin:/var/jb/bin:/usr/bin:/bin";
    if (extraEnv) {
        [mergedEnv addEntriesFromDictionary:extraEnv];
    }

    char **envp = (char **)calloc(mergedEnv.count + 1, sizeof(char *));
    NSUInteger envIdx = 0;
    for (NSString *k in mergedEnv) {
        NSString *pair = [NSString stringWithFormat:@"%@=%@", k, mergedEnv[k]];
        envp[envIdx++] = strdup([pair UTF8String]);
    }
    envp[envIdx] = NULL;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/var/jb/tmp/mediapulse_last.log", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);

    pid_t pid = 0;
    int status = -1;
    int spawnRes = posix_spawn(&pid, [binPath UTF8String], &actions, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&actions);

    if (spawnRes == 0) {
        if (waitpid(pid, &status, 0) < 0) {
            status = -1;
        } else if (WIFEXITED(status)) {
            status = WEXITSTATUS(status);
        } else {
            status = -1;
        }
    }

    for (NSUInteger i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    for (NSUInteger i = 0; i < envIdx; i++) free(envp[i]);
    free(envp);

    return status;
}

- (void)start {
    [self startLocalControlServer];
    [self processNextTaskIfNeeded];
}

- (void)startLocalControlServer {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;

        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = inet_addr("127.0.0.1");
        addr.sin_port = htons(MP_IPC_PORT);

        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
            close(fd);
            return;
        }
        listen(fd, 16);
        self.serverFD = fd;

        while (1) {
            int client = accept(fd, NULL, NULL);
            if (client < 0) continue;
            [self handleClientSocket:client];
        }
    });
}

- (void)handleClientSocket:(int)client {
    NSMutableData *buf = [NSMutableData data];
    char chunk[4096];
    ssize_t n;
    while ((n = read(client, chunk, sizeof(chunk))) > 0) {
        [buf appendBytes:chunk length:n];
        if (memchr(chunk, '\n', n) != NULL) break;
    }

    NSDictionary *req = [NSJSONSerialization JSONObjectWithData:buf options:0 error:nil];
    NSDictionary *resp = @{@"ok": @NO, @"error": @"invalid_json"};

    if ([req isKindOfClass:[NSDictionary class]]) {
        NSString *action = req[@"action"] ?: @"enqueue";
        if ([action isEqualToString:@"ping"]) {
            resp = @{
                @"ok": @YES,
                @"daemon": @"mediapulsed",
                @"enabled": @([MPConfig isBackgroundDaemonEnabled]),
                @"yt_dlp": @([self resolveBinary:@"yt-dlp"] != nil),
                @"ffmpeg": @([self resolveBinary:@"ffmpeg"] != nil),
                @"aria2c": @([self resolveBinary:@"aria2c"] != nil)
            };
        } else if ([action isEqualToString:@"status"]) {
            resp = @{@"ok": @YES, @"tasks": [self currentQueueSnapshot]};
        } else if ([action isEqualToString:@"update_engines"]) {
            dispatch_async(self.workerQueue, ^{
                NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
                if (ytdlp) {
                    [self runCommand:ytdlp args:@[@"-U"] env:nil];
                }
            });
            resp = @{@"ok": @YES, @"message": @"update_started"};
        } else if ([action isEqualToString:@"enqueue"]) {
            if (![MPConfig isBackgroundDaemonEnabled]) {
                resp = @{@"ok": @NO, @"error": @"daemon_disabled"};
            } else {
                [self enqueueTask:req];
                resp = @{@"ok": @YES, @"queued": @YES};
            }
        }
    }

    NSData *outData = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    if (outData) {
        write(client, outData.bytes, outData.length);
        write(client, "\n", 1);
    }
    close(client);
}

- (void)enqueueTask:(NSDictionary *)task {
    NSString *url = task[@"url"];
    if (![url isKindOfClass:[NSString class]] || url.length < 8) return;
    if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) return;

    NSMutableDictionary *entry = [task mutableCopy];
    entry[@"id"] = [[NSUUID UUID] UUIDString];
    entry[@"status"] = @"queued";
    entry[@"createdAt"] = @([[NSDate date] timeIntervalSince1970]);

    @synchronized (self.tasks) {
        [self.tasks addObject:entry];
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
    [self processNextTaskIfNeeded];
}

- (NSArray<NSDictionary *> *)currentQueueSnapshot {
    @synchronized (self.tasks) {
        return [self.tasks copy];
    }
}

- (void)persistQueue {
    NSArray *snap = [self currentQueueSnapshot];
    NSData *data = [NSJSONSerialization dataWithJSONObject:snap options:NSJSONWritingPrettyPrinted error:nil];
    if (data) {
        [data writeToFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"queue.json"] atomically:YES];
    }
}

- (void)processNextTaskIfNeeded {
    dispatch_async(self.workerQueue, ^{
        if (self.isProcessing) return;
        NSMutableDictionary *nextTask = nil;
        @synchronized (self.tasks) {
            for (NSMutableDictionary *t in self.tasks) {
                if ([t[@"status"] isEqualToString:@"queued"]) {
                    nextTask = t;
                    break;
                }
            }
        }
        if (!nextTask) return;

        self.isProcessing = YES;
        nextTask[@"status"] = @"downloading";
        [self persistQueue];
        notify_post(MP_NOTIFY_QUEUE_UPDATED);

        BOOL ok = [self executeDownloadTask:nextTask];
        nextTask[@"status"] = ok ? @"completed" : @"failed";
        nextTask[@"finishedAt"] = @([[NSDate date] timeIntervalSince1970]);
        [self persistQueue];
        notify_post(MP_NOTIFY_QUEUE_UPDATED);

        self.isProcessing = NO;
        [self processNextTaskIfNeeded];
    });
}

- (BOOL)executeDownloadTask:(NSMutableDictionary *)task {
    [self ensureDirectories];
    NSString *url = task[@"url"];
    NSString *referer = task[@"referer"] ?: @"";
    NSString *userAgent = task[@"userAgent"] ?: @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1";
    MPOutputMode mode = task[@"mode"] ? [task[@"mode"] integerValue] : [MPConfig defaultOutputMode];

    NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
    NSString *ffmpeg = [self resolveBinary:@"ffmpeg"];
    NSString *aria2c = [self resolveBinary:@"aria2c"];

    NSMutableDictionary *env = [NSMutableDictionary dictionary];
    if ([MPConfig isSpeedPulseProxyEnabled]) {
        NSString *proxy = [MPConfig proxyAddress];
        env[@"HTTP_PROXY"] = proxy;
        env[@"HTTPS_PROXY"] = proxy;
        env[@"ALL_PROXY"] = proxy;
    }

    NSString *outputTemplate = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:@"%(title).120B [%(id)s].%(ext)s"];

    if (ytdlp) {
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        [args addObjectsFromArray:@[@"--no-mtime", @"--restrict-filenames", @"--user-agent", userAgent]];
        if (referer.length > 0) {
            [args addObjectsFromArray:@[@"--referer", referer]];
        }
        if ([MPConfig isSpeedPulseProxyEnabled]) {
            [args addObjectsFromArray:@[@"--proxy", [MPConfig proxyAddress]]];
        }
        if (ffmpeg) {
            [args addObjectsFromArray:@[@"--ffmpeg-location", ffmpeg]];
        }
        if (aria2c && [MPConfig isMultiThreadEnabled]) {
            NSInteger threads = [MPConfig threadCount];
            NSString *ariaArgs = [NSString stringWithFormat:@"-x %ld -s %ld -k 1M --file-allocation=none", (long)threads, (long)threads];
            [args addObjectsFromArray:@[@"--downloader", aria2c, @"--downloader-args", [NSString stringWithFormat:@"aria2c:%@", ariaArgs]]];
        }

        if (mode == MPOutputModeAudioOnly) {
            NSString *audioFmt = [MPConfig preferredAudioFormat];
            [args addObjectsFromArray:@[@"-f", @"bestaudio/best", @"-x", @"--audio-format", audioFmt, @"--audio-quality", @"0", @"--embed-thumbnail", @"--add-metadata"]];
        } else if (mode == MPOutputModePhotosMP4) {
            [args addObjectsFromArray:@[
                @"-f", @"bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=hev1]+bestaudio[acodec^=mp4a]/best[ext=mp4]/best",
                @"--merge-output-format", @"mp4",
                @"--remux-video", @"mp4",
                @"--embed-metadata"
            ]];
            if ([MPConfig isAutoSubtitleEnabled]) {
                [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", [MPConfig preferredSubtitleLang], @"--sub-format", @"srt/vtt/best", @"--embed-subs"]];
            }
        } else {
            [args addObjectsFromArray:@[@"-f", @"bv*+ba/b", @"--embed-metadata", @"--embed-chapters"]];
            NSString *container = [MPConfig preferredContainer];
            if (![container isEqualToString:@"auto"]) {
                [args addObjectsFromArray:@[@"--merge-output-format", container]];
            }
            if ([MPConfig isAutoSubtitleEnabled]) {
                [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", [MPConfig preferredSubtitleLang], @"--sub-format", @"ass/srt/vtt/best", @"--embed-subs"]];
            }
        }

        [args addObjectsFromArray:@[@"-o", outputTemplate, url]];
        int code = [self runCommand:ytdlp args:args env:env];
        if (code == 0) {
            if (mode == MPOutputModePhotosMP4 && [MPConfig autoSaveToPhotos]) {
                [self saveLatestMP4ToPhotos];
            }
            return YES;
        }
    }

    // Direct Fallback via ffmpeg or aria2c for raw streams
    NSString *stamp = [NSString stringWithFormat:@"MediaPulse_%.0f", [[NSDate date] timeIntervalSince1970]];
    if (ffmpeg && ([url containsString:@".m3u8"] || [url containsString:@".mpd"] || [url containsString:@".ts"])) {
        NSString *ext = (mode == MPOutputModePhotosMP4) ? @"mp4" : @"mkv";
        NSString *outFile = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", stamp, ext]];
        NSMutableArray *ffArgs = [NSMutableArray arrayWithObjects:@"-y", @"-user_agent", userAgent, nil];
        if (referer.length > 0) {
            [ffArgs addObjectsFromArray:@[@"-headers", [NSString stringWithFormat:@"Referer: %@\r\n", referer]]];
        }
        [ffArgs addObjectsFromArray:@[@"-i", url, @"-c", @"copy", outFile]];
        int code = [self runCommand:ffmpeg args:ffArgs env:env];
        if (code == 0) {
            if ([ext isEqualToString:@"mp4"] && [MPConfig autoSaveToPhotos]) {
                [self saveFileToPhotos:outFile];
            }
            return YES;
        }
    }

    if (aria2c) {
        NSString *threads = [NSString stringWithFormat:@"%ld", (long)[MPConfig threadCount]];
        NSMutableArray *aArgs = [NSMutableArray arrayWithObjects:@"-x", threads, @"-s", threads, @"-d", MP_DOWNLOADS_DIR, @"-U", userAgent, nil];
        if (referer.length > 0) {
            [aArgs addObjectsFromArray:@[@"--referer", referer]];
        }
        [aArgs addObject:url];
        return ([self runCommand:aria2c args:aArgs env:env] == 0);
    }

    return NO;
}

- (void)saveLatestMP4ToPhotos {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *items = [fm contentsOfDirectoryAtPath:MP_DOWNLOADS_DIR error:nil];
    NSString *newestPath = nil;
    NSDate *newestDate = [NSDate distantPast];
    for (NSString *fn in items) {
        if (![[fn.pathExtension lowercaseString] isEqualToString:@"mp4"]) continue;
        NSString *full = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:fn];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        NSDate *mod = attrs[NSFileModificationDate];
        if (mod && [mod compare:newestDate] == NSOrderedDescending) {
            newestDate = mod;
            newestPath = full;
        }
    }
    if (newestPath) {
        [self saveFileToPhotos:newestPath];
    }
}

- (void)saveFileToPhotos:(NSString *)filePath {
    NSURL *fileURL = [NSURL fileURLWithPath:filePath];
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
    } completionHandler:^(BOOL success, NSError *error) {
        // Saved to Photos library if authorized
    }];
}

@end
