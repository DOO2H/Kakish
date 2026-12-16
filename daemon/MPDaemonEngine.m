#import "MPDaemonEngine.h"
#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <notify.h>
#import <Photos/Photos.h>

static NSString *MPStr(id val, NSString *fallback) {
    return ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0) ? (NSString *)val : fallback;
}

static NSInteger MPInt(id val) {
    return [val respondsToSelector:@selector(integerValue)] ? [val integerValue] : 0;
}

static unsigned long long MPULL(id val) {
    return [val respondsToSelector:@selector(unsignedLongLongValue)] ? [val unsignedLongLongValue] : 0ULL;
}

static double MPDouble(id val) {
    return [val respondsToSelector:@selector(doubleValue)] ? [val doubleValue] : 0.0;
}

static NSString *MPFormatBytes(unsigned long long bytes) {
    if (bytes >= 1073741824ULL) {
        return [NSString stringWithFormat:@"%.2f GB", (double)bytes / 1073741824.0];
    } else if (bytes >= 1048576ULL) {
        return [NSString stringWithFormat:@"%.1f MB", (double)bytes / 1048576.0];
    } else if (bytes >= 1024ULL) {
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    }
    return [NSString stringWithFormat:@"%llu B", bytes];
}

static void MPWriteAllFD(int fd, NSData *data) {
    if (!data || data.length == 0) return;
    const uint8_t *ptr = (const uint8_t *)data.bytes;
    size_t rem = data.length;
    while (rem > 0) {
        ssize_t w = write(fd, ptr, rem);
        if (w <= 0) break;
        ptr += w;
        rem -= (size_t)w;
    }
}

static NSString *MPOriginFromURL(NSString *urlStr) {
    NSURL *u = [NSURL URLWithString:urlStr ?: @""];
    if (!u || !u.scheme || !u.host) return @"";
    if (u.port) {
        return [NSString stringWithFormat:@"%@://%@:%@", u.scheme, u.host, u.port];
    }
    return [NSString stringWithFormat:@"%@://%@", u.scheme, u.host];
}

@interface MPDaemonEngine ()
@property (nonatomic, strong) dispatch_queue_t workerPool;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *tasks;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *completionEvents;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *activePIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *cancelledIDs;
@property (nonatomic, assign) NSInteger runningCount;
@property (nonatomic, assign) int serverFD;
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
        _workerPool = dispatch_queue_create("com.mediapulse.pro.workers", DISPATCH_QUEUE_CONCURRENT);
        _tasks = [NSMutableArray array];
        _completionEvents = [NSMutableArray array];
        _activePIDs = [NSMutableDictionary dictionary];
        _cancelledIDs = [NSMutableSet set];
        _runningCount = 0;
        _serverFD = -1;
        [self ensureDirectories];
        [self restoreQueueFromDisk];
        [self restoreCompletionEventsFromDisk];
    }
    return self;
}

- (void)ensureDirectories {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:MP_QUEUE_DIR withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:[MPConfig downloadsDirectory] withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)restoreQueueFromDisk {
    NSString *qPath = [MP_QUEUE_DIR stringByAppendingPathComponent:@"queue.json"];
    NSData *data = [NSData dataWithContentsOfFile:qPath];
    if (!data) return;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    if ([parsed isKindOfClass:[NSArray class]]) {
        @synchronized (self.tasks) {
            for (id item in (NSArray *)parsed) {
                if ([item isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *m = [item mutableCopy];
                    if ([m[@"status"] isEqualToString:@"downloading"]) {
                        m[@"status"] = @"paused";
                    }
                    [self.tasks addObject:m];
                }
            }
        }
    }
}

- (void)restoreCompletionEventsFromDisk {
    NSString *eventsPath = [MP_QUEUE_DIR stringByAppendingPathComponent:@"completion_events.plist"];
    NSArray *events = [NSArray arrayWithContentsOfFile:eventsPath];
    if (![events isKindOfClass:[NSArray class]]) return;
    @synchronized (self.completionEvents) {
        for (id event in events) {
            if ([event isKindOfClass:[NSDictionary class]]) {
                [self.completionEvents addObject:event];
            }
        }
    }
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

- (NSString *)writeTempCookiesFile:(NSString *)netscapeCookies taskID:(NSString *)taskID {
    if (![MPConfig isCookiesSyncEnabled]) return nil;
    if (![netscapeCookies isKindOfClass:[NSString class]] || netscapeCookies.length < 10) return nil;
    NSString *cPath = [MP_QUEUE_DIR stringByAppendingPathComponent:[NSString stringWithFormat:@"cookies_%@.txt", taskID ?: @"probe"]];
    NSData *d = [netscapeCookies dataUsingEncoding:NSUTF8StringEncoding];
    if ([d writeToFile:cPath atomically:YES]) {
        chmod([cPath UTF8String], 0600);
        return cPath;
    }
    return nil;
}

- (int)runCommandStreaming:(NSString *)binPath
                      args:(NSArray<NSString *> *)args
                       env:(NSDictionary *)extraEnv
                    taskID:(NSString *)taskID
                 lineBlock:(void (^)(NSString *line))lineBlock {
    if (!binPath) return -1;

    int pipeFDs[2];
    if (pipe(pipeFDs) != 0) return -1;

    NSUInteger argc = args.count + 1;
    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    if (!argv) {
        close(pipeFDs[0]);
        close(pipeFDs[1]);
        return -1;
    }

    argv[0] = strdup([binPath UTF8String]);
    for (NSUInteger i = 0; i < args.count; i++) {
        argv[i + 1] = strdup([args[i] UTF8String]);
    }
    argv[argc] = NULL;

    NSMutableDictionary *mergedEnv = [NSMutableDictionary dictionaryWithDictionary:[[NSProcessInfo processInfo] environment]];
    mergedEnv[@"PATH"] = @"/var/jb/usr/bin:/var/jb/usr/local/bin:/var/jb/bin:/usr/bin:/bin";
    mergedEnv[@"PYTHONUNBUFFERED"] = @"1";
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
    posix_spawn_file_actions_addclose(&actions, pipeFDs[0]);
    posix_spawn_file_actions_adddup2(&actions, pipeFDs[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, pipeFDs[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipeFDs[1]);

    pid_t pid = 0;
    int spawnRes = posix_spawn(&pid, [binPath UTF8String], &actions, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    close(pipeFDs[1]);

    if (spawnRes == 0 && taskID) {
        @synchronized (self.activePIDs) {
            self.activePIDs[taskID] = @(pid);
        }
    }

    if (spawnRes == 0) {
        NSMutableData *pending = [NSMutableData data];
        char buf[4096];
        ssize_t n;
        while ((n = read(pipeFDs[0], buf, sizeof(buf))) > 0) {
            [pending appendBytes:buf length:(NSUInteger)n];
            while (pending.length > 0) {
                const char *bytes = (const char *)pending.bytes;
                const char *nl = memchr(bytes, '\n', pending.length);
                const char *cr = memchr(bytes, '\r', pending.length);
                const char *sep = NULL;
                if (nl && cr) sep = (nl < cr) ? nl : cr;
                else sep = nl ?: cr;
                if (!sep) break;

                NSUInteger len = (NSUInteger)(sep - bytes);
                if (len > 0 && lineBlock) {
                    NSString *line = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
                    if (line) lineBlock(line);
                }
                [pending replaceBytesInRange:NSMakeRange(0, len + 1) withBytes:NULL length:0];
            }
        }
        if (pending.length > 0 && lineBlock) {
            NSString *tail = [[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding];
            if (tail) lineBlock(tail);
        }
    }

    close(pipeFDs[0]);

    int status = -1;
    if (spawnRes == 0) {
        if (waitpid(pid, &status, 0) < 0) {
            status = -1;
        } else if (WIFEXITED(status)) {
            status = WEXITSTATUS(status);
        } else {
            status = -1;
        }
        if (taskID) {
            @synchronized (self.activePIDs) {
                [self.activePIDs removeObjectForKey:taskID];
            }
        }
    }

    for (NSUInteger i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    for (NSUInteger i = 0; i < envIdx; i++) free(envp[i]);
    free(envp);

    return status;
}

- (NSString *)captureCommandOutput:(NSString *)binPath args:(NSArray<NSString *> *)args env:(NSDictionary *)extraEnv {
    NSMutableString *out = [NSMutableString string];
    [self runCommandStreaming:binPath args:args env:extraEnv taskID:nil lineBlock:^(NSString *line) {
        [out appendString:line];
        [out appendString:@"\n"];
    }];
    return out;
}

- (void)start {
    [self startLocalControlServer];
    [self scheduleNextWorkers];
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
        listen(fd, 32);
        self.serverFD = fd;

        while (1) {
            int client = accept(fd, NULL, NULL);
            if (client < 0) continue;
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [self handleClientSocket:client];
            });
        }
    });
}

- (NSDictionary *)probeQualitiesForURL:(NSString *)url referer:(NSString *)referer cookies:(NSString *)cookies {
    NSMutableArray *qualities = [NSMutableArray array];
    NSString *resolvedTitle = nil;
    NSString *directFallbackURL = url;
    BOOL isPlaylist = NO;

    // 1. Parse HLS master playlist directly if URL is .m3u8
    if ([[url lowercaseString] containsString:@".m3u8"]) {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:8.0];
        if (referer.length > 0) {
            [req setValue:referer forHTTPHeaderField:@"Referer"];
            NSString *orig = MPOriginFromURL(referer);
            if (orig.length > 0) [req setValue:orig forHTTPHeaderField:@"Origin"];
        }
        [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSString *playlist = nil;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (data) playlist = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)));

        if (playlist && [playlist containsString:@"#EXT-X-STREAM-INF"]) {
            NSArray *lines = [playlist componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            NSURL *baseURL = [NSURL URLWithString:url];
            for (NSUInteger i = 0; i + 1 < lines.count; i++) {
                NSString *line = lines[i];
                if (![line hasPrefix:@"#EXT-X-STREAM-INF:"]) continue;
                NSString *nextLine = [lines[i + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (nextLine.length == 0 || [nextLine hasPrefix:@"#"]) continue;

                NSURL *variantURL = [NSURL URLWithString:nextLine relativeToURL:baseURL];
                NSString *absVariant = variantURL.absoluteString ?: nextLine;
                NSString *resStr = @"Stream";
                NSInteger height = 0;
                NSRange rRange = [line rangeOfString:@"RESOLUTION="];
                if (rRange.location != NSNotFound) {
                    NSString *sub = [line substringFromIndex:NSMaxRange(rRange)];
                    NSString *tok = [[sub componentsSeparatedByString:@","] firstObject];
                    NSArray *dims = [tok componentsSeparatedByString:@"x"];
                    if (dims.count == 2) {
                        height = [dims[1] integerValue];
                        resStr = [NSString stringWithFormat:@"%ldp (%@)", (long)height, tok];
                    }
                }
                [qualities addObject:@{
                    @"label": [NSString stringWithFormat:@"%@ [HLS]", resStr],
                    @"formatId": @"",
                    @"directUrl": absVariant,
                    @"height": @(height),
                    @"mode": @(MPOutputModeOriginalCopy)
                }];
            }
            [qualities sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"height"] compare:a[@"height"]];
            }];
        }
    }

    // 2. Use yt-dlp --dump-single-json (with session cookies & Referer/Origin if provided)
    NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
    NSString *tempCookiePath = nil;
    if (ytdlp && qualities.count == 0) {
        tempCookiePath = [self writeTempCookiesFile:cookies taskID:[[NSUUID UUID] UUIDString]];
        NSMutableArray *args = [NSMutableArray arrayWithObjects:
            @"--no-playlist", @"--no-warnings", @"--skip-download", @"-J", nil];
        if (referer.length > 0) {
            [args addObjectsFromArray:@[@"--referer", referer]];
            NSString *orig = MPOriginFromURL(referer);
            if (orig.length > 0) {
                [args addObjectsFromArray:@[@"--add-header", [NSString stringWithFormat:@"Origin:%@", orig]]];
            }
        }
        if (tempCookiePath) {
            [args addObjectsFromArray:@[@"--cookies", tempCookiePath]];
        }
        if ([MPConfig isSpeedPulseProxyEnabled]) {
            [args addObjectsFromArray:@[@"--proxy", [MPConfig proxyAddress]]];
        }
        [args addObject:url];

        NSString *rawOut = [self captureCommandOutput:ytdlp args:args env:nil];
        if (tempCookiePath) {
            [[NSFileManager defaultManager] removeItemAtPath:tempCookiePath error:nil];
        }

        NSRange brace = [rawOut rangeOfString:@"{"];
        if (brace.location != NSNotFound) {
            NSData *jsonData = [[rawOut substringFromIndex:brace.location] dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *meta = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
            if ([meta isKindOfClass:[NSDictionary class]]) {
                resolvedTitle = MPStr(meta[@"title"], nil);
                if ([meta[@"_type"] isEqualToString:@"playlist"] || [url containsString:@"list="]) {
                    isPlaylist = YES;
                }
                if ([meta[@"url"] isKindOfClass:[NSString class]]) {
                    directFallbackURL = meta[@"url"];
                }
                NSArray *formats = meta[@"formats"];
                if ([formats isKindOfClass:[NSArray class]]) {
                    NSMutableDictionary<NSNumber *, NSDictionary *> *bestByHeight = [NSMutableDictionary dictionary];
                    for (NSDictionary *f in formats) {
                        if (![f isKindOfClass:[NSDictionary class]]) continue;
                        NSString *vcodec = MPStr(f[@"vcodec"], @"none");
                        if ([vcodec isEqualToString:@"none"]) continue;
                        NSInteger h = MPInt(f[@"height"]);
                        if (h <= 0) continue;

                        NSNumber *key = @(h);
                        NSDictionary *prev = bestByHeight[key];
                        double tbr = MPDouble(f[@"tbr"]);
                        double prevTbr = prev ? MPDouble(prev[@"tbr"]) : -1.0;
                        if (!prev || tbr > prevTbr) {
                            bestByHeight[key] = f;
                        }
                    }

                    NSArray *sortedHeights = [[bestByHeight allKeys] sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                        return [b compare:a];
                    }];

                    for (NSNumber *hNum in sortedHeights) {
                        NSDictionary *f = bestByHeight[hNum];
                        NSString *fid = MPStr(f[@"format_id"], @"");
                        NSString *ext = [MPStr(f[@"ext"], @"mp4") uppercaseString];
                        NSString *vcodec = MPStr(f[@"vcodec"], @"");
                        NSString *shortCodec = @"";
                        if ([vcodec hasPrefix:@"av01"]) shortCodec = @"AV1";
                        else if ([vcodec hasPrefix:@"vp9"] || [vcodec hasPrefix:@"vp09"]) shortCodec = @"VP9";
                        else if ([vcodec hasPrefix:@"hev"] || [vcodec hasPrefix:@"hvc"]) shortCodec = @"HEVC";
                        else if ([vcodec hasPrefix:@"avc"]) shortCodec = @"H.264";

                        unsigned long long fsize = MPULL(f[@"filesize"]) ?: MPULL(f[@"filesize_approx"]);
                        NSString *sizeTag = fsize > 0 ? [NSString stringWithFormat:@" • %@", MPFormatBytes(fsize)] : @"";
                        NSString *tag4k = ([hNum integerValue] >= 2160) ? @" 4K" : (([hNum integerValue] >= 1440) ? @" 2K" : @"");
                        NSString *codecPart = shortCodec.length > 0 ? [NSString stringWithFormat:@" %@", shortCodec] : @"";

                        NSString *label = [NSString stringWithFormat:@"%@p%@ (%@%@)%@", hNum, tag4k, ext, codecPart, sizeTag];
                        NSString *fDirect = MPStr(f[@"url"], directFallbackURL);
                        NSString *acodec = MPStr(f[@"acodec"], @"none");
                        NSString *selector = [acodec isEqualToString:@"none"] ? [NSString stringWithFormat:@"%@+bestaudio/best", fid] : fid;

                        [qualities addObject:@{
                            @"label": label,
                            @"formatId": selector,
                            @"directUrl": fDirect ?: url,
                            @"height": hNum,
                            @"mode": @(MPOutputModeOriginalCopy)
                        }];
                    }
                }
            }
        }
    }

    if (isPlaylist || [url containsString:@"list="] || [url containsString:@"/playlist"]) {
        [qualities addObject:@{
            @"label": [MPConfig localized:@"DOWNLOAD_PLAYLIST"],
            @"formatId": @"bv*+ba/b",
            @"directUrl": directFallbackURL ?: url,
            @"height": @(9999),
            @"playlist": @YES,
            @"mode": @(MPOutputModeOriginalCopy)
        }];
    }

    [qualities addObject:@{
        @"label": [MPConfig localized:@"DOWNLOAD_ORIGINAL"],
        @"formatId": @"bv*+ba/b",
        @"directUrl": directFallbackURL ?: url,
        @"height": @(9999),
        @"mode": @(MPOutputModeOriginalCopy)
    }];
    [qualities addObject:@{
        @"label": [MPConfig localized:@"DOWNLOAD_PHOTOS"],
        @"formatId": @"",
        @"directUrl": directFallbackURL ?: url,
        @"height": @(1080),
        @"mode": @(MPOutputModePhotosMP4)
    }];
    [qualities addObject:@{
        @"label": [MPConfig localized:@"DOWNLOAD_AUDIO"],
        @"formatId": @"bestaudio/best",
        @"directUrl": directFallbackURL ?: url,
        @"height": @(0),
        @"mode": @(MPOutputModeAudioOnly)
    }];

    return @{
        @"ok": @YES,
        @"title": resolvedTitle ?: @"",
        @"directUrl": directFallbackURL ?: url,
        @"qualities": qualities
    };
}

- (NSArray<NSDictionary *> *)listDownloadedFiles {
    [self ensureDirectories];
    NSString *dlDir = [MPConfig downloadsDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:dlDir error:nil] ?: @[];
    NSMutableArray *list = [NSMutableArray array];
    for (NSString *fn in names) {
        if ([fn hasPrefix:@"."]) continue;
        NSString *full = [dlDir stringByAppendingPathComponent:fn];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
        NSDate *mod = attrs[NSFileModificationDate] ?: [NSDate distantPast];
        [list addObject:@{
            @"name": fn,
            @"path": full,
            @"ext": [[fn pathExtension] uppercaseString] ?: @"FILE",
            @"size": @(sz),
            @"sizeFormatted": MPFormatBytes(sz),
            @"modified": @([mod timeIntervalSince1970])
        }];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"modified"] compare:a[@"modified"]];
    }];
    return list;
}

- (void)handleClientSocket:(int)client {
    NSMutableData *buf = [NSMutableData data];
    char chunk[8192];
    ssize_t n;
    while ((n = read(client, chunk, sizeof(chunk))) > 0) {
        [buf appendBytes:chunk length:(NSUInteger)n];
        if (memchr(chunk, '\n', (size_t)n) != NULL) break;
    }

    NSDictionary *req = [NSJSONSerialization JSONObjectWithData:buf options:0 error:nil];
    NSDictionary *resp = @{@"ok": @NO, @"error": @"invalid_json"};

    if ([req isKindOfClass:[NSDictionary class]]) {
        NSString *action = req[@"action"] ?: @"enqueue";

        if ([action isEqualToString:@"ping"]) {
            resp = @{
                @"ok": @YES,
                @"daemon": @"mediapulsed",
                @"version": @"1.2.0",
                @"saveDir": [MPConfig downloadsDirectory],
                @"concurrentLimit": @([MPConfig maxConcurrentDownloads]),
                @"enabled": @([MPConfig isBackgroundDaemonEnabled]),
                @"yt_dlp": @([self resolveBinary:@"yt-dlp"] != nil),
                @"ffmpeg": @([self resolveBinary:@"ffmpeg"] != nil),
                @"aria2c": @([self resolveBinary:@"aria2c"] != nil)
            };
        } else if ([action isEqualToString:@"status"]) {
            resp = @{@"ok": @YES, @"tasks": [self currentQueueSnapshot]};
        } else if ([action isEqualToString:@"last_event"]) {
            NSDictionary *ev = [NSDictionary dictionaryWithContentsOfFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"last_event.plist"]];
            resp = @{@"ok": @YES, @"event": ev ?: @{}};
        } else if ([action isEqualToString:@"take_events"]) {
            @synchronized (self.completionEvents) {
                NSArray *events = [self.completionEvents copy];
                NSString *eventsPath = [MP_QUEUE_DIR stringByAppendingPathComponent:@"completion_events.plist"];
                if (![[NSArray array] writeToFile:eventsPath atomically:YES]) {
                    NSLog(@"[MediaPulse] Failed to persist completion event queue before delivery");
                    resp = @{@"ok": @NO, @"error": @"Could not update completion event queue"};
                } else {
                    [self.completionEvents removeAllObjects];
                    resp = @{@"ok": @YES, @"events": events};
                }
            }
        } else if ([action isEqualToString:@"probe"]) {
            NSString *url = req[@"url"] ?: @"";
            NSString *ref = req[@"referer"] ?: @"";
            NSString *ck = req[@"cookies"] ?: @"";
            resp = [self probeQualitiesForURL:url referer:ref cookies:ck];
        } else if ([action isEqualToString:@"list_files"]) {
            resp = @{@"ok": @YES, @"dir": [MPConfig downloadsDirectory], @"files": [self listDownloadedFiles]};
        } else if ([action isEqualToString:@"delete_file"]) {
            NSString *path = req[@"path"];
            NSString *dlDir = [MPConfig downloadsDirectory];
            if ([path isKindOfClass:[NSString class]] && ([path hasPrefix:dlDir] || [path hasPrefix:MP_DEFAULT_DL_DIR] || [path hasPrefix:MP_MOBILE_DL_DIR])) {
                BOOL removed = [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
                resp = @{@"ok": @(removed)};
            } else {
                resp = @{@"ok": @NO, @"error": @"invalid_path"};
            }
        } else if ([action isEqualToString:@"save_photos"]) {
            NSString *path = req[@"path"];
            if ([path isKindOfClass:[NSString class]] && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
                [self saveFileToPhotos:path];
                resp = @{@"ok": @YES};
            } else {
                resp = @{@"ok": @NO, @"error": @"file_missing"};
            }
        } else if ([action isEqualToString:@"pause"]) {
            resp = [self pauseTaskWithID:req[@"id"]];
        } else if ([action isEqualToString:@"resume"]) {
            resp = [self resumeTaskWithID:req[@"id"]];
        } else if ([action isEqualToString:@"cancel"]) {
            resp = [self cancelTaskWithID:req[@"id"]];
        } else if ([action isEqualToString:@"delete_task"]) {
            resp = [self deleteTaskWithID:req[@"id"]];
        } else if ([action isEqualToString:@"clear_done"]) {
            @synchronized (self.tasks) {
                NSPredicate *keep = [NSPredicate predicateWithBlock:^BOOL(NSDictionary *t, NSDictionary *b) {
                    NSString *st = t[@"status"];
                    return [st isEqualToString:@"downloading"] || [st isEqualToString:@"queued"] || [st isEqualToString:@"paused"];
                }];
                [self.tasks filterUsingPredicate:keep];
            }
            [self persistQueue];
            notify_post(MP_NOTIFY_QUEUE_UPDATED);
            resp = @{@"ok": @YES};
        } else if ([action isEqualToString:@"update_engines"]) {
            dispatch_async(self.workerPool, ^{
                NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
                if (ytdlp) {
                    [self captureCommandOutput:ytdlp args:@[@"-U"] env:nil];
                }
            });
            resp = @{@"ok": @YES, @"message": @"update_started"};
        } else if ([action isEqualToString:@"enqueue_batch"]) {
            if (![MPConfig isBackgroundDaemonEnabled]) {
                resp = @{@"ok": @NO, @"error": @"daemon_disabled"};
            } else {
                NSArray *urls = req[@"urls"];
                BOOL asPlaylist = [req[@"playlist"] boolValue];
                NSInteger count = 0;
                if ([urls isKindOfClass:[NSArray class]]) {
                    for (id u in urls) {
                        if ([u isKindOfClass:[NSString class]] && [(NSString *)u length] >= 8) {
                            [self enqueueTask:@{
                                @"url": u,
                                @"referer": req[@"referer"] ?: @"",
                                @"cookies": req[@"cookies"] ?: @"",
                                @"playlist": @(asPlaylist),
                                @"mode": req[@"mode"] ?: @([MPConfig defaultOutputMode])
                            }];
                            count++;
                        }
                    }
                }
                resp = @{@"ok": @(count > 0), @"queuedCount": @(count)};
            }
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
        NSMutableData *wire = [outData mutableCopy];
        [wire appendBytes:"\n" length:1];
        MPWriteAllFD(client, wire);
    }
    close(client);
}

- (NSDictionary *)pauseTaskWithID:(NSString *)taskID {
    if (!taskID) return @{@"ok": @NO};
    @synchronized (self.tasks) {
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskID]) {
                NSNumber *pidNum = nil;
                @synchronized (self.activePIDs) { pidNum = self.activePIDs[taskID]; }
                if ([t[@"status"] isEqualToString:@"downloading"] && pidNum && [pidNum intValue] > 0) {
                    kill([pidNum intValue], SIGSTOP);
                    t[@"status"] = @"paused";
                    t[@"speed"] = @"0 B/s";
                    [self persistQueue];
                    notify_post(MP_NOTIFY_QUEUE_UPDATED);
                    return @{@"ok": @YES};
                } else if ([t[@"status"] isEqualToString:@"queued"]) {
                    t[@"status"] = @"paused";
                    [self persistQueue];
                    notify_post(MP_NOTIFY_QUEUE_UPDATED);
                    return @{@"ok": @YES};
                }
            }
        }
    }
    return @{@"ok": @NO};
}

- (NSDictionary *)resumeTaskWithID:(NSString *)taskID {
    if (!taskID) return @{@"ok": @NO};
    BOOL shouldKick = NO;
    @synchronized (self.tasks) {
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskID]) {
                NSNumber *pidNum = nil;
                @synchronized (self.activePIDs) { pidNum = self.activePIDs[taskID]; }
                if (pidNum && [pidNum intValue] > 0) {
                    kill([pidNum intValue], SIGCONT);
                    t[@"status"] = @"downloading";
                    [self persistQueue];
                    notify_post(MP_NOTIFY_QUEUE_UPDATED);
                    return @{@"ok": @YES};
                } else if ([t[@"status"] isEqualToString:@"paused"] || [t[@"status"] isEqualToString:@"failed"] || [t[@"status"] isEqualToString:@"cancelled"]) {
                    @synchronized (self.cancelledIDs) { [self.cancelledIDs removeObject:taskID]; }
                    t[@"status"] = @"queued";
                    shouldKick = YES;
                    [self persistQueue];
                    notify_post(MP_NOTIFY_QUEUE_UPDATED);
                }
            }
        }
    }
    if (shouldKick) [self scheduleNextWorkers];
    return @{@"ok": @YES};
}

- (NSDictionary *)cancelTaskWithID:(NSString *)taskID {
    if (!taskID) return @{@"ok": @NO};
    @synchronized (self.tasks) {
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskID]) {
                @synchronized (self.cancelledIDs) { [self.cancelledIDs addObject:taskID]; }
                NSNumber *pidNum = nil;
                @synchronized (self.activePIDs) { pidNum = self.activePIDs[taskID]; }
                if (pidNum && [pidNum intValue] > 0) {
                    kill([pidNum intValue], SIGCONT);
                    kill([pidNum intValue], SIGTERM);
                }
                t[@"status"] = @"cancelled";
                t[@"speed"] = @"";
                t[@"eta"] = @"";
                [self persistQueue];
                notify_post(MP_NOTIFY_QUEUE_UPDATED);
                return @{@"ok": @YES};
            }
        }
    }
    return @{@"ok": @NO};
}

- (NSDictionary *)deleteTaskWithID:(NSString *)taskID {
    if (!taskID) return @{@"ok": @NO};
    [self cancelTaskWithID:taskID];
    @synchronized (self.tasks) {
        NSMutableDictionary *target = nil;
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskID]) {
                target = t;
                break;
            }
        }
        if (target) {
            NSString *fp = target[@"filePath"];
            NSString *dlDir = [MPConfig downloadsDirectory];
            if ([fp isKindOfClass:[NSString class]] && ([fp hasPrefix:dlDir] || [fp hasPrefix:MP_DEFAULT_DL_DIR] || [fp hasPrefix:MP_MOBILE_DL_DIR])) {
                [[NSFileManager defaultManager] removeItemAtPath:fp error:nil];
            }
            [self.tasks removeObject:target];
            [self persistQueue];
            notify_post(MP_NOTIFY_QUEUE_UPDATED);
            return @{@"ok": @YES};
        }
    }
    return @{@"ok": @NO};
}

- (void)enqueueTask:(NSDictionary *)task {
    NSString *url = task[@"url"];
    if (![url isKindOfClass:[NSString class]] || url.length < 8) return;
    NSString *lower = [url lowercaseString];
    if (![lower hasPrefix:@"http://"] && ![lower hasPrefix:@"https://"] &&
        ![lower hasPrefix:@"rtmp://"] && ![lower hasPrefix:@"rtmps://"] &&
        ![lower hasPrefix:@"rtsp://"] && ![lower hasPrefix:@"mms://"]) {
        return;
    }

    NSMutableDictionary *entry = [task mutableCopy];
    entry[@"id"] = [[NSUUID UUID] UUIDString];
    entry[@"title"] = MPStr(task[@"title"], url.lastPathComponent ?: @"Media");
    entry[@"directUrl"] = MPStr(task[@"directUrl"], url);
    entry[@"qualityLabel"] = MPStr(task[@"qualityLabel"], @"Original");
    entry[@"status"] = @"queued";
    entry[@"progress"] = @(0.0);
    entry[@"speed"] = @"--";
    entry[@"eta"] = @"--";
    entry[@"totalSize"] = @"--";
    entry[@"createdAt"] = @([[NSDate date] timeIntervalSince1970]);

    @synchronized (self.tasks) {
        [self.tasks insertObject:entry atIndex:0];
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
    [self scheduleNextWorkers];
}

- (NSArray<NSDictionary *> *)currentQueueSnapshot {
    @synchronized (self.tasks) {
        NSMutableArray *copyArr = [NSMutableArray arrayWithCapacity:self.tasks.count];
        for (NSDictionary *d in self.tasks) {
            NSMutableDictionary *safe = [d mutableCopy];
            [safe removeObjectForKey:@"cookies"]; // Do not echo raw cookies back in status snapshots
            [copyArr addObject:safe];
        }
        return copyArr;
    }
}

- (void)persistQueue {
    NSMutableArray *snap = [NSMutableArray array];
    @synchronized (self.tasks) {
        for (NSDictionary *task in self.tasks) {
            [snap addObject:[task copy]];
        }
    }
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:snap options:NSJSONWritingPrettyPrinted error:&error];
    if (data) {
        NSString *queuePath = [MP_QUEUE_DIR stringByAppendingPathComponent:@"queue.json"];
        if (![data writeToFile:queuePath options:NSDataWritingAtomic error:&error]) {
            NSLog(@"[MediaPulse] Failed to persist download queue: %@", error);
        } else if (chmod([queuePath fileSystemRepresentation], 0600) != 0) {
            NSLog(@"[MediaPulse] Failed to restrict download queue permissions");
        }
    } else {
        NSLog(@"[MediaPulse] Failed to serialize download queue: %@", error);
    }
}

- (void)scheduleNextWorkers {
    NSInteger limit = [MPConfig maxConcurrentDownloads];
    while (YES) {
        NSMutableDictionary *nextTask = nil;
        @synchronized (self.tasks) {
            if (self.runningCount >= limit) break;
            for (NSMutableDictionary *t in [self.tasks reverseObjectEnumerator]) {
                if ([t[@"status"] isEqualToString:@"queued"]) {
                    nextTask = t;
                    t[@"status"] = @"downloading";
                    self.runningCount++;
                    break;
                }
            }
        }
        if (!nextTask) break;

        [self persistQueue];
        notify_post(MP_NOTIFY_QUEUE_UPDATED);

        dispatch_async(self.workerPool, ^{
            NSString *tid = nextTask[@"id"];
            BOOL ok = [self executeDownloadTask:nextTask];
            BOOL wasCancelled = NO;
            @synchronized (self.cancelledIDs) {
                wasCancelled = [self.cancelledIDs containsObject:tid];
                [self.cancelledIDs removeObject:tid];
            }

            NSString *finalTitle = @"Media";
            NSString *finalStatus = @"failed";
            @synchronized (self.tasks) {
                if (wasCancelled || [nextTask[@"status"] isEqualToString:@"cancelled"]) {
                    nextTask[@"status"] = @"cancelled";
                    finalStatus = @"cancelled";
                } else {
                    nextTask[@"status"] = ok ? @"completed" : @"failed";
                    finalStatus = nextTask[@"status"];
                    if (ok) {
                        nextTask[@"progress"] = @(100.0);
                        nextTask[@"eta"] = @"00:00";
                    }
                }
                nextTask[@"finishedAt"] = @([[NSDate date] timeIntervalSince1970]);
                [nextTask removeObjectForKey:@"cookies"];
                finalTitle = MPStr(nextTask[@"title"], @"Media");
                if (self.runningCount > 0) self.runningCount--;
            }

            if (![finalStatus isEqualToString:@"cancelled"] && [MPConfig isNotificationsEnabled]) {
                NSDictionary *ev = @{
                    @"id": tid ?: @"",
                    @"title": finalTitle,
                    @"status": finalStatus,
                    @"ts": @([[NSDate date] timeIntervalSince1970])
                };
                [ev writeToFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"last_event.plist"] atomically:YES];
                @synchronized (self.completionEvents) {
                    [self.completionEvents addObject:ev];
                    if (self.completionEvents.count > 100) {
                        [self.completionEvents removeObjectsInRange:NSMakeRange(0, self.completionEvents.count - 100)];
                    }
                    NSString *eventsPath = [MP_QUEUE_DIR stringByAppendingPathComponent:@"completion_events.plist"];
                    if (![self.completionEvents writeToFile:eventsPath atomically:YES]) {
                        NSLog(@"[MediaPulse] Failed to persist completion event");
                    }
                }
                notify_post(MP_NOTIFY_TASK_DONE);
            }

            [self persistQueue];
            notify_post(MP_NOTIFY_QUEUE_UPDATED);
            [self scheduleNextWorkers];
        });
    }
}

- (void)parseProgressLine:(NSString *)line intoTask:(NSMutableDictionary *)task {
    if (!line || line.length == 0) return;

    if ([line hasPrefix:@"MPFILE:"]) {
        NSString *fp = [[line substringFromIndex:7] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (fp.length > 0) {
            @synchronized (self.tasks) {
                task[@"filePath"] = fp;
                task[@"title"] = fp.lastPathComponent;
            }
        }
        return;
    }

    if ([line hasPrefix:@"MPPROG|"]) {
        NSArray *parts = [line componentsSeparatedByString:@"|"];
        if (parts.count >= 5) {
            NSString *pctStr = [[parts[1] stringByReplacingOccurrencesOfString:@"%" withString:@""] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *spdStr = [parts[2] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *etaStr = [parts[3] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *totStr = [parts[4] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            double pct = [pctStr doubleValue];
            @synchronized (self.tasks) {
                if (pct >= 0.0 && pct <= 100.0) task[@"progress"] = @(pct);
                if (spdStr.length > 0 && ![spdStr isEqualToString:@"NA"]) task[@"speed"] = spdStr;
                if (etaStr.length > 0 && ![etaStr isEqualToString:@"NA"]) task[@"eta"] = etaStr;
                if (totStr.length > 0 && ![totStr isEqualToString:@"NA"]) task[@"totalSize"] = totStr;
            }
        }
        return;
    }

    if ([line containsString:@"DL:"] && [line containsString:@"%)"]) {
        NSRegularExpression *pctRe = [NSRegularExpression regularExpressionWithPattern:@"\\(([0-9]+)%\\)" options:0 error:nil];
        NSTextCheckingResult *pm = [pctRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        NSRegularExpression *dlRe = [NSRegularExpression regularExpressionWithPattern:@"DL:([^\\s\\]]+)" options:0 error:nil];
        NSTextCheckingResult *dm = [dlRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        NSRegularExpression *etaRe = [NSRegularExpression regularExpressionWithPattern:@"ETA:([^\\s\\]]+)" options:0 error:nil];
        NSTextCheckingResult *em = [etaRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        @synchronized (self.tasks) {
            if (pm) task[@"progress"] = @([[line substringWithRange:[pm rangeAtIndex:1]] doubleValue]);
            if (dm) task[@"speed"] = [NSString stringWithFormat:@"%@/s", [line substringWithRange:[dm rangeAtIndex:1]]];
            if (em) task[@"eta"] = [line substringWithRange:[em rangeAtIndex:1]];
        }
    }
}

- (BOOL)isTaskCancelled:(NSString *)taskID {
    @synchronized (self.cancelledIDs) {
        return [self.cancelledIDs containsObject:taskID];
    }
}

- (BOOL)executeDownloadTask:(NSMutableDictionary *)task {
    [self ensureDirectories];
    NSString *tid = task[@"id"];
    NSString *url = task[@"url"];
    NSString *referer = MPStr(task[@"referer"], @"");
    NSString *origin = MPOriginFromURL(referer.length > 0 ? referer : url);
    NSString *formatId = MPStr(task[@"formatId"], @"");
    NSString *cookiesStr = MPStr(task[@"cookies"], nil);
    BOOL wantPlaylist = [task[@"playlist"] boolValue] || [MPConfig isPlaylistModeEnabled];
    NSString *userAgent = MPStr(task[@"userAgent"], @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1");
    MPOutputMode mode = task[@"mode"] ? [task[@"mode"] integerValue] : [MPConfig defaultOutputMode];

    NSString *dlDir = [MPConfig downloadsDirectory];
    NSString *outputTemplate = [dlDir stringByAppendingPathComponent:[MPConfig filenameTemplate]];
    NSString *tempCookiePath = [self writeTempCookiesFile:cookiesStr taskID:tid];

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

    BOOL result = NO;

    // 1. Primary Engine: yt-dlp with full HTTP Compatibility, Cookies Sync, Retries, Subtitles & Extended Codecs
    if (ytdlp && ![self isTaskCancelled:tid]) {
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        [args addObjectsFromArray:@[
            @"--newline",
            @"--continue",
            @"--no-mtime",
            @"--restrict-filenames",
            (wantPlaylist ? @"--yes-playlist" : @"--no-playlist"),
            @"--progress-template", @"download:MPPROG|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(progress._total_bytes_estimate_str)s",
            @"--print", @"after_move:MPFILE:%(filepath)s",
            @"--user-agent", userAgent
        ]];

        if ([MPConfig isCompatRetryEnabled]) {
            [args addObjectsFromArray:@[@"--retries", @"5", @"--fragment-retries", @"5", @"--retry-sleep", @"2"]];
            if (origin.length > 0) {
                [args addObjectsFromArray:@[@"--add-header", [NSString stringWithFormat:@"Origin:%@", origin]]];
            }
            [args addObjectsFromArray:@[@"--add-header", @"Accept-Language:ar,en-US;q=0.9,en;q=0.8"]];
        }

        if (referer.length > 0) {
            [args addObjectsFromArray:@[@"--referer", referer]];
        }
        if (tempCookiePath) {
            [args addObjectsFromArray:@[@"--cookies", tempCookiePath]];
        }
        if ([MPConfig isSpeedPulseProxyEnabled]) {
            [args addObjectsFromArray:@[@"--proxy", [MPConfig proxyAddress]]];
        }
        if (ffmpeg) {
            [args addObjectsFromArray:@[@"--ffmpeg-location", ffmpeg]];
        }
        if (aria2c && [MPConfig isMultiThreadEnabled] && ![[url lowercaseString] containsString:@".m3u8"]) {
            NSInteger threads = [MPConfig threadCount];
            NSString *ariaArgs = [NSString stringWithFormat:@"-x %ld -s %ld -k 1M --file-allocation=none --summary-interval=1", (long)threads, (long)threads];
            [args addObjectsFromArray:@[@"--downloader", aria2c, @"--downloader-args", [NSString stringWithFormat:@"aria2c:%@", ariaArgs]]];
        }

        if (mode == MPOutputModeAudioOnly) {
            NSString *audioFmt = [MPConfig preferredAudioFormat];
            [args addObjectsFromArray:@[@"-f", @"bestaudio/best", @"-x", @"--audio-format", audioFmt, @"--audio-quality", @"0", @"--embed-thumbnail", @"--add-metadata"]];
        } else if (mode == MPOutputModePhotosMP4) {
            NSString *fmt = formatId.length > 0 ? formatId : @"bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=hev1]+bestaudio[acodec^=mp4a]/best[ext=mp4]/best";
            [args addObjectsFromArray:@[
                @"-f", fmt,
                @"--merge-output-format", @"mp4",
                @"--remux-video", @"mp4",
                @"--embed-metadata"
            ]];
            if ([MPConfig isAutoSubtitleEnabled]) {
                [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", [MPConfig preferredSubtitleLang], @"--sub-format", @"srt/vtt/ttml/best", @"--embed-subs"]];
            }
        } else {
            NSString *fmt = formatId.length > 0 ? formatId : @"bv*+ba/b";
            [args addObjectsFromArray:@[@"-f", fmt, @"--embed-metadata", @"--embed-chapters"]];
            NSString *container = [MPConfig preferredContainer];
            if (![container isEqualToString:@"auto"]) {
                [args addObjectsFromArray:@[@"--merge-output-format", container]];
            }
            if ([MPConfig isAutoSubtitleEnabled]) {
                [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", [MPConfig preferredSubtitleLang], @"--sub-format", @"ass/srt/vtt/ttml/best", @"--embed-subs"]];
            }
        }

        [args addObjectsFromArray:@[@"-o", outputTemplate, url]];
        __weak typeof(self) weakSelf = self;
        int code = [self runCommandStreaming:ytdlp args:args env:env taskID:tid lineBlock:^(NSString *line) {
            [weakSelf parseProgressLine:line intoTask:task];
        }];
        if (code == 0 && ![self isTaskCancelled:tid]) {
            if (mode == MPOutputModePhotosMP4 && [MPConfig autoSaveToPhotos]) {
                NSString *fp = task[@"filePath"];
                if (fp.length > 0) [self saveFileToPhotos:fp];
                else [self saveLatestMP4ToPhotos];
            }
            result = YES;
        }
    }

    // 2. Fallback Engine: FFmpeg for HLS/DASH/RTMP/RTSP/FLV/TS/WMV/ASF/RMVB/OGV raw streams
    NSString *lower = [url lowercaseString];
    if (!result && ffmpeg && ![self isTaskCancelled:tid] &&
        ([lower containsString:@".m3u8"] || [lower containsString:@".mpd"] || [lower containsString:@".ts"] ||
         [lower hasPrefix:@"rtmp://"] || [lower hasPrefix:@"rtmps://"] || [lower hasPrefix:@"rtsp://"] ||
         [lower hasPrefix:@"mms://"] || [lower containsString:@".flv"] || [lower containsString:@".rmvb"])) {
        NSString *stamp = [NSString stringWithFormat:@"MediaPulse_%.0f", [[NSDate date] timeIntervalSince1970]];
        NSString *audioFormat = [[MPConfig preferredAudioFormat] lowercaseString];
        NSDictionary *audioEncoders = @{
            @"m4a": @[@"aac", @"192k"],
            @"mp3": @[@"libmp3lame", @"320k"],
            @"flac": @[@"flac", @""],
            @"alac": @[@"alac", @""],
            @"opus": @[@"libopus", @"160k"],
            @"wav": @[@"pcm_s16le", @""],
            @"aiff": @[@"pcm_s16be", @""]
        };
        if (![audioEncoders objectForKey:audioFormat]) audioFormat = @"m4a";
        NSString *ext = (mode == MPOutputModePhotosMP4) ? @"mp4" : (mode == MPOutputModeAudioOnly ? audioFormat : @"mkv");
        NSString *outFile = [dlDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", stamp, ext]];
        NSMutableArray *ffArgs = [NSMutableArray arrayWithObjects:@"-y", @"-reconnect", @"1", @"-reconnect_streamed", @"1", @"-reconnect_delay_max", @"5", @"-user_agent", userAgent, nil];
        NSMutableString *hdrs = [NSMutableString string];
        if (referer.length > 0) [hdrs appendFormat:@"Referer: %@\r\n", referer];
        if (origin.length > 0) [hdrs appendFormat:@"Origin: %@\r\n", origin];
        if (hdrs.length > 0) {
            [ffArgs addObjectsFromArray:@[@"-headers", hdrs]];
        }
        [ffArgs addObjectsFromArray:@[@"-i", url]];
        if (mode == MPOutputModeAudioOnly) {
            NSArray *encoder = audioEncoders[audioFormat];
            [ffArgs addObjectsFromArray:@[@"-map", @"0:a:0", @"-vn", @"-c:a", encoder[0]]];
            if ([encoder[1] length] > 0) {
                [ffArgs addObjectsFromArray:@[@"-b:a", encoder[1]]];
            }
        } else {
            [ffArgs addObjectsFromArray:@[@"-c", @"copy"]];
        }
        [ffArgs addObject:outFile];
        int code = [self runCommandStreaming:ffmpeg args:ffArgs env:env taskID:tid lineBlock:nil];
        if (code == 0 && ![self isTaskCancelled:tid]) {
            @synchronized (self.tasks) {
                task[@"filePath"] = outFile;
                task[@"title"] = outFile.lastPathComponent;
            }
            if ([ext isEqualToString:@"mp4"] && [MPConfig autoSaveToPhotos]) {
                [self saveFileToPhotos:outFile];
            }
            result = YES;
        }
    }

    // 3. Fallback Engine: aria2c multi-thread direct file download (supports all containers, subtitles, audio)
    if (!result && mode != MPOutputModeAudioOnly && aria2c && ![self isTaskCancelled:tid] &&
        ([lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"])) {
        NSString *threads = [NSString stringWithFormat:@"%ld", (long)[MPConfig threadCount]];
        NSMutableArray *aArgs = [NSMutableArray arrayWithObjects:
            @"-c", @"-x", threads, @"-s", threads, @"--max-tries=5", @"--retry-wait=2", @"--summary-interval=1",
            @"-d", dlDir, @"-U", userAgent, nil];
        if (referer.length > 0) {
            [aArgs addObjectsFromArray:@[@"--referer", referer]];
        }
        if (origin.length > 0 && [MPConfig isCompatRetryEnabled]) {
            [aArgs addObjectsFromArray:@[@"--header", [NSString stringWithFormat:@"Origin: %@", origin]]];
        }
        if (tempCookiePath) {
            [aArgs addObjectsFromArray:@[@"--load-cookies", tempCookiePath]];
        }
        [aArgs addObject:url];
        __weak typeof(self) weakSelf = self;
        int code = [self runCommandStreaming:aria2c args:aArgs env:env taskID:tid lineBlock:^(NSString *line) {
            [weakSelf parseProgressLine:line intoTask:task];
        }];
        result = (code == 0 && ![self isTaskCancelled:tid]);
    }

    if (tempCookiePath) {
        [[NSFileManager defaultManager] removeItemAtPath:tempCookiePath error:nil];
    }

    return result;
}

- (void)saveLatestMP4ToPhotos {
    NSString *dlDir = [MPConfig downloadsDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *items = [fm contentsOfDirectoryAtPath:dlDir error:nil];
    NSString *newestPath = nil;
    NSDate *newestDate = [NSDate distantPast];
    for (NSString *fn in items) {
        if (![[fn.pathExtension lowercaseString] isEqualToString:@"mp4"]) continue;
        NSString *full = [dlDir stringByAppendingPathComponent:fn];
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
    }];
}

@end
