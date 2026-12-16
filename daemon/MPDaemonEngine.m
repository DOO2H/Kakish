#import "MPDaemonEngine.h"
#import "MPSharedConfig.h"
#import <Security/Security.h>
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
    if (bytes >= 1073741824ULL) return [NSString stringWithFormat:@"%.2f GB", (double)bytes / 1073741824.0];
    if (bytes >= 1048576ULL) return [NSString stringWithFormat:@"%.1f MB", (double)bytes / 1048576.0];
    if (bytes >= 1024ULL) return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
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
    if (u.port) return [NSString stringWithFormat:@"%@://%@:%@", u.scheme, u.host, u.port];
    return [NSString stringWithFormat:@"%@://%@", u.scheme, u.host];
}

static NSString *MPCookieHeaderFromNetscape(NSString *netscapeCookies, NSString *targetURLStr) {
    if (![netscapeCookies isKindOfClass:[NSString class]] || netscapeCookies.length < 10) return @"";
    NSURL *u = [NSURL URLWithString:targetURLStr ?: @""];
    NSString *host = [u.host lowercaseString] ?: @"";
    NSMutableArray<NSString *> *pairs = [NSMutableArray array];
    NSArray<NSString *> *lines = [netscapeCookies componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *line in lines) {
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSArray<NSString *> *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count < 7) continue;
        NSString *dom = [[cols[0] lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *cleanDom = [dom hasPrefix:@"."] ? [dom substringFromIndex:1] : dom;
        if (host.length > 0 && cleanDom.length > 0) {
            BOOL matches = [host isEqualToString:cleanDom] || [host hasSuffix:[NSString stringWithFormat:@".%@", cleanDom]];
            if (!matches) continue;
        }
        NSString *name = cols[5];
        NSString *val = cols[6];
        if (name.length > 0) [pairs addObject:[NSString stringWithFormat:@"%@=%@", name, val ?: @""]];
    }
    return [pairs componentsJoinedByString:@"; "];
}

static BOOL MPManifestHasDRM(NSString *text) {
    if (!text || text.length == 0) return NO;
    NSString *up = [text uppercaseString];
    return ([up containsString:@"METHOD=SAMPLE-AES"] ||
            [up containsString:@"COM.APPLE.STREAMINGKEYDELIVERY"] ||
            [up containsString:@"SKD://"] ||
            [up containsString:@"EDEF8BA9-79D6-4ACE-A3C8-27DCD51D21ED"] ||
            [up containsString:@"9A04F079-9840-4286-AB92-E65BE0885F95"] ||
            [up containsString:@"COM.WIDEVINE.ALPHA"] ||
            [up containsString:@"COM.MICROSOFT.PLAYREADY"]);
}

static BOOL MPTextIndicatesDRM(NSString *errText) {
    if (!errText || errText.length == 0) return NO;
    NSString *low = [errText lowercaseString];
    return ([low containsString:@"drm protected"] ||
            [low containsString:@"this video is drm"] ||
            [low containsString:@"widevine"] ||
            [low containsString:@"fairplay"] ||
            [low containsString:@"playready"] ||
            [low containsString:@"encrypted with drm"]);
}

static BOOL MPIsSafePathInsideDir(NSString *candidate, NSString *allowedDir) {
    if (![candidate isKindOfClass:[NSString class]] || candidate.length == 0) return NO;
    if (![allowedDir isKindOfClass:[NSString class]] || allowedDir.length == 0) return NO;
    NSString *stdCand = [candidate stringByStandardizingPath];
    NSString *stdDir = [allowedDir stringByStandardizingPath];
    if (![stdDir hasSuffix:@"/"]) stdDir = [stdDir stringByAppendingString:@"/"];
    return [stdCand hasPrefix:stdDir] && stdCand.length > stdDir.length;
}

@interface MPDaemonEngine ()
@property (nonatomic, strong) dispatch_queue_t workerPool;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *tasks;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *activePIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *cancelledIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *pausedIDs;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *eventRing;
@property (nonatomic, assign) NSInteger eventSeq;
@property (nonatomic, assign) NSInteger runningCount;
@property (nonatomic, assign) int serverFD;
@property (nonatomic, copy) NSString *ipcToken;
@end

@implementation MPDaemonEngine

+ (instancetype)sharedEngine {
    static MPDaemonEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _workerPool = dispatch_queue_create("com.mediapulse.pro.workers", DISPATCH_QUEUE_CONCURRENT);
        _tasks = [NSMutableArray array];
        _activePIDs = [NSMutableDictionary dictionary];
        _cancelledIDs = [NSMutableSet set];
        _pausedIDs = [NSMutableSet set];
        _eventRing = [NSMutableArray array];
        _eventSeq = 0;
        _runningCount = 0;
        _serverFD = -1;
        [self ensureDirectories];
        [self ensureIPCToken];
        [self restoreQueueFromDisk];
    }
    return self;
}

- (void)ensureDirectories {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:MP_QUEUE_DIR withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:MP_LOGS_DIR withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:MP_BIN_DIR withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:[MPConfig downloadsDirectory] withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)ensureIPCToken {
    NSString *existing = [MPConfig readIPCToken];
    if (existing.length >= 32) {
        self.ipcToken = existing;
        chmod([MP_TOKEN_FILE UTF8String], 0600);
        return;
    }
    uint8_t bytes[24];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        arc4random_buf(bytes, sizeof(bytes));
    }
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(bytes) * 2];
    for (size_t i = 0; i < sizeof(bytes); i++) [hex appendFormat:@"%02x", bytes[i]];
    self.ipcToken = [hex copy];
    NSData *d = [self.ipcToken dataUsingEncoding:NSUTF8StringEncoding];
    [d writeToFile:MP_TOKEN_FILE atomically:YES];
    chmod([MP_TOKEN_FILE UTF8String], 0600);
}

- (void)recordEventType:(NSString *)eventType taskID:(NSString *)tid title:(NSString *)title status:(NSString *)status filePath:(NSString *)filePath detail:(NSString *)detail autoPhotos:(BOOL)autoPhotos isDRM:(BOOL)isDRM {
    @synchronized (self.eventRing) {
        self.eventSeq++;
        NSDictionary *ev = @{
            @"seq": @(self.eventSeq),
            @"type": eventType ?: @"done",
            @"id": tid ?: @"",
            @"title": title ?: @"Media",
            @"status": status ?: @"",
            @"filePath": filePath ?: @"",
            @"detail": detail ?: @"",
            @"autoSavePhotos": @(autoPhotos),
            @"drm": @(isDRM),
            @"ts": @([[NSDate date] timeIntervalSince1970])
        };
        [self.eventRing addObject:ev];
        if (self.eventRing.count > 40) [self.eventRing removeObjectAtIndex:0];
        [ev writeToFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"last_event.plist"] atomically:YES];
    }
    notify_post(MP_NOTIFY_TASK_DONE);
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
                    NSString *st = m[@"status"];
                    if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"starting"] || [st isEqualToString:@"merging"]) {
                        m[@"status"] = @"paused";
                        m[@"stage"] = @"paused";
                    }
                    [self.tasks addObject:m];
                }
            }
        }
    }
}

- (NSString *)resolveBinary:(NSString *)name {
    NSArray *candidates = @[
        [MP_BIN_DIR stringByAppendingPathComponent:name],
        [NSString stringWithFormat:@"/var/jb/usr/bin/%@", name],
        [NSString stringWithFormat:@"/var/jb/usr/local/bin/%@", name],
        [NSString stringWithFormat:@"/usr/bin/%@", name],
        [NSString stringWithFormat:@"/bin/%@", name]
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) return path;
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

- (void)drainFD:(int)fd lineBlock:(void (^)(NSString *line))lineBlock {
    NSMutableData *pending = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        [pending appendBytes:buf length:(NSUInteger)n];
        while (pending.length > 0) {
            const char *bytes = (const char *)pending.bytes;
            const char *nl = memchr(bytes, '\n', pending.length);
            const char *cr = memchr(bytes, '\r', pending.length);
            const char *sep = (nl && cr) ? ((nl < cr) ? nl : cr) : (nl ?: cr);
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

- (int)runCommandStreaming:(NSString *)binPath args:(NSArray<NSString *> *)args env:(NSDictionary *)extraEnv taskID:(NSString *)taskID stdoutBlock:(void (^)(NSString *line))stdoutBlock stderrBlock:(void (^)(NSString *line))stderrBlock {
    if (!binPath) return -1;
    int outPipe[2], errPipe[2];
    if (pipe(outPipe) != 0) return -1;
    if (pipe(errPipe) != 0) { close(outPipe[0]); close(outPipe[1]); return -1; }

    NSUInteger argc = args.count + 1;
    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    if (!argv) {
        close(outPipe[0]); close(outPipe[1]);
        close(errPipe[0]); close(errPipe[1]);
        return -1;
    }

    argv[0] = strdup([binPath UTF8String]);
    for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = strdup([args[i] UTF8String]);
    argv[argc] = NULL;

    NSMutableDictionary *mergedEnv = [NSMutableDictionary dictionaryWithDictionary:[[NSProcessInfo processInfo] environment]];
    mergedEnv[@"PATH"] = [NSString stringWithFormat:@"%@:/var/jb/usr/bin:/var/jb/usr/local/bin:/var/jb/bin:/usr/bin:/bin", MP_BIN_DIR];
    mergedEnv[@"PYTHONUNBUFFERED"] = @"1";
    mergedEnv[@"LANG"] = @"en_US.UTF-8";
    if (extraEnv) [mergedEnv addEntriesFromDictionary:extraEnv];

    char **envp = (char **)calloc(mergedEnv.count + 1, sizeof(char *));
    NSUInteger envIdx = 0;
    for (NSString *k in mergedEnv) {
        NSString *pair = [NSString stringWithFormat:@"%@=%@", k, mergedEnv[k]];
        envp[envIdx++] = strdup([pair UTF8String]);
    }
    envp[envIdx] = NULL;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, outPipe[0]);
    posix_spawn_file_actions_addclose(&actions, errPipe[0]);
    posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, outPipe[1]);
    posix_spawn_file_actions_addclose(&actions, errPipe[1]);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = 0;
    int spawnRes = posix_spawn(&pid, [binPath UTF8String], &actions, &attr, argv, envp);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(outPipe[1]);
    close(errPipe[1]);

    if (spawnRes == 0 && taskID) {
        @synchronized (self.activePIDs) { self.activePIDs[taskID] = @(pid); }
    }

    if (spawnRes == 0) {
        dispatch_group_t grp = dispatch_group_create();
        dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        int stdoutFD = outPipe[0];
        int stderrFD = errPipe[0];
        dispatch_group_async(grp, q, ^{ [self drainFD:stdoutFD lineBlock:stdoutBlock]; close(stdoutFD); });
        dispatch_group_async(grp, q, ^{ [self drainFD:stderrFD lineBlock:stderrBlock]; close(stderrFD); });
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    } else {
        close(outPipe[0]);
        close(errPipe[0]);
    }

    int status = -1;
    if (spawnRes == 0) {
        if (waitpid(pid, &status, 0) < 0) status = -1;
        else if (WIFEXITED(status)) status = WEXITSTATUS(status);
        else status = -1;
        if (taskID) {
            @synchronized (self.activePIDs) { [self.activePIDs removeObjectForKey:taskID]; }
        }
    }

    for (NSUInteger i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    for (NSUInteger i = 0; i < envIdx; i++) free(envp[i]);
    free(envp);
    return status;
}

- (NSDictionary *)captureCommandSplit:(NSString *)binPath args:(NSArray<NSString *> *)args env:(NSDictionary *)extraEnv {
    NSMutableString *outStr = [NSMutableString string];
    NSMutableString *errStr = [NSMutableString string];
    int code = [self runCommandStreaming:binPath args:args env:extraEnv taskID:nil stdoutBlock:^(NSString *line) {
        @synchronized (outStr) { [outStr appendString:line]; [outStr appendString:@"\n"]; }
    } stderrBlock:^(NSString *line) {
        @synchronized (errStr) { [errStr appendString:line]; [errStr appendString:@"\n"]; }
    }];
    return @{@"code": @(code), @"stdout": outStr, @"stderr": errStr};
}

- (NSString *)binaryVersion:(NSString *)name flag:(NSString *)flag {
    NSString *path = [self resolveBinary:name];
    if (!path) return @"Missing";
    NSDictionary *r = [self captureCommandSplit:path args:@[flag ?: @"--version"] env:nil];
    NSString *first = [[[r[@"stdout"] componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] firstObject] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (first.length == 0) {
        first = [[[r[@"stderr"] componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] firstObject] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (first.length > 48) first = [first substringToIndex:48];
    return first.length > 0 ? first : @"Ready";
}

- (NSString *)freeDiskSpaceFormatted {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:[MPConfig downloadsDirectory] error:nil];
    unsigned long long freeBytes = [attrs[NSFileSystemFreeSize] unsignedLongLongValue];
    return freeBytes > 0 ? MPFormatBytes(freeBytes) : @"--";
}

- (void)installOrUpdateYtDlp {
    [self ensureDirectories];
    NSString *existing = [self resolveBinary:@"yt-dlp"];
    NSString *localBin = [MP_BIN_DIR stringByAppendingPathComponent:@"yt-dlp"];
    if (existing && ![existing isEqualToString:localBin]) {
        [self captureCommandSplit:existing args:@[@"-U"] env:nil];
        return;
    }
    NSString *dlURL = @"https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp";
    NSString *tmpPath = [localBin stringByAppendingString:@".tmp"];
    NSString *curl = [self resolveBinary:@"curl"];
    NSString *py3 = [self resolveBinary:@"python3"];
    int code = -1;
    if (curl) {
        code = [self runCommandStreaming:curl args:@[@"-fL", @"--connect-timeout", @"15", @"-o", tmpPath, dlURL] env:nil taskID:nil stdoutBlock:nil stderrBlock:nil];
    } else if (py3) {
        NSString *pyCode = [NSString stringWithFormat:@"import urllib.request; urllib.request.urlretrieve('%@', '%@')", dlURL, tmpPath];
        code = [self runCommandStreaming:py3 args:@[@"-c", pyCode] env:nil taskID:nil stdoutBlock:nil stderrBlock:nil];
    }
    if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:tmpPath]) {
        chmod([tmpPath UTF8String], 0755);
        [[NSFileManager defaultManager] removeItemAtPath:localBin error:nil];
        [[NSFileManager defaultManager] moveItemAtPath:tmpPath toPath:localBin error:nil];
        chmod([localBin UTF8String], 0755);
    } else if (existing) {
        [self captureCommandSplit:existing args:@[@"-U"] env:nil];
    }
}

- (void)start {
    [self startLocalControlServer];
    [self scheduleNextWorkers];
}

- (void)startLocalControlServer {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (1) {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            if (fd < 0) { sleep(2); continue; }
            int yes = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_addr.s_addr = inet_addr("127.0.0.1");
            addr.sin_port = htons(MP_IPC_PORT);

            if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 32) < 0) {
                close(fd);
                sleep(2);
                continue;
            }
            self.serverFD = fd;
            while (1) {
                int client = accept(fd, NULL, NULL);
                if (client < 0) continue;
                int noSigPipe = 1;
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    [self handleClientSocket:client];
                });
            }
        }
    });
}

- (NSDictionary *)probeQualitiesForURL:(NSString *)url referer:(NSString *)referer cookies:(NSString *)cookies userAgent:(NSString *)userAgent {
    NSMutableArray *qualities = [NSMutableArray array];
    NSString *resolvedTitle = nil;
    NSString *directFallbackURL = url;
    BOOL isPlaylist = NO;
    BOOL hlsHasSeparateAudio = NO;

    NSString *ua = userAgent.length > 0 ? userAgent : @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1";
    NSString *lowerURL = [url lowercaseString];
    NSString *ytdlp = [self resolveBinary:@"yt-dlp"];

    if ([lowerURL containsString:@".m3u8"] || [lowerURL containsString:@".mpd"]) {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8.0];
        if (referer.length > 0) {
            [req setValue:referer forHTTPHeaderField:@"Referer"];
            NSString *orig = MPOriginFromURL(referer);
            if (orig.length > 0) [req setValue:orig forHTTPHeaderField:@"Origin"];
        }
        [req setValue:ua forHTTPHeaderField:@"User-Agent"];
        NSString *ckHdr = MPCookieHeaderFromNetscape(cookies, url);
        if (ckHdr.length > 0) [req setValue:ckHdr forHTTPHeaderField:@"Cookie"];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSString *manifest = nil;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (data) manifest = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)));

        if (MPManifestHasDRM(manifest)) {
            return @{@"ok": @NO, @"drm": @YES, @"error": @"drm_protected"};
        }

        if (manifest && [manifest containsString:@"#EXT-X-MEDIA:"] && [[manifest uppercaseString] containsString:@"TYPE=AUDIO"]) {
            hlsHasSeparateAudio = YES;
        }

        if (manifest && [manifest containsString:@"#EXT-X-STREAM-INF"] && (!hlsHasSeparateAudio || !ytdlp)) {
            NSArray *lines = [manifest componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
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
                double fps = 0;
                BOOL isHDR = [[line uppercaseString] containsString:@"VIDEO-RANGE=PQ"] || [[line uppercaseString] containsString:@"VIDEO-RANGE=HLG"];

                NSRange rRange = [line rangeOfString:@"RESOLUTION="];
                if (rRange.location != NSNotFound) {
                    NSString *sub = [line substringFromIndex:NSMaxRange(rRange)];
                    NSString *tok = [[sub componentsSeparatedByString:@","] firstObject];
                    NSArray *dims = [tok componentsSeparatedByString:@"x"];
                    if (dims.count == 2) {
                        height = [dims[1] integerValue];
                        NSString *tag4k = (height >= 2160) ? @" 4K" : ((height >= 1440) ? @" 2K" : @"");
                        resStr = [NSString stringWithFormat:@"%ldp%@", (long)height, tag4k];
                    }
                }
                NSRange fRange = [line rangeOfString:@"FRAME-RATE="];
                if (fRange.location != NSNotFound) {
                    NSString *sub = [line substringFromIndex:NSMaxRange(fRange)];
                    fps = [[[sub componentsSeparatedByString:@","] firstObject] doubleValue];
                }
                NSString *fpsTag = (fps >= 50.0) ? [NSString stringWithFormat:@" • %.0ffps", fps] : @"";
                NSString *hdrTag = isHDR ? @" • HDR" : @"";
                [qualities addObject:@{
                    @"label": [NSString stringWithFormat:@"%@%@%@ [HLS]", resStr, fpsTag, hdrTag],
                    @"formatId": @"",
                    @"directUrl": absVariant,
                    @"height": @(height),
                    @"fps": @(fps),
                    @"mode": @(MPOutputModeOriginalCopy)
                }];
            }
            [qualities sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                NSComparisonResult c = [b[@"height"] compare:a[@"height"]];
                if (c != NSOrderedSame) return c;
                return [b[@"fps"] compare:a[@"fps"]];
            }];
        }
    }

    if (ytdlp && qualities.count == 0) {
        NSString *tempCookiePath = [self writeTempCookiesFile:cookies taskID:[[NSUUID UUID] UUIDString]];
        NSMutableArray *args = [NSMutableArray arrayWithObjects:@"--no-playlist", @"--no-warnings", @"--skip-download", @"-J", @"--user-agent", ua, nil];
        if (referer.length > 0) {
            [args addObjectsFromArray:@[@"--referer", referer]];
            NSString *orig = MPOriginFromURL(referer);
            if (orig.length > 0) [args addObjectsFromArray:@[@"--add-header", [NSString stringWithFormat:@"Origin:%@", orig]]];
        }
        if (tempCookiePath) [args addObjectsFromArray:@[@"--cookies", tempCookiePath]];
        if ([MPConfig isSpeedPulseProxyEnabled]) [args addObjectsFromArray:@[@"--proxy", [MPConfig proxyAddress]]];
        [args addObject:url];

        NSDictionary *res = [self captureCommandSplit:ytdlp args:args env:nil];
        if (tempCookiePath) [[NSFileManager defaultManager] removeItemAtPath:tempCookiePath error:nil];

        if (MPTextIndicatesDRM(res[@"stderr"] ?: @"")) {
            return @{@"ok": @NO, @"drm": @YES, @"error": @"drm_protected"};
        }

        NSString *rawOut = res[@"stdout"] ?: @"";
        NSRange brace = [rawOut rangeOfString:@"{"];
        if (brace.location != NSNotFound) {
            NSData *jsonData = [[rawOut substringFromIndex:brace.location] dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *meta = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
            if ([meta isKindOfClass:[NSDictionary class]]) {
                if ([meta[@"has_drm"] boolValue]) return @{@"ok": @NO, @"drm": @YES, @"error": @"drm_protected"};
                resolvedTitle = MPStr(meta[@"title"], nil);
                if ([meta[@"_type"] isEqualToString:@"playlist"] || [url containsString:@"list="]) isPlaylist = YES;
                if ([meta[@"url"] isKindOfClass:[NSString class]]) directFallbackURL = meta[@"url"];
                NSArray *formats = meta[@"formats"];
                if ([formats isKindOfClass:[NSArray class]]) {
                    NSMutableDictionary<NSString *, NSDictionary *> *bestByBucket = [NSMutableDictionary dictionary];
                    for (NSDictionary *f in formats) {
                        if (![f isKindOfClass:[NSDictionary class]] || [f[@"has_drm"] boolValue]) continue;
                        if ([MPStr(f[@"vcodec"], @"none") isEqualToString:@"none"]) continue;
                        NSInteger h = MPInt(f[@"height"]);
                        if (h <= 0) continue;
                        double fps = MPDouble(f[@"fps"]);
                        BOOL highFPS = (fps >= 48.0);
                        NSString *dr = [MPStr(f[@"dynamic_range"], @"SDR") uppercaseString];
                        BOOL isHDR = (![dr isEqualToString:@"SDR"] && dr.length > 0);
                        NSString *bucket = [NSString stringWithFormat:@"%ld_%d_%d", (long)h, highFPS ? 1 : 0, isHDR ? 1 : 0];
                        NSDictionary *prev = bestByBucket[bucket];
                        double score = MPDouble(f[@"tbr"]) + (MPDouble(f[@"vbr"]) * 0.5);
                        double prevScore = prev ? (MPDouble(prev[@"tbr"]) + (MPDouble(prev[@"vbr"]) * 0.5)) : -1.0;
                        if (!prev || score > prevScore) bestByBucket[bucket] = f;
                    }

                    NSArray *sortedFormats = [[bestByBucket allValues] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                        NSInteger ha = MPInt(a[@"height"]), hb = MPInt(b[@"height"]);
                        if (ha != hb) return (hb > ha) ? NSOrderedDescending : NSOrderedAscending;
                        BOOL hdrA = ![[MPStr(a[@"dynamic_range"], @"SDR") uppercaseString] isEqualToString:@"SDR"];
                        BOOL hdrB = ![[MPStr(b[@"dynamic_range"], @"SDR") uppercaseString] isEqualToString:@"SDR"];
                        if (hdrA != hdrB) return hdrB ? NSOrderedDescending : NSOrderedAscending;
                        double fpsA = MPDouble(a[@"fps"]), fpsB = MPDouble(b[@"fps"]);
                        if (fpsA != fpsB) return (fpsB > fpsA) ? NSOrderedDescending : NSOrderedAscending;
                        return (MPDouble(b[@"tbr"]) > MPDouble(a[@"tbr"])) ? NSOrderedDescending : NSOrderedAscending;
                    }];

                    for (NSDictionary *f in sortedFormats) {
                        NSInteger h = MPInt(f[@"height"]);
                        NSString *fid = MPStr(f[@"format_id"], @"");
                        NSString *ext = [MPStr(f[@"ext"], @"mp4") uppercaseString];
                        NSString *vcodec = MPStr(f[@"vcodec"], @"");
                        NSString *shortCodec = @"";
                        if ([vcodec hasPrefix:@"av01"]) shortCodec = @"AV1";
                        else if ([vcodec hasPrefix:@"vp9"] || [vcodec hasPrefix:@"vp09"]) shortCodec = @"VP9";
                        else if ([vcodec hasPrefix:@"hev"] || [vcodec hasPrefix:@"hvc"]) shortCodec = @"HEVC";
                        else if ([vcodec hasPrefix:@"avc"]) shortCodec = @"H.264";

                        double fps = MPDouble(f[@"fps"]);
                        NSString *fpsTag = (fps >= 48.0) ? [NSString stringWithFormat:@" • %.0ffps", fps] : @"";
                        NSString *dr = [MPStr(f[@"dynamic_range"], @"SDR") uppercaseString];
                        NSString *hdrTag = (![dr isEqualToString:@"SDR"] && dr.length > 0) ? [NSString stringWithFormat:@" • %@", dr] : @"";
                        unsigned long long fsize = MPULL(f[@"filesize"]) ?: MPULL(f[@"filesize_approx"]);
                        NSString *sizeTag = fsize > 0 ? [NSString stringWithFormat:@" • %@", MPFormatBytes(fsize)] : @"";
                        NSString *tagRes = (h >= 4320) ? @" 8K" : ((h >= 2160) ? @" 4K" : ((h >= 1440) ? @" 2K" : @""));
                        NSString *codecPart = shortCodec.length > 0 ? [NSString stringWithFormat:@" %@", shortCodec] : @"";
                        NSString *label = [NSString stringWithFormat:@"%ldp%@%@%@ (%@%@)%@", (long)h, tagRes, fpsTag, hdrTag, ext, codecPart, sizeTag];
                        NSString *fDirect = MPStr(f[@"url"], directFallbackURL);
                        NSString *acodec = MPStr(f[@"acodec"], @"none");
                        NSString *selector = [acodec isEqualToString:@"none"] ? [NSString stringWithFormat:@"%@+bestaudio/best", fid] : fid;

                        [qualities addObject:@{
                            @"label": label,
                            @"formatId": selector,
                            @"directUrl": fDirect ?: url,
                            @"height": @(h),
                            @"fps": @(fps),
                            @"mode": @(MPOutputModeOriginalCopy)
                        }];
                    }
                }
            }
        }
    }

    if (isPlaylist || [url containsString:@"list="] || [url containsString:@"/playlist"]) {
        [qualities addObject:@{@"label": [MPConfig localized:@"DOWNLOAD_PLAYLIST"], @"formatId": @"bv*+ba/b", @"directUrl": directFallbackURL ?: url, @"height": @(9999), @"playlist": @YES, @"mode": @(MPOutputModeOriginalCopy)}];
    }
    [qualities addObject:@{@"label": [MPConfig localized:@"DOWNLOAD_ORIGINAL"], @"formatId": @"bv*+ba/b", @"directUrl": directFallbackURL ?: url, @"height": @(9999), @"mode": @(MPOutputModeOriginalCopy)}];
    [qualities addObject:@{@"label": [MPConfig localized:@"DOWNLOAD_PHOTOS"], @"formatId": @"", @"directUrl": directFallbackURL ?: url, @"height": @(1080), @"mode": @(MPOutputModePhotosMP4)}];
    [qualities addObject:@{@"label": [MPConfig localized:@"DOWNLOAD_AUDIO"], @"formatId": @"bestaudio/best", @"directUrl": directFallbackURL ?: url, @"height": @(0), @"mode": @(MPOutputModeAudioOnly)}];

    return @{@"ok": @YES, @"title": resolvedTitle ?: @"", @"directUrl": directFallbackURL ?: url, @"qualities": qualities};
}

- (NSArray<NSDictionary *> *)listDownloadedFiles {
    [self ensureDirectories];
    NSString *dlDir = [MPConfig downloadsDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:dlDir error:nil] ?: @[];
    NSMutableArray *list = [NSMutableArray array];
    for (NSString *fn in names) {
        if ([fn hasPrefix:@"."] || [fn hasSuffix:@".part"] || [fn hasSuffix:@".ytdl"] || [fn hasSuffix:@".aria2"]) continue;
        NSString *full = [dlDir stringByAppendingPathComponent:fn];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
        NSDate *mod = attrs[NSFileModificationDate] ?: [NSDate distantPast];
        [list addObject:@{@"name": fn, @"path": full, @"ext": [[fn pathExtension] uppercaseString] ?: @"FILE", @"size": @(sz), @"sizeFormatted": MPFormatBytes(sz), @"modified": @([mod timeIntervalSince1970])}];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"modified"] compare:a[@"modified"]]; }];
    return list;
}

- (BOOL)isAllowedDeletePath:(NSString *)path {
    return MPIsSafePathInsideDir(path, [MPConfig downloadsDirectory]) ||
           MPIsSafePathInsideDir(path, MP_DEFAULT_DL_DIR) ||
           MPIsSafePathInsideDir(path, MP_MOBILE_DL_DIR);
}

- (void)handleClientSocket:(int)client {
    NSMutableData *buf = [NSMutableData data];
    char chunk[8192];
    ssize_t n;
    while ((n = read(client, chunk, sizeof(chunk))) > 0) {
        [buf appendBytes:chunk length:(NSUInteger)n];
        if (memchr(chunk, '\n', (size_t)n) != NULL) break;
        if (buf.length > 2 * 1024 * 1024) break;
    }

    NSDictionary *req = [NSJSONSerialization JSONObjectWithData:buf options:0 error:nil];
    NSDictionary *resp = @{@"ok": @NO, @"error": @"invalid_json"};

    if ([req isKindOfClass:[NSDictionary class]]) {
        NSString *tok = MPStr(req[@"token"], @"");
        if (self.ipcToken.length > 0 && ![tok isEqualToString:self.ipcToken]) {
            resp = @{@"ok": @NO, @"error": @"unauthorized"};
        } else {
            NSString *action = req[@"action"] ?: @"enqueue";
            if ([action isEqualToString:@"ping"]) {
                NSInteger activeCnt = 0;
                @synchronized (self.tasks) { activeCnt = self.runningCount; }
                resp = @{
                    @"ok": @YES,
                    @"daemon": @"mediapulsed",
                    @"version": @"1.3.0",
                    @"saveDir": [MPConfig downloadsDirectory],
                    @"freeSpace": [self freeDiskSpaceFormatted],
                    @"concurrentLimit": @([MPConfig maxConcurrentDownloads]),
                    @"turboMaxSpeed": @([MPConfig isTurboMaxSpeedEnabled]),
                    @"activeCount": @(activeCnt),
                    @"enabled": @([MPConfig isBackgroundDaemonEnabled]),
                    @"yt_dlp": @([self resolveBinary:@"yt-dlp"] != nil),
                    @"yt_dlp_ver": [self binaryVersion:@"yt-dlp" flag:@"--version"],
                    @"ffmpeg": @([self resolveBinary:@"ffmpeg"] != nil),
                    @"aria2c": @([self resolveBinary:@"aria2c"] != nil),
                    @"python3": @([self resolveBinary:@"python3"] != nil)
                };
            } else if ([action isEqualToString:@"status"]) {
                resp = @{@"ok": @YES, @"tasks": [self currentQueueSnapshot]};
            } else if ([action isEqualToString:@"poll_events"]) {
                NSInteger since = MPInt(req[@"sinceSeq"]);
                NSMutableArray *evts = [NSMutableArray array];
                NSInteger latestSeq = 0;
                @synchronized (self.eventRing) {
                    latestSeq = self.eventSeq;
                    for (NSDictionary *e in self.eventRing) {
                        if ([e[@"seq"] integerValue] > since) [evts addObject:e];
                    }
                }
                resp = @{@"ok": @YES, @"latestSeq": @(latestSeq), @"events": evts};
            } else if ([action isEqualToString:@"last_event"]) {
                NSDictionary *ev = [NSDictionary dictionaryWithContentsOfFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"last_event.plist"]];
                resp = @{@"ok": @YES, @"event": ev ?: @{}};
            } else if ([action isEqualToString:@"probe"]) {
                resp = [self probeQualitiesForURL:req[@"url"] ?: @"" referer:req[@"referer"] ?: @"" cookies:req[@"cookies"] ?: @"" userAgent:req[@"userAgent"] ?: @""];
            } else if ([action isEqualToString:@"list_files"]) {
                resp = @{@"ok": @YES, @"dir": [MPConfig downloadsDirectory], @"files": [self listDownloadedFiles]};
            } else if ([action isEqualToString:@"delete_file"]) {
                NSString *path = req[@"path"];
                if ([self isAllowedDeletePath:path]) {
                    BOOL removed = [[NSFileManager defaultManager] removeItemAtPath:[path stringByStandardizingPath] error:nil];
                    resp = @{@"ok": @(removed)};
                } else {
                    resp = @{@"ok": @NO, @"error": @"invalid_path"};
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
                    [self.tasks filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *t, NSDictionary *b) {
                        NSString *st = t[@"status"];
                        return [st isEqualToString:@"downloading"] || [st isEqualToString:@"queued"] || [st isEqualToString:@"paused"];
                    }]];
                }
                [self persistQueue];
                notify_post(MP_NOTIFY_QUEUE_UPDATED);
                resp = @{@"ok": @YES};
            } else if ([action isEqualToString:@"update_engines"]) {
                dispatch_async(self.workerPool, ^{ [self installOrUpdateYtDlp]; });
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
                                [self enqueueTask:@{@"url": u, @"referer": req[@"referer"] ?: @"", @"cookies": req[@"cookies"] ?: @"", @"userAgent": req[@"userAgent"] ?: @"", @"playlist": @(asPlaylist), @"mode": req[@"mode"] ?: @([MPConfig defaultOutputMode])}];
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
    }

    NSData *outData = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    if (outData) {
        NSMutableData *wire = [outData mutableCopy];
        [wire appendBytes:"\n" length:1];
        MPWriteAllFD(client, wire);
    }
    close(client);
}

- (void)terminateProcessGroupForTaskID:(NSString *)taskID {
    NSNumber *pidNum = nil;
    @synchronized (self.activePIDs) { pidNum = self.activePIDs[taskID]; }
    if (pidNum && [pidNum intValue] > 0) {
        pid_t pgid = (pid_t)[pidNum intValue];
        kill(-pgid, SIGTERM);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (kill(-pgid, 0) == 0) kill(-pgid, SIGKILL);
        });
    }
}

- (NSDictionary *)pauseTaskWithID:(NSString *)taskID {
    if (!taskID) return @{@"ok": @NO};
    @synchronized (self.tasks) {
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskID]) {
                NSString *st = t[@"status"];
                if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"queued"]) {
                    @synchronized (self.pausedIDs) { [self.pausedIDs addObject:taskID]; }
                    t[@"status"] = @"paused";
                    t[@"stage"] = @"paused";
                    t[@"speed"] = @"0 B/s";
                    [self terminateProcessGroupForTaskID:taskID];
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
                NSString *st = t[@"status"];
                if ([st isEqualToString:@"paused"] || [st isEqualToString:@"failed"] || [st isEqualToString:@"cancelled"]) {
                    @synchronized (self.cancelledIDs) { [self.cancelledIDs removeObject:taskID]; }
                    @synchronized (self.pausedIDs) { [self.pausedIDs removeObject:taskID]; }
                    t[@"status"] = @"queued";
                    t[@"stage"] = @"queued";
                    t[@"errorMessage"] = @"";
                    t[@"drm"] = @NO;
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
                @synchronized (self.pausedIDs) { [self.pausedIDs removeObject:taskID]; }
                [self terminateProcessGroupForTaskID:taskID];
                t[@"status"] = @"cancelled";
                t[@"stage"] = @"cancelled";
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
            if ([t[@"id"] isEqualToString:taskID]) { target = t; break; }
        }
        if (target) {
            NSString *fp = target[@"filePath"];
            if ([self isAllowedDeletePath:fp]) {
                [[NSFileManager defaultManager] removeItemAtPath:[fp stringByStandardizingPath] error:nil];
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
        ![lower hasPrefix:@"rtsp://"] && ![lower hasPrefix:@"mms://"]) return;

    NSMutableDictionary *entry = [task mutableCopy];
    [entry removeObjectForKey:@"token"];
    entry[@"id"] = [[NSUUID UUID] UUIDString];
    entry[@"title"] = MPStr(task[@"title"], url.lastPathComponent ?: @"Media");
    entry[@"directUrl"] = MPStr(task[@"directUrl"], url);
    entry[@"qualityLabel"] = MPStr(task[@"qualityLabel"], @"Max Quality");
    entry[@"status"] = @"queued";
    entry[@"stage"] = @"queued";
    entry[@"progress"] = @(0.0);
    entry[@"speed"] = @"--";
    entry[@"eta"] = @"--";
    entry[@"downloadedSize"] = @"--";
    entry[@"totalSize"] = @"--";
    entry[@"errorMessage"] = @"";
    entry[@"drm"] = @NO;
    entry[@"createdAt"] = @([[NSDate date] timeIntervalSince1970]);
    entry[@"startedAt"] = @(0.0);
    entry[@"finishedAt"] = @(0.0);

    @synchronized (self.tasks) { [self.tasks insertObject:entry atIndex:0]; }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
    [self scheduleNextWorkers];
}

- (NSArray<NSDictionary *> *)currentQueueSnapshot {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    @synchronized (self.tasks) {
        NSMutableArray *copyArr = [NSMutableArray arrayWithCapacity:self.tasks.count];
        for (NSDictionary *d in self.tasks) {
            NSMutableDictionary *safe = [d mutableCopy];
            [safe removeObjectForKey:@"cookies"];
            [safe removeObjectForKey:@"token"];
            NSTimeInterval started = MPDouble(safe[@"startedAt"]);
            NSTimeInterval finished = MPDouble(safe[@"finishedAt"]);
            NSString *st = safe[@"status"] ?: @"";
            NSTimeInterval elapsed = 0;
            if (started > 0) {
                if ([st isEqualToString:@"downloading"]) elapsed = MAX(0.0, now - started);
                else if (finished >= started) elapsed = finished - started;
            }
            safe[@"elapsedSeconds"] = @(elapsed);
            safe[@"elapsedFormatted"] = [MPConfig formatElapsedSeconds:elapsed];
            [copyArr addObject:safe];
        }
        return copyArr;
    }
}

- (void)persistQueue {
    NSData *data = [NSJSONSerialization dataWithJSONObject:[self currentQueueSnapshot] options:NSJSONWritingPrettyPrinted error:nil];
    if (data) [data writeToFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"queue.json"] atomically:YES];
}

- (BOOL)isTaskCancelled:(NSString *)taskID {
    @synchronized (self.cancelledIDs) { return [self.cancelledIDs containsObject:taskID]; }
}

- (BOOL)isTaskPaused:(NSString *)taskID {
    @synchronized (self.pausedIDs) { return [self.pausedIDs containsObject:taskID]; }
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
                    t[@"stage"] = @"starting";
                    t[@"startedAt"] = @([[NSDate date] timeIntervalSince1970]);
                    t[@"finishedAt"] = @(0.0);
                    t[@"speed"] = @"--";
                    t[@"eta"] = @"--";
                    self.runningCount++;
                    break;
                }
            }
        }
        if (!nextTask) break;

        if ([MPConfig isNotificationsEnabled]) {
            [self recordEventType:@"started" taskID:nextTask[@"id"] title:MPStr(nextTask[@"title"], @"Media") status:@"starting" filePath:@"" detail:MPStr(nextTask[@"qualityLabel"], @"") autoPhotos:NO isDRM:NO];
        }
        [self persistQueue];
        notify_post(MP_NOTIFY_QUEUE_UPDATED);

        dispatch_async(self.workerPool, ^{
            NSString *tid = nextTask[@"id"];
            BOOL ok = [self executeDownloadTask:nextTask];
            BOOL wasCancelled = [self isTaskCancelled:tid];
            BOOL wasPaused = [self isTaskPaused:tid];
            @synchronized (self.cancelledIDs) { [self.cancelledIDs removeObject:tid]; }
            @synchronized (self.pausedIDs) { [self.pausedIDs removeObject:tid]; }

            NSString *finalTitle = @"Media", *finalStatus = @"failed", *finalPath = @"", *finalDetail = @"";
            BOOL isDRM = NO, wantAutoPhotos = NO;
            NSTimeInterval elapsed = 0;

            @synchronized (self.tasks) {
                NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                NSTimeInterval started = MPDouble(nextTask[@"startedAt"]);
                elapsed = (started > 0) ? MAX(0.0, now - started) : 0.0;
                nextTask[@"finishedAt"] = @(now);

                if (wasCancelled || [nextTask[@"status"] isEqualToString:@"cancelled"]) {
                    nextTask[@"status"] = @"cancelled";
                    nextTask[@"stage"] = @"cancelled";
                    finalStatus = @"cancelled";
                } else if (wasPaused || [nextTask[@"status"] isEqualToString:@"paused"]) {
                    nextTask[@"status"] = @"paused";
                    nextTask[@"stage"] = @"paused";
                    finalStatus = @"paused";
                } else {
                    nextTask[@"status"] = ok ? @"completed" : @"failed";
                    nextTask[@"stage"] = ok ? @"completed" : @"failed";
                    finalStatus = nextTask[@"status"];
                    if (ok) {
                        nextTask[@"progress"] = @(100.0);
                        nextTask[@"eta"] = @"00:00";
                        nextTask[@"speed"] = @"";
                        MPOutputMode m = nextTask[@"mode"] ? [nextTask[@"mode"] integerValue] : [MPConfig defaultOutputMode];
                        wantAutoPhotos = (m == MPOutputModePhotosMP4 && [MPConfig autoSaveToPhotos]);
                    }
                }
                [nextTask removeObjectForKey:@"cookies"];
                finalTitle = MPStr(nextTask[@"title"], @"Media");
                finalPath = MPStr(nextTask[@"filePath"], @"");
                isDRM = [nextTask[@"drm"] boolValue];
                finalDetail = ok ? [MPConfig formatElapsedSeconds:elapsed] : MPStr(nextTask[@"errorMessage"], @"");
                if (self.runningCount > 0) self.runningCount--;
            }

            if (![finalStatus isEqualToString:@"cancelled"] && ![finalStatus isEqualToString:@"paused"] && [MPConfig isNotificationsEnabled]) {
                [self recordEventType:(isDRM ? @"drm" : @"done") taskID:tid title:finalTitle status:finalStatus filePath:finalPath detail:finalDetail autoPhotos:wantAutoPhotos isDRM:isDRM];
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
            @synchronized (self.tasks) { task[@"filePath"] = fp; task[@"title"] = fp.lastPathComponent; }
        }
        return;
    }
    if ([line containsString:@"[Merger]"] || [line containsString:@"[Fixup"] || [line containsString:@"[ExtractAudio]"] || [line containsString:@"[VideoRemuxer]"]) {
        @synchronized (self.tasks) { task[@"stage"] = @"merging"; task[@"progress"] = @(99.0); }
        return;
    }
    if ([line hasPrefix:@"MPPROG|"]) {
        NSArray *parts = [line componentsSeparatedByString:@"|"];
        if (parts.count >= 6) {
            NSString *pctStr = [[parts[1] stringByReplacingOccurrencesOfString:@"%" withString:@""] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *spdStr = [parts[2] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *etaStr = [parts[3] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *dlStr  = [parts[4] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *totStr = [parts[5] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            double pct = [pctStr doubleValue];
            @synchronized (self.tasks) {
                task[@"stage"] = @"downloading";
                if (pct >= 0.0 && pct <= 100.0) task[@"progress"] = @(pct);
                if (spdStr.length > 0 && ![spdStr isEqualToString:@"NA"] && ![spdStr isEqualToString:@"Unknown B/s"]) task[@"speed"] = spdStr;
                if (etaStr.length > 0 && ![etaStr isEqualToString:@"NA"] && ![etaStr isEqualToString:@"Unknown"]) task[@"eta"] = etaStr;
                if (dlStr.length > 0 && ![dlStr isEqualToString:@"NA"]) task[@"downloadedSize"] = dlStr;
                if (totStr.length > 0 && ![totStr isEqualToString:@"NA"]) task[@"totalSize"] = totStr;
            }
        }
        return;
    }
    if ([line containsString:@"DL:"] && [line containsString:@"%)"]) {
        NSRegularExpression *szRe = [NSRegularExpression regularExpressionWithPattern:@"([0-9.]+[A-Za-z]+)/([0-9.]+[A-Za-z]+)\\(([0-9]+)%\\)" options:0 error:nil];
        NSTextCheckingResult *sm = [szRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        NSRegularExpression *pctRe = [NSRegularExpression regularExpressionWithPattern:@"\\(([0-9]+)%\\)" options:0 error:nil];
        NSTextCheckingResult *pm = [pctRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        NSRegularExpression *dlRe = [NSRegularExpression regularExpressionWithPattern:@"DL:([^\\s\\]]+)" options:0 error:nil];
        NSTextCheckingResult *dm = [dlRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        NSRegularExpression *etaRe = [NSRegularExpression regularExpressionWithPattern:@"ETA:([^\\s\\]]+)" options:0 error:nil];
        NSTextCheckingResult *em = [etaRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        @synchronized (self.tasks) {
            task[@"stage"] = @"downloading";
            if (sm && sm.numberOfRanges >= 4) {
                task[@"downloadedSize"] = [line substringWithRange:[sm rangeAtIndex:1]];
                task[@"totalSize"] = [line substringWithRange:[sm rangeAtIndex:2]];
                task[@"progress"] = @([[line substringWithRange:[sm rangeAtIndex:3]] doubleValue]);
            } else if (pm) {
                task[@"progress"] = @([[line substringWithRange:[pm rangeAtIndex:1]] doubleValue]);
            }
            if (dm) task[@"speed"] = [NSString stringWithFormat:@"%@/s", [line substringWithRange:[dm rangeAtIndex:1]]];
            if (em) task[@"eta"] = [line substringWithRange:[em rangeAtIndex:1]];
        }
        return;
    }
    if ([line containsString:@"Download complete:"]) {
        NSRange r = [line rangeOfString:@"Download complete:"];
        NSString *fp = [[line substringFromIndex:NSMaxRange(r)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (fp.length > 0) {
            @synchronized (self.tasks) { task[@"filePath"] = fp; task[@"title"] = fp.lastPathComponent; }
        }
        return;
    }
    if ([line containsString:@"time="] && [line containsString:@"size="]) {
        NSRegularExpression *szRe = [NSRegularExpression regularExpressionWithPattern:@"size=\\s*([0-9.]+[A-Za-z]+)" options:0 error:nil];
        NSTextCheckingResult *sm = [szRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        NSRegularExpression *spRe = [NSRegularExpression regularExpressionWithPattern:@"speed=\\s*([^\\s]+)" options:0 error:nil];
        NSTextCheckingResult *spm = [spRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        @synchronized (self.tasks) {
            task[@"stage"] = @"downloading";
            if (sm) task[@"downloadedSize"] = [line substringWithRange:[sm rangeAtIndex:1]];
            if (spm) task[@"speed"] = [line substringWithRange:[spm rangeAtIndex:1]];
        }
    }
}

- (NSString *)ensurePhotosCompatibleMP4:(NSString *)filePath ffmpeg:(NSString *)ffmpeg task:(NSMutableDictionary *)task {
    if (!filePath || filePath.length == 0 || !ffmpeg || ![[NSFileManager defaultManager] fileExistsAtPath:filePath]) return filePath;
    NSString *ffprobe = [self resolveBinary:@"ffprobe"];
    BOOL needsTranscode = NO;
    NSString *ext = [[filePath pathExtension] lowercaseString];
    if (![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"mov"]) needsTranscode = YES;
    if (ffprobe) {
        NSDictionary *pr = [self captureCommandSplit:ffprobe args:@[@"-v", @"error", @"-select_streams", @"v:0", @"-show_entries", @"stream=codec_name", @"-of", @"default=noprint_wrappers=1:nokey=1", filePath] env:nil];
        NSString *codec = [[pr[@"stdout"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        if (codec.length > 0 && ![codec isEqualToString:@"h264"] && ![codec isEqualToString:@"hevc"]) needsTranscode = YES;
    }
    if (!needsTranscode) return filePath;

    @synchronized (self.tasks) { task[@"stage"] = @"merging"; task[@"progress"] = @(99.0); }
    NSString *outPath = [NSString stringWithFormat:@"%@_photos.mp4", [filePath stringByDeletingPathExtension]];
    NSArray *hwArgs = @[@"-y", @"-i", filePath, @"-c:v", @"h264_videotoolbox", @"-b:v", @"12M", @"-pix_fmt", @"yuv420p", @"-c:a", @"aac", @"-b:a", @"192k", @"-movflags", @"+faststart", outPath];
    int code = [self runCommandStreaming:ffmpeg args:hwArgs env:nil taskID:task[@"id"] stdoutBlock:nil stderrBlock:nil];
    if (code != 0) {
        NSArray *swArgs = @[@"-y", @"-i", filePath, @"-c:v", @"libx264", @"-preset", @"veryfast", @"-crf", @"20", @"-pix_fmt", @"yuv420p", @"-c:a", @"aac", @"-b:a", @"192k", @"-movflags", @"+faststart", outPath];
        code = [self runCommandStreaming:ffmpeg args:swArgs env:nil taskID:task[@"id"] stdoutBlock:nil stderrBlock:nil];
    }
    if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:outPath]) {
        [[NSFileManager defaultManager] removeItemAtPath:filePath error:nil];
        @synchronized (self.tasks) { task[@"filePath"] = outPath; task[@"title"] = outPath.lastPathComponent; }
        return outPath;
    }
    return filePath;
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
    __block BOOL detectedDRM = NO;
    NSMutableString *lastErr = [NSMutableString string];
    BOOL turbo = [MPConfig isTurboMaxSpeedEnabled];
    NSInteger threads = [MPConfig threadCount];
    NSInteger frags = [MPConfig concurrentFragments];
    NSString *lower = [url lowercaseString];

    if (ytdlp && ![self isTaskCancelled:tid] && ![self isTaskPaused:tid]) {
        for (NSInteger attempt = 0; attempt < 2; attempt++) {
            if ([self isTaskCancelled:tid] || [self isTaskPaused:tid] || detectedDRM) break;
            if (attempt == 1 && ![MPConfig isCompatRetryEnabled]) break;

            NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:
                @"--newline", @"--continue", @"--no-mtime", @"--restrict-filenames",
                (wantPlaylist ? @"--yes-playlist" : @"--no-playlist"),
                @"--concurrent-fragments", [NSString stringWithFormat:@"%ld", (long)frags],
                @"--buffer-size", turbo ? @"64K" : @"16K",
                @"--progress-template", @"download:MPPROG|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(progress._downloaded_bytes_str)s|%(progress._total_bytes_estimate_str)s",
                @"--print", @"after_move:MPFILE:%(filepath)s",
                @"--user-agent", userAgent, nil];

            if (turbo) [args addObjectsFromArray:@[@"--http-chunk-size", @"10M"]];
            if (attempt == 1) [args addObject:@"--force-ipv4"];
            if ([MPConfig isCompatRetryEnabled] || turbo) {
                [args addObjectsFromArray:@[@"--retries", @"8", @"--fragment-retries", @"8", @"--retry-sleep", @"2"]];
                if (origin.length > 0) [args addObjectsFromArray:@[@"--add-header", [NSString stringWithFormat:@"Origin:%@", origin]]];
                [args addObjectsFromArray:@[@"--add-header", @"Accept-Language:ar,en-US;q=0.9,en;q=0.8"]];
            }
            if (referer.length > 0) [args addObjectsFromArray:@[@"--referer", referer]];
            if (tempCookiePath) [args addObjectsFromArray:@[@"--cookies", tempCookiePath]];
            if ([MPConfig isSpeedPulseProxyEnabled]) [args addObjectsFromArray:@[@"--proxy", [MPConfig proxyAddress]]];
            if (ffmpeg) [args addObjectsFromArray:@[@"--ffmpeg-location", ffmpeg]];

            BOOL isSegmented = [lower containsString:@".m3u8"] || [lower containsString:@".mpd"];
            if (attempt == 0 && aria2c && [MPConfig isMultiThreadEnabled] && !isSegmented) {
                NSString *ariaArgs = turbo
                    ? [NSString stringWithFormat:@"-x %ld -s %ld -k 1M --min-split-size=1M --max-connection-per-server=%ld --enable-http-pipelining=true --file-allocation=none --summary-interval=1 --max-tries=8 --retry-wait=2", (long)threads, (long)threads, (long)threads]
                    : [NSString stringWithFormat:@"-x %ld -s %ld -k 1M --file-allocation=none --summary-interval=1", (long)threads, (long)threads];
                [args addObjectsFromArray:@[@"--downloader", aria2c, @"--downloader-args", [NSString stringWithFormat:@"aria2c:%@", ariaArgs]]];
            }

            if (mode == MPOutputModeAudioOnly) {
                [args addObjectsFromArray:@[@"-f", @"bestaudio/best", @"-S", @"abr,acodec", @"-x", @"--audio-format", [MPConfig preferredAudioFormat], @"--audio-quality", @"0", @"--embed-thumbnail", @"--add-metadata"]];
            } else if (mode == MPOutputModePhotosMP4) {
                NSString *fmt = formatId.length > 0 ? formatId : @"bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=hev1]+bestaudio[acodec^=mp4a]/bestvideo+bestaudio/best";
                [args addObjectsFromArray:@[@"-f", fmt, @"-S", @"res,fps,vcodec:h264,acodec:m4a", @"--merge-output-format", @"mp4", @"--remux-video", @"mp4", @"--embed-metadata"]];
                if ([MPConfig isAutoSubtitleEnabled]) {
                    [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", [MPConfig preferredSubtitleLang], @"--sub-format", @"srt/vtt/ttml/best", @"--embed-subs"]];
                }
            } else {
                NSString *fmt = formatId.length > 0 ? formatId : @"bv*+ba/b";
                [args addObjectsFromArray:@[@"-f", fmt, @"-S", @"res,fps,hdr:12,br,acodec,abr", @"--embed-metadata", @"--embed-chapters"]];
                NSString *container = [MPConfig preferredContainer];
                if (![container isEqualToString:@"auto"]) [args addObjectsFromArray:@[@"--merge-output-format", container]];
                if ([MPConfig isAutoSubtitleEnabled]) {
                    [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", [MPConfig preferredSubtitleLang], @"--sub-format", @"ass/srt/vtt/ttml/best", @"--embed-subs"]];
                }
            }

            [args addObjectsFromArray:@[@"-o", outputTemplate, url]];
            __weak typeof(self) weakSelf = self;
            int code = [self runCommandStreaming:ytdlp args:args env:env taskID:tid stdoutBlock:^(NSString *line) {
                [weakSelf parseProgressLine:line intoTask:task];
            } stderrBlock:^(NSString *line) {
                [weakSelf parseProgressLine:line intoTask:task];
                if (MPTextIndicatesDRM(line)) detectedDRM = YES;
                if ([line containsString:@"ERROR:"] || [line containsString:@"HTTP Error"]) {
                    @synchronized (lastErr) { [lastErr setString:line]; }
                }
            }];

            if (code == 0 && ![self isTaskCancelled:tid] && ![self isTaskPaused:tid]) {
                if (mode == MPOutputModePhotosMP4) {
                    NSString *fp = nil;
                    @synchronized (self.tasks) { fp = task[@"filePath"]; }
                    if (fp.length > 0) [self ensurePhotosCompatibleMP4:fp ffmpeg:ffmpeg task:task];
                }
                result = YES;
                break;
            }
        }
    }

    if (!result && !detectedDRM && ffmpeg && ![self isTaskCancelled:tid] && ![self isTaskPaused:tid] &&
        ([lower containsString:@".m3u8"] || [lower containsString:@".mpd"] || [lower containsString:@".ts"] ||
         [lower hasPrefix:@"rtmp://"] || [lower hasPrefix:@"rtmps://"] || [lower hasPrefix:@"rtsp://"] ||
         [lower hasPrefix:@"mms://"] || [lower containsString:@".flv"] || [lower containsString:@".rmvb"])) {
        NSString *stamp = [NSString stringWithFormat:@"MediaPulse_%.0f", [[NSDate date] timeIntervalSince1970]];
        NSString *ext = (mode == MPOutputModePhotosMP4) ? @"mp4" : @"mkv";
        NSString *outFile = [dlDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", stamp, ext]];
        NSMutableArray *ffArgs = [NSMutableArray arrayWithObjects:@"-y", @"-reconnect", @"1", @"-reconnect_streamed", @"1", @"-reconnect_delay_max", @"5", @"-user_agent", userAgent, nil];
        NSMutableString *hdrs = [NSMutableString string];
        if (referer.length > 0) [hdrs appendFormat:@"Referer: %@\r\n", referer];
        if (origin.length > 0) [hdrs appendFormat:@"Origin: %@\r\n", origin];
        NSString *ckHdr = MPCookieHeaderFromNetscape(cookiesStr, url);
        if (ckHdr.length > 0) [hdrs appendFormat:@"Cookie: %@\r\n", ckHdr];
        if (hdrs.length > 0) [ffArgs addObjectsFromArray:@[@"-headers", hdrs]];
        [ffArgs addObjectsFromArray:@[@"-i", url, @"-c", @"copy"]];
        if ([ext isEqualToString:@"mp4"]) [ffArgs addObjectsFromArray:@[@"-movflags", @"+faststart"]];
        [ffArgs addObject:outFile];
        __weak typeof(self) weakSelf = self;
        int code = [self runCommandStreaming:ffmpeg args:ffArgs env:env taskID:tid stdoutBlock:nil stderrBlock:^(NSString *line) {
            [weakSelf parseProgressLine:line intoTask:task];
            if (MPTextIndicatesDRM(line)) detectedDRM = YES;
            if ([line containsString:@"Error"] || [line containsString:@"Invalid"] || [line containsString:@"403"]) {
                @synchronized (lastErr) { [lastErr setString:line]; }
            }
        }];
        if (code == 0 && ![self isTaskCancelled:tid] && ![self isTaskPaused:tid]) {
            @synchronized (self.tasks) { task[@"filePath"] = outFile; task[@"title"] = outFile.lastPathComponent; }
            if (mode == MPOutputModePhotosMP4) [self ensurePhotosCompatibleMP4:outFile ffmpeg:ffmpeg task:task];
            result = YES;
        }
    }

    if (!result && !detectedDRM && aria2c && ![self isTaskCancelled:tid] && ![self isTaskPaused:tid] && ([lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"])) {
        NSString *tStr = [NSString stringWithFormat:@"%ld", (long)threads];
        NSMutableArray *aArgs = [NSMutableArray arrayWithObjects:
            @"-c", @"-x", tStr, @"-s", tStr, @"-k", @"1M",
            @"--min-split-size=1M",
            [NSString stringWithFormat:@"--max-connection-per-server=%ld", (long)threads],
            @"--enable-http-pipelining=true",
            @"--file-allocation=none",
            @"--max-tries=8", @"--retry-wait=2", @"--summary-interval=1",
            @"-d", dlDir, @"-U", userAgent, nil];
        if (referer.length > 0) [aArgs addObjectsFromArray:@[@"--referer", referer]];
        if (origin.length > 0 && [MPConfig isCompatRetryEnabled]) [aArgs addObjectsFromArray:@[@"--header", [NSString stringWithFormat:@"Origin: %@", origin]]];
        if (tempCookiePath) [aArgs addObjectsFromArray:@[@"--load-cookies", tempCookiePath]];
        [aArgs addObject:url];
        __weak typeof(self) weakSelf = self;
        int code = [self runCommandStreaming:aria2c args:aArgs env:env taskID:tid stdoutBlock:^(NSString *line) {
            [weakSelf parseProgressLine:line intoTask:task];
        } stderrBlock:^(NSString *line) {
            [weakSelf parseProgressLine:line intoTask:task];
            if ([line containsString:@"ERROR"] || [line containsString:@"errorCode"]) {
                @synchronized (lastErr) { [lastErr setString:line]; }
            }
        }];
        result = (code == 0 && ![self isTaskCancelled:tid] && ![self isTaskPaused:tid]);
    }

    if (tempCookiePath) [[NSFileManager defaultManager] removeItemAtPath:tempCookiePath error:nil];

    if (!result) {
        @synchronized (self.tasks) {
            if (detectedDRM) {
                task[@"drm"] = @YES;
                task[@"errorMessage"] = [MPConfig localized:@"DRM_MSG"];
            } else if (!ytdlp && !ffmpeg && !aria2c) {
                task[@"errorMessage"] = @"yt-dlp / ffmpeg / aria2c missing — tap Install/Update in Settings";
            } else if (lastErr.length > 0) {
                NSString *clean = [lastErr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (clean.length > 140) clean = [clean substringToIndex:140];
                task[@"errorMessage"] = clean;
            }
        }
    }
    return result;
}

@end
