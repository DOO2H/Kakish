#import "MPDaemonEngine.h"
#import "MPSharedConfig.h"
#import <sys/socket.h>
#import <sys/wait.h>
#import <sys/stat.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <spawn.h>
#import <signal.h>
#import <errno.h>
#import <notify.h>

extern char **environ;

@interface MPDaemonEngine ()
@property (nonatomic, strong) dispatch_queue_t ipcQueue;
@property (nonatomic, strong) dispatch_queue_t downloadQueue;
@property (nonatomic, strong) dispatch_queue_t controlQueue;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *tasks;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *activePids;
@property (nonatomic, strong) NSMutableSet<NSString *> *cancelledIds;
@property (nonatomic, assign) int serverFD;
@property (nonatomic, assign) NSInteger activeWorkers;
@property (nonatomic, assign) BOOL isInstallingYtdlp;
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
        _ipcQueue = dispatch_queue_create("com.mediapulse.pro.ipc", DISPATCH_QUEUE_CONCURRENT);
        _downloadQueue = dispatch_queue_create("com.mediapulse.pro.download", DISPATCH_QUEUE_CONCURRENT);
        _controlQueue = dispatch_queue_create("com.mediapulse.pro.control", DISPATCH_QUEUE_SERIAL);
        _tasks = [NSMutableArray array];
        _activePids = [NSMutableDictionary dictionary];
        _cancelledIds = [NSMutableSet set];
        _serverFD = -1;
        _activeWorkers = 0;
        [self ensureDirectories];
        [self loadPersistedQueue];
    }
    return self;
}

- (void)ensureDirectories {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *dirs = @[MP_QUEUE_DIR, MP_DOWNLOADS_DIR, MP_TMP_DIR, @"/var/jb/usr/local/bin"];
    for (NSString *dir in dirs) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
}

- (void)loadPersistedQueue {
    NSString *qFile = [MP_QUEUE_DIR stringByAppendingPathComponent:@"queue.json"];
    NSData *data = [NSData dataWithContentsOfFile:qFile];
    if (!data) return;
    id arr = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    if ([arr isKindOfClass:[NSArray class]]) {
        @synchronized (self.tasks) {
            for (id item in arr) {
                if ([item isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *m = [item mutableCopy];
                    NSString *st = m[@"status"];
                    // Recover interrupted tasks cleanly on daemon restart
                    if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"merging"] || [st isEqualToString:@"probing"] || [st isEqualToString:@"paused"]) {
                        m[@"status"] = @"queued";
                        m[@"speed"] = @"";
                        m[@"eta"] = @"";
                    }
                    [self.tasks addObject:m];
                }
            }
            if (self.tasks.count > 60) {
                NSRange trim = NSMakeRange(0, self.tasks.count - 60);
                [self.tasks removeObjectsInRange:trim];
            }
        }
    }
}

- (NSString *)resolveBinary:(NSString *)name {
    NSArray *candidates = @[
        [NSString stringWithFormat:@"/var/jb/usr/local/bin/%@", name],
        [NSString stringWithFormat:@"/var/jb/usr/bin/%@", name],
        [NSString stringWithFormat:@"/var/jb/bin/%@", name],
        [NSString stringWithFormat:@"/usr/local/bin/%@", name],
        [NSString stringWithFormat:@"/usr/bin/%@", name],
        [NSString stringWithFormat:@"/bin/%@", name]
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) {
            return path;
        }
    }
    return nil;
}

- (NSString *)resolveCACertFile {
    NSArray *candidates = @[
        @"/var/jb/etc/ssl/certs/cacert.pem",
        @"/var/jb/etc/ssl/cert.pem",
        @"/var/jb/usr/share/curl/curl-ca-bundle.crt",
        @"/etc/ssl/cert.pem"
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm isReadableFileAtPath:path]) {
            return path;
        }
    }
    return nil;
}

- (NSMutableDictionary *)buildBaseEnvironment:(NSDictionary *)extraEnv {
    NSMutableDictionary *env = [NSMutableDictionary dictionaryWithDictionary:[[NSProcessInfo processInfo] environment]];
    env[@"PATH"] = @"/var/jb/usr/local/bin:/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/usr/local/bin:/usr/bin:/bin";
    env[@"HOME"] = @"/var/mobile";
    env[@"TMPDIR"] = MP_TMP_DIR;
    env[@"LANG"] = @"en_US.UTF-8";
    env[@"LC_ALL"] = @"en_US.UTF-8";
    env[@"PYTHONIOENCODING"] = @"utf-8";
    env[@"PYTHONUNBUFFERED"] = @"1";
    NSString *ca = [self resolveCACertFile];
    if (ca) {
        env[@"SSL_CERT_FILE"] = ca;
        env[@"REQUESTS_CA_BUNDLE"] = ca;
        env[@"CURL_CA_BUNDLE"] = ca;
    }
    if ([MPConfig isSpeedPulseProxyEnabled]) {
        NSString *proxy = [MPConfig proxyAddress];
        env[@"HTTP_PROXY"] = proxy;
        env[@"HTTPS_PROXY"] = proxy;
        env[@"ALL_PROXY"] = proxy;
    }
    if (extraEnv) {
        [env addEntriesFromDictionary:extraEnv];
    }
    return env;
}

#pragma mark - Process Group Streaming Execution

- (int)runStreamingCommand:(NSString *)binPath
                      args:(NSArray<NSString *> *)args
                       env:(NSDictionary *)extraEnv
                    taskId:(NSString * _Nullable)taskId
             outputCapture:(NSMutableString * _Nullable)capturedOut
               lineHandler:(void (^ _Nullable)(NSString *line))lineHandler {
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

    NSMutableDictionary *mergedEnv = [self buildBaseEnvironment:extraEnv];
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

    // Put child in its own process group so Pause(SIGSTOP)/Resume(SIGCONT)/Cancel(SIGTERM) control entire tree
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = 0;
    int spawnRes = posix_spawn(&pid, [binPath UTF8String], &actions, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(pipeFDs[1]);

    for (NSUInteger i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    for (NSUInteger i = 0; i < envIdx; i++) free(envp[i]);
    free(envp);

    if (spawnRes != 0) {
        close(pipeFDs[0]);
        return -1;
    }

    if (taskId) {
        @synchronized (self.activePids) {
            self.activePids[taskId] = @(pid);
        }
    }

    // Stream lines from child stdout/stderr in real time
    NSMutableData *lineBuf = [NSMutableData dataWithCapacity:4096];
    char readBuf[2048];
    ssize_t n;
    while ((n = read(pipeFDs[0], readBuf, sizeof(readBuf))) > 0) {
        for (ssize_t i = 0; i < n; i++) {
            char c = readBuf[i];
            if (c == '\n' || c == '\r') {
                if (lineBuf.length > 0) {
                    NSString *line = [[NSString alloc] initWithData:lineBuf encoding:NSUTF8StringEncoding];
                    if (!line) {
                        line = [[NSString alloc] initWithData:lineBuf encoding:NSISOLatin1StringEncoding];
                    }
                    if (line) {
                        if (capturedOut && capturedOut.length < 262144) {
                            [capturedOut appendString:line];
                            [capturedOut appendString:@"\n"];
                        }
                        if (lineHandler) {
                            lineHandler(line);
                        }
                    }
                    [lineBuf setLength:0];
                }
            } else {
                if (lineBuf.length < 32768) {
                    [lineBuf appendBytes:&c length:1];
                }
            }
        }
    }
    if (lineBuf.length > 0) {
        NSString *line = [[NSString alloc] initWithData:lineBuf encoding:NSUTF8StringEncoding];
        if (line) {
            if (capturedOut && capturedOut.length < 262144) {
                [capturedOut appendString:line];
                [capturedOut appendString:@"\n"];
            }
            if (lineHandler) lineHandler(line);
        }
    }
    close(pipeFDs[0]);

    int status = -1;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            status = -1;
            break;
        }
    }

    if (taskId) {
        @synchronized (self.activePids) {
            [self.activePids removeObjectForKey:taskId];
        }
    }

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}

#pragma mark - Auto yt-dlp Installer

- (BOOL)ensureYtDlpInstalled {
    if ([self resolveBinary:@"yt-dlp"] != nil) return YES;
    @synchronized (self) {
        if (self.isInstallingYtdlp) return NO;
        self.isInstallingYtdlp = YES;
    }

    NSString *dest = @"/var/jb/usr/local/bin/yt-dlp";
    NSString *curl = [self resolveBinary:@"curl"];
    NSString *python3 = [self resolveBinary:@"python3"];
    int code = -1;

    if (curl) {
        code = [self runStreamingCommand:curl
                                    args:@[@"-fSL", @"--connect-timeout", @"10", @"--max-time", @"90",
                                           @"https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp",
                                           @"-o", dest]
                                     env:nil
                                  taskId:nil
                           outputCapture:nil
                             lineHandler:nil];
    } else if (python3) {
        NSString *py = @"import urllib.request; urllib.request.urlretrieve('https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp', '/var/jb/usr/local/bin/yt-dlp')";
        code = [self runStreamingCommand:python3 args:@[@"-c", py] env:nil taskId:nil outputCapture:nil lineHandler:nil];
    }

    if (code == 0) {
        chmod([dest UTF8String], 0755);
    }

    @synchronized (self) {
        self.isInstallingYtdlp = NO;
    }
    return ([self resolveBinary:@"yt-dlp"] != nil);
}

#pragma mark - Local Control Server (Multi-Threaded, Non-Blocking)

- (void)start {
    [self startLocalControlServer];
    [self scheduleNextTasksIfNeeded];
    // Pre-ensure yt-dlp in background on boot if missing
    dispatch_async(self.ipcQueue, ^{
        if (![self resolveBinary:@"yt-dlp"]) {
            [self ensureYtDlpInstalled];
        }
    });
}

- (void)startLocalControlServer {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int retries = 0;
        while (retries < 15) {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            if (fd < 0) {
                sleep(1);
                retries++;
                continue;
            }

            int yes = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_REUSEPORT
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof(yes));
#endif

            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_addr.s_addr = inet_addr("127.0.0.1");
            addr.sin_port = htons(MP_IPC_PORT);

            if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
                close(fd);
                sleep(1);
                retries++;
                continue;
            }

            if (listen(fd, 32) < 0) {
                close(fd);
                sleep(1);
                retries++;
                continue;
            }

            self.serverFD = fd;
            NSLog(@"[MediaPulse] IPC server listening on 127.0.0.1:%d", MP_IPC_PORT);

            while (1) {
                int client = accept(fd, NULL, NULL);
                if (client < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                // Handle every client concurrently so slow probes never block status/ping
                dispatch_async(self.ipcQueue, ^{
                    [self handleClientSocket:client];
                });
            }
            close(fd);
            self.serverFD = -1;
            sleep(1);
        }
        // Let launchd cleanly respawn if port stayed permanently broken
        exit(1);
    });
}

static void MPSocketWriteAll(int fd, const uint8_t *bytes, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, bytes + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (n == 0) return;
        sent += (size_t)n;
    }
}

- (void)handleClientSocket:(int)client {
#ifdef SO_NOSIGPIPE
    int noSig = 1;
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSig, sizeof(noSig));
#endif
    struct timeval tv;
    tv.tv_sec = 4;
    tv.tv_usec = 0;
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    NSMutableData *buf = [NSMutableData dataWithCapacity:4096];
    char chunk[4096];
    ssize_t n;
    while (buf.length < 512 * 1024 && (n = read(client, chunk, sizeof(chunk))) > 0) {
        [buf appendBytes:chunk length:(size_t)n];
        if (memchr(chunk, '\n', (size_t)n) != NULL) break;
    }

    NSDictionary *req = [NSJSONSerialization JSONObjectWithData:buf options:0 error:nil];
    NSDictionary *resp = @{@"ok": @NO, @"error": @"invalid_json"};

    if ([req isKindOfClass:[NSDictionary class]]) {
        NSString *action = req[@"action"] ?: @"enqueue";

        if ([action isEqualToString:@"ping"]) {
            NSInteger queuedCnt = 0;
            NSInteger activeCnt = 0;
            @synchronized (self.tasks) {
                for (NSDictionary *t in self.tasks) {
                    NSString *st = t[@"status"];
                    if ([st isEqualToString:@"queued"]) queuedCnt++;
                    else if ([st isEqualToString:@"downloading"] || [st isEqualToString:@"merging"]) activeCnt++;
                }
            }
            resp = @{
                @"ok": @YES,
                @"daemon": @"mediapulsed",
                @"version": @"2.0.0",
                @"enabled": @([MPConfig isBackgroundDaemonEnabled]),
                @"yt_dlp": @([self resolveBinary:@"yt-dlp"] != nil),
                @"ffmpeg": @([self resolveBinary:@"ffmpeg"] != nil),
                @"aria2c": @([self resolveBinary:@"aria2c"] != nil),
                @"n_m3u8dl_re": @([self resolveBinary:@"N_m3u8DL-RE"] != nil),
                @"active": @(activeCnt),
                @"queued": @(queuedCnt),
                @"downloadsDir": MP_DOWNLOADS_DIR
            };
        } else if ([action isEqualToString:@"status"]) {
            resp = @{@"ok": @YES, @"tasks": [self currentQueueSnapshot]};
        } else if ([action isEqualToString:@"probe"]) {
            resp = [self probeMediaRequest:req];
        } else if ([action isEqualToString:@"enqueue"]) {
            if (![MPConfig isBackgroundDaemonEnabled]) {
                resp = @{@"ok": @NO, @"error": @"daemon_disabled"};
            } else {
                resp = [self enqueueTask:req];
            }
        } else if ([action isEqualToString:@"pause"]) {
            resp = [self controlTask:req[@"id"] command:@"pause"];
        } else if ([action isEqualToString:@"resume"]) {
            resp = [self controlTask:req[@"id"] command:@"resume"];
        } else if ([action isEqualToString:@"cancel"]) {
            resp = [self controlTask:req[@"id"] command:@"cancel"];
        } else if ([action isEqualToString:@"retry"]) {
            resp = [self retryTask:req[@"id"]];
        } else if ([action isEqualToString:@"remove"]) {
            resp = [self removeTask:req[@"id"]];
        } else if ([action isEqualToString:@"clear_finished"]) {
            [self clearFinishedTasks];
            resp = @{@"ok": @YES};
        } else if ([action isEqualToString:@"install_ytdlp"] || [action isEqualToString:@"update_engines"]) {
            dispatch_async(self.ipcQueue, ^{
                NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
                if (ytdlp) {
                    [self runStreamingCommand:ytdlp args:@[@"-U"] env:nil taskId:nil outputCapture:nil lineHandler:nil];
                } else {
                    [self ensureYtDlpInstalled];
                }
            });
            resp = @{@"ok": @YES, @"message": @"update_started"};
        }
    }

    NSData *outData = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    if (outData) {
        MPSocketWriteAll(client, (const uint8_t *)outData.bytes, outData.length);
        const uint8_t nl = '\n';
        MPSocketWriteAll(client, &nl, 1);
    }
    close(client);
}

#pragma mark - DRM Pre-Check & Quality Probe

- (NSDictionary *)checkManifestDRM:(NSString *)url headers:(NSDictionary *)headers {
    NSString *lower = [url lowercaseString];
    if (![lower containsString:@".m3u8"] && ![lower containsString:@".mpd"]) {
        return @{@"isDRM": @NO};
    }

    NSURL *nsUrl = [NSURL URLWithString:url];
    if (!nsUrl) return @{@"isDRM": @NO};

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsUrl
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:4.0];
    for (NSString *k in headers) {
        if ([headers[k] length] > 0) {
            [req setValue:headers[k] forHTTPHeaderField:k];
        }
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *body = nil;
    NSURLSessionDataTask *dt = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data.length > 0 && data.length < 1024 * 1024) {
            body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }
        dispatch_semaphore_signal(sem);
    }];
    [dt resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)));

    if (!body) return @{@"isDRM": @NO};

    NSString *upper = [body uppercaseString];
    if ([upper containsString:@"COM.APPLE.STREAMINGKEYDELIVERY"] ||
        [upper containsString:@"SKD://"] ||
        ([upper containsString:@"SAMPLE-AES"] && ![upper containsString:@"METHOD=AES-128"])) {
        return @{@"isDRM": @YES, @"reason": @"FairPlay / SAMPLE-AES DRM"};
    }
    if ([upper containsString:@"EDEF8BA9-79D6-4ACE-A3C8-27DCD51D21ED"] ||
        [upper containsString:@"9A04F079-9840-4286-AB92-E65BE0885F95"] ||
        [upper containsString:@"WIDEVINE"] ||
        [upper containsString:@"PLAYREADY"]) {
        return @{@"isDRM": @YES, @"reason": @"Widevine / PlayReady DASH DRM"};
    }
    return @{@"isDRM": @NO};
}

- (NSString *)writeTempCookiesFile:(NSString *)cookiesText taskId:(NSString *)taskId {
    if (![cookiesText isKindOfClass:[NSString class]] || cookiesText.length == 0) return nil;
    NSString *path = [MP_TMP_DIR stringByAppendingPathComponent:[NSString stringWithFormat:@"mp_cookies_%@.txt", taskId ?: [[NSUUID UUID] UUIDString]]];
    NSMutableString *content = [NSMutableString stringWithString:@"# Netscape HTTP Cookie File\n"];
    [content appendString:cookiesText];
    if ([content writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        chmod([path UTF8String], 0600);
        return path;
    }
    return nil;
}

- (NSString *)cookieHeaderFromNetscape:(NSString *)cookiesText {
    if (![cookiesText isKindOfClass:[NSString class]] || cookiesText.length == 0) return @"";
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *line in [cookiesText componentsSeparatedByString:@"\n"]) {
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSArray *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count >= 7) {
            NSString *name = cols[5];
            NSString *val = cols[6];
            if (name.length > 0) {
                [pairs addObject:[NSString stringWithFormat:@"%@=%@", name, val]];
            }
        }
    }
    return [pairs componentsJoinedByString:@"; "];
}

- (NSDictionary *)probeMediaRequest:(NSDictionary *)req {
    NSString *url = req[@"url"];
    if (![url isKindOfClass:[NSString class]] || url.length < 8) {
        return @{@"ok": @NO, @"error": @"invalid_url"};
    }

    NSString *ua = req[@"userAgent"] ?: @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
    NSString *referer = req[@"referer"] ?: @"";
    NSString *cookieHdr = [self cookieHeaderFromNetscape:req[@"cookies"]];

    NSMutableDictionary *hdrs = [NSMutableDictionary dictionary];
    hdrs[@"User-Agent"] = ua;
    if (referer.length > 0) hdrs[@"Referer"] = referer;
    if (cookieHdr.length > 0) hdrs[@"Cookie"] = cookieHdr;

    NSDictionary *drm = [self checkManifestDRM:url headers:hdrs];
    if ([drm[@"isDRM"] boolValue]) {
        return @{@"ok": @YES, @"isDRM": @YES, @"drmReason": drm[@"reason"] ?: @"DRM", @"qualities": @[]};
    }

    NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
    if (!ytdlp) {
        return @{
            @"ok": @YES,
            @"isDRM": @NO,
            @"title": req[@"title"] ?: @"Media",
            @"qualities": @[@{@"label": @"Best Available", @"height": @0}]
        };
    }

    NSString *cookiePath = [self writeTempCookiesFile:req[@"cookies"] taskId:@"probe"];
    NSMutableArray *args = [NSMutableArray arrayWithObjects:
                            @"--dump-single-json", @"--no-playlist", @"--no-warnings",
                            @"--socket-timeout", @"8",
                            @"--user-agent", ua, nil];
    if (referer.length > 0) [args addObjectsFromArray:@[@"--referer", referer]];
    if (cookiePath) [args addObjectsFromArray:@[@"--cookies", cookiePath]];
    [args addObject:url];

    NSMutableString *outStr = [NSMutableString string];
    int code = [self runStreamingCommand:ytdlp args:args env:nil taskId:nil outputCapture:outStr lineHandler:nil];
    if (cookiePath) [[NSFileManager defaultManager] removeItemAtPath:cookiePath error:nil];

    if (code != 0 || outStr.length == 0) {
        BOOL looksDRM = [[outStr lowercaseString] containsString:@"drm"];
        return @{
            @"ok": @YES,
            @"isDRM": @(looksDRM),
            @"drmReason": looksDRM ? @"DRM Protected" : @"",
            @"title": req[@"title"] ?: @"Media",
            @"qualities": @[@{@"label": @"Best Available (Auto)", @"height": @0}]
        };
    }

    // Locate JSON object start in output
    NSRange brace = [outStr rangeOfString:@"{"];
    if (brace.location != NSNotFound) {
        NSString *jsonPart = [outStr substringFromIndex:brace.location];
        NSDictionary *meta = [NSJSONSerialization JSONObjectWithData:[jsonPart dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if ([meta isKindOfClass:[NSDictionary class]]) {
            NSMutableSet<NSNumber *> *heights = [NSMutableSet set];
            BOOL isDRM = NO;
            NSArray *formats = meta[@"formats"];
            if ([formats isKindOfClass:[NSArray class]]) {
                for (NSDictionary *f in formats) {
                    if ([f[@"has_drm"] boolValue]) isDRM = YES;
                    NSNumber *h = f[@"height"];
                    if ([h isKindOfClass:[NSNumber class]] && [h integerValue] >= 240) {
                        [heights addObject:h];
                    }
                }
            }
            NSArray *sortedHeights = [[heights allObjects] sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                return [b compare:a];
            }];
            NSMutableArray *qualities = [NSMutableArray array];
            [qualities addObject:@{@"label": @"Best Max (4K/8K/HDR)", @"height": @0}];
            for (NSNumber *h in sortedHeights) {
                NSInteger hv = [h integerValue];
                NSString *tag = hv >= 2160 ? [NSString stringWithFormat:@"%ldp (4K UHD)", (long)hv]
                              : hv >= 1440 ? [NSString stringWithFormat:@"%ldp (2K QHD)", (long)hv]
                              : hv >= 1080 ? [NSString stringWithFormat:@"%ldp (Full HD)", (long)hv]
                              : [NSString stringWithFormat:@"%ldp", (long)hv];
                [qualities addObject:@{@"label": tag, @"height": h}];
                if (qualities.count >= 7) break;
            }
            NSDictionary *subs = [meta[@"subtitles"] isKindOfClass:[NSDictionary class]] ? meta[@"subtitles"] : @{};
            return @{
                @"ok": @YES,
                @"isDRM": @(isDRM),
                @"title": [meta[@"title"] isKindOfClass:[NSString class]] ? meta[@"title"] : (req[@"title"] ?: @"Media"),
                @"duration": meta[@"duration"] ?: @0,
                @"qualities": qualities,
                @"subtitleCount": @(subs.count)
            };
        }
    }

    return @{@"ok": @YES, @"isDRM": @NO, @"title": req[@"title"] ?: @"Media", @"qualities": @[@{@"label": @"Best Available", @"height": @0}]};
}

#pragma mark - Queue Management & Process Group Control

- (NSDictionary *)enqueueTask:(NSDictionary *)task {
    NSString *url = task[@"url"];
    if (![url isKindOfClass:[NSString class]] || url.length < 8) {
        return @{@"ok": @NO, @"error": @"invalid_url"};
    }
    if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) {
        return @{@"ok": @NO, @"error": @"unsupported_scheme"};
    }

    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
    NSString *tid = [[NSUUID UUID] UUIDString];
    entry[@"id"] = tid;
    entry[@"url"] = url;
    entry[@"title"] = ([task[@"title"] isKindOfClass:[NSString class]] && [task[@"title"] length] > 0) ? task[@"title"] : @"Media Stream";
    entry[@"referer"] = [task[@"referer"] isKindOfClass:[NSString class]] ? task[@"referer"] : @"";
    entry[@"origin"] = [task[@"origin"] isKindOfClass:[NSString class]] ? task[@"origin"] : @"";
    entry[@"userAgent"] = [task[@"userAgent"] isKindOfClass:[NSString class]] ? task[@"userAgent"] : @"";
    entry[@"cookies"] = [task[@"cookies"] isKindOfClass:[NSString class]] ? task[@"cookies"] : @"";
    entry[@"subtitleUrls"] = [task[@"subtitleUrls"] isKindOfClass:[NSArray class]] ? task[@"subtitleUrls"] : @[];
    entry[@"mode"] = task[@"mode"] ?: @([MPConfig defaultOutputMode]);
    entry[@"maxHeight"] = task[@"maxHeight"] ?: @0;
    entry[@"status"] = @"queued";
    entry[@"progress"] = @(0.0);
    entry[@"speed"] = @"";
    entry[@"eta"] = @"";
    entry[@"engine"] = @"auto";
    entry[@"error"] = @"";
    entry[@"outputPath"] = @"";
    entry[@"createdAt"] = @([[NSDate date] timeIntervalSince1970]);
    entry[@"startedAt"] = @(0);
    entry[@"elapsed"] = @(0);

    @synchronized (self.tasks) {
        [self.tasks insertObject:entry atIndex:0];
        if (self.tasks.count > 60) {
            [self.tasks removeLastObject];
        }
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
    [self scheduleNextTasksIfNeeded];

    return @{@"ok": @YES, @"queued": @YES, @"id": tid};
}

- (NSMutableDictionary *)findTaskById:(NSString *)taskId {
    if (![taskId isKindOfClass:[NSString class]]) return nil;
    @synchronized (self.tasks) {
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskId]) return t;
        }
    }
    return nil;
}

- (NSDictionary *)controlTask:(NSString *)taskId command:(NSString *)cmd {
    NSMutableDictionary *task = [self findTaskById:taskId];
    if (!task) return @{@"ok": @NO, @"error": @"task_not_found"};

    NSNumber *pidNum = nil;
    @synchronized (self.activePids) {
        pidNum = self.activePids[taskId];
    }
    pid_t pid = pidNum ? [pidNum intValue] : 0;

    if ([cmd isEqualToString:@"pause"]) {
        if (pid > 0) {
            kill(-pid, SIGSTOP);
            @synchronized (self.tasks) {
                task[@"status"] = @"paused";
                task[@"speed"] = @"0 B/s";
            }
            [self persistQueue];
            notify_post(MP_NOTIFY_QUEUE_UPDATED);
            return @{@"ok": @YES, @"status": @"paused"};
        }
        return @{@"ok": @NO, @"error": @"not_running"};
    } else if ([cmd isEqualToString:@"resume"]) {
        if (pid > 0) {
            kill(-pid, SIGCONT);
            @synchronized (self.tasks) {
                task[@"status"] = @"downloading";
            }
            [self persistQueue];
            notify_post(MP_NOTIFY_QUEUE_UPDATED);
            return @{@"ok": @YES, @"status": @"downloading"};
        }
        return @{@"ok": @NO, @"error": @"not_running"};
    } else if ([cmd isEqualToString:@"cancel"]) {
        @synchronized (self.cancelledIds) {
            [self.cancelledIds addObject:taskId];
        }
        if (pid > 0) {
            kill(-pid, SIGCONT); // Wake if paused before terminating
            kill(-pid, SIGTERM);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), self.ipcQueue, ^{
                if (kill(-pid, 0) == 0) {
                    kill(-pid, SIGKILL);
                }
            });
        }
        @synchronized (self.tasks) {
            task[@"status"] = @"cancelled";
            task[@"speed"] = @"";
            task[@"eta"] = @"";
        }
        [self persistQueue];
        notify_post(MP_NOTIFY_QUEUE_UPDATED);
        return @{@"ok": @YES, @"status": @"cancelled"};
    }
    return @{@"ok": @NO, @"error": @"unknown_command"};
}

- (NSDictionary *)retryTask:(NSString *)taskId {
    NSMutableDictionary *task = [self findTaskById:taskId];
    if (!task) return @{@"ok": @NO, @"error": @"task_not_found"};
    @synchronized (self.cancelledIds) {
        [self.cancelledIds removeObject:taskId];
    }
    @synchronized (self.tasks) {
        task[@"status"] = @"queued";
        task[@"progress"] = @(0.0);
        task[@"speed"] = @"";
        task[@"eta"] = @"";
        task[@"error"] = @"";
        task[@"startedAt"] = @(0);
        task[@"elapsed"] = @(0);
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
    [self scheduleNextTasksIfNeeded];
    return @{@"ok": @YES};
}

- (NSDictionary *)removeTask:(NSString *)taskId {
    [self controlTask:taskId command:@"cancel"];
    @synchronized (self.tasks) {
        NSMutableDictionary *target = nil;
        for (NSMutableDictionary *t in self.tasks) {
            if ([t[@"id"] isEqualToString:taskId]) { target = t; break; }
        }
        if (target) [self.tasks removeObject:target];
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
    return @{@"ok": @YES};
}

- (void)clearFinishedTasks {
    @synchronized (self.tasks) {
        NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < self.tasks.count; i++) {
            NSString *st = self.tasks[i][@"status"];
            if ([st isEqualToString:@"completed"] || [st isEqualToString:@"failed"] || [st isEqualToString:@"cancelled"] || [st isEqualToString:@"drm_blocked"]) {
                [toRemove addIndex:i];
            }
        }
        [self.tasks removeObjectsAtIndexes:toRemove];
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
}

- (NSArray<NSDictionary *> *)currentQueueSnapshot {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray *out = [NSMutableArray array];
    @synchronized (self.tasks) {
        for (NSDictionary *t in self.tasks) {
            NSMutableDictionary *safe = [t mutableCopy];
            // Never expose raw cookies in status API responses
            [safe removeObjectForKey:@"cookies"];
            NSString *st = safe[@"status"];
            double started = [safe[@"startedAt"] doubleValue];
            if (started > 0 && ([st isEqualToString:@"downloading"] || [st isEqualToString:@"merging"] || [st isEqualToString:@"probing"])) {
                safe[@"elapsed"] = @((NSInteger)MAX(0, now - started));
            }
            [out addObject:safe];
        }
    }
    return out;
}

- (void)persistQueue {
    NSArray *snap = [self currentQueueSnapshot];
    NSData *data = [NSJSONSerialization dataWithJSONObject:snap options:NSJSONWritingPrettyPrinted error:nil];
    if (data) {
        [data writeToFile:[MP_QUEUE_DIR stringByAppendingPathComponent:@"queue.json"] atomically:YES];
    }
}

#pragma mark - Concurrent Scheduler

- (void)scheduleNextTasksIfNeeded {
    dispatch_async(self.controlQueue, ^{
        NSInteger maxConc = [MPConfig maxConcurrentDownloads];
        while (self.activeWorkers < maxConc) {
            NSMutableDictionary *nextTask = nil;
            @synchronized (self.tasks) {
                // FIFO among queued items (newest are at index 0, pick oldest queued)
                for (NSInteger i = (NSInteger)self.tasks.count - 1; i >= 0; i--) {
                    NSMutableDictionary *t = self.tasks[i];
                    if ([t[@"status"] isEqualToString:@"queued"]) {
                        nextTask = t;
                        break;
                    }
                }
            }
            if (!nextTask) break;

            self.activeWorkers++;
            @synchronized (self.tasks) {
                nextTask[@"status"] = @"downloading";
                nextTask[@"startedAt"] = @([[NSDate date] timeIntervalSince1970]);
                nextTask[@"progress"] = @(0.0);
                nextTask[@"error"] = @"";
            }
            [self persistQueue];
            notify_post(MP_NOTIFY_QUEUE_UPDATED);

            dispatch_async(self.downloadQueue, ^{
                [self executeDownloadTask:nextTask];
                dispatch_async(self.controlQueue, ^{
                    self.activeWorkers = MAX(0, self.activeWorkers - 1);
                    [self scheduleNextTasksIfNeeded];
                });
            });
        }
    });
}

#pragma mark - Hybrid High-Speed Download Pipeline

- (BOOL)isTaskCancelled:(NSString *)taskId {
    @synchronized (self.cancelledIds) {
        return [self.cancelledIds containsObject:taskId];
    }
}

- (BOOL)isDirectMediaFileURL:(NSString *)urlStr {
    NSURL *u = [NSURL URLWithString:urlStr];
    NSString *ext = [[u.path pathExtension] lowercaseString];
    if (ext.length == 0) return NO;
    static NSSet *directExts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        directExts = [NSSet setWithArray:@[@"mp4", @"m4v", @"mkv", @"webm", @"mov", @"avi", @"flv", @"wmv", @"3gp", @"ogv", @"m4a", @"mp3", @"flac", @"opus", @"wav", @"aac", @"ogg"]];
    });
    return [directExts containsObject:ext];
}

- (NSString *)sanitizeFilename:(NSString *)raw {
    if (!raw || raw.length == 0) return @"MediaPulse_Video";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t"];
    NSString *clean = [[raw componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    if (clean.length > 90) clean = [clean substringToIndex:90];
    return clean.length > 0 ? clean : @"MediaPulse_Video";
}

- (void)updateTask:(NSMutableDictionary *)task progress:(double)pct speed:(NSString *)spd eta:(NSString *)eta {
    @synchronized (self.tasks) {
        if ([task[@"status"] isEqualToString:@"paused"] || [task[@"status"] isEqualToString:@"cancelled"]) return;
        if (pct >= 0.0 && pct <= 100.0) task[@"progress"] = @(pct);
        if (spd.length > 0) task[@"speed"] = spd;
        if (eta.length > 0) task[@"eta"] = eta;
    }
}

- (void)parseYtDlpLine:(NSString *)line task:(NSMutableDictionary *)task outFileRef:(NSString * __strong *)outFileRef {
    if ([line hasPrefix:@"MP_OUTPUT:"]) {
        NSString *p = [[line substringFromIndex:10] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (p.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:p]) {
            *outFileRef = p;
        }
        return;
    }
    if ([line hasPrefix:@"MP_PROG|"]) {
        NSArray *parts = [line componentsSeparatedByString:@"|"];
        if (parts.count >= 4) {
            NSString *pctStr = [parts[1] stringByReplacingOccurrencesOfString:@"%" withString:@""];
            double pct = [[pctStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] doubleValue];
            NSString *spd = [parts[2] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *eta = [parts[3] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([spd isEqualToString:@"NA"] || [spd isEqualToString:@"Unknown B/s"]) spd = @"";
            if ([eta isEqualToString:@"NA"] || [eta isEqualToString:@"Unknown"]) eta = @"";
            [self updateTask:task progress:pct speed:spd eta:eta];
        }
        return;
    }
    if ([line containsString:@"[Merger]"] || [line containsString:@"[EmbedSubtitle]"] || [line containsString:@"[ExtractAudio]"] || [line containsString:@"[VideoRemuxer]"]) {
        @synchronized (self.tasks) {
            task[@"status"] = @"merging";
            task[@"progress"] = @(99.0);
        }
    }
}

- (void)parseAria2Line:(NSString *)line task:(NSMutableDictionary *)task {
    // Example: [#1a2b3c 12MiB/45MiB(26%) CN:16 DL:14.2MiB ETA:2s]
    if (![line containsString:@"%)"]) return;
    double pct = -1;
    NSString *spd = @"";
    NSString *eta = @"";

    NSRange pctEnd = [line rangeOfString:@"%)"];
    if (pctEnd.location != NSNotFound) {
        NSRange openPar = [line rangeOfString:@"(" options:NSBackwardsSearch range:NSMakeRange(0, pctEnd.location)];
        if (openPar.location != NSNotFound) {
            NSString *num = [line substringWithRange:NSMakeRange(openPar.location + 1, pctEnd.location - openPar.location - 1)];
            pct = [num doubleValue];
        }
    }
    NSRange dlRange = [line rangeOfString:@"DL:"];
    if (dlRange.location != NSNotFound) {
        NSString *sub = [line substringFromIndex:dlRange.location + 3];
        NSArray *toks = [sub componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ]"]];
        if (toks.count > 0) spd = [NSString stringWithFormat:@"%@/s", toks[0]];
    }
    NSRange etaRange = [line rangeOfString:@"ETA:"];
    if (etaRange.location != NSNotFound) {
        NSString *sub = [line substringFromIndex:etaRange.location + 4];
        NSArray *toks = [sub componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ]"]];
        if (toks.count > 0) eta = toks[0];
    }
    [self updateTask:task progress:pct speed:spd eta:eta];
}

- (NSString *)postProcessForPhotosIfNeeded:(NSString *)inputPath ffmpeg:(NSString *)ffmpeg task:(NSMutableDictionary *)task {
    if (!inputPath || !ffmpeg) return inputPath;
    NSString *ext = [[inputPath pathExtension] lowercaseString];
    NSString *ffprobe = [self resolveBinary:@"ffprobe"];
    BOOL needsTranscode = NO;

    if (ffprobe) {
        NSMutableString *probeOut = [NSMutableString string];
        [self runStreamingCommand:ffprobe
                             args:@[@"-v", @"error", @"-select_streams", @"v:0", @"-show_entries", @"stream=codec_name", @"-of", @"default=noprint_wrappers=1:nokey=1", inputPath]
                              env:nil taskId:task[@"id"] outputCapture:probeOut lineHandler:nil];
        NSString *vcodec = [[probeOut stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        if (vcodec.length > 0 && ![vcodec isEqualToString:@"h264"] && ![vcodec isEqualToString:@"hevc"]) {
            needsTranscode = YES;
        }
    } else if (![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"mov"]) {
        needsTranscode = YES;
    }

    if (!needsTranscode && [ext isEqualToString:@"mp4"]) {
        return inputPath;
    }

    @synchronized (self.tasks) {
        task[@"status"] = @"merging";
        task[@"progress"] = @(99.0);
    }

    NSString *mp4Out = [[inputPath stringByDeletingPathExtension] stringByAppendingString:@"_photos.mp4"];
    int code = -1;

    if (!needsTranscode) {
        // Fast stream copy remux
        code = [self runStreamingCommand:ffmpeg
                                    args:@[@"-y", @"-i", inputPath, @"-map", @"0:v:0?", @"-map", @"0:a:0?", @"-map", @"0:s?",
                                           @"-c:v", @"copy", @"-c:a", @"aac", @"-b:a", @"192k", @"-c:s", @"mov_text",
                                           @"-movflags", @"+faststart", mp4Out]
                                     env:nil taskId:task[@"id"] outputCapture:nil lineHandler:nil];
    } else {
        // Try Apple Hardware VideoToolbox encoder first for ultra-fast transcode
        code = [self runStreamingCommand:ffmpeg
                                    args:@[@"-y", @"-i", inputPath, @"-map", @"0:v:0?", @"-map", @"0:a:0?", @"-map", @"0:s?",
                                           @"-c:v", @"h264_videotoolbox", @"-b:v", @"8M", @"-pix_fmt", @"yuv420p",
                                           @"-c:a", @"aac", @"-b:a", @"192k", @"-c:s", @"mov_text",
                                           @"-movflags", @"+faststart", mp4Out]
                                     env:nil taskId:task[@"id"] outputCapture:nil lineHandler:nil];
        if (code != 0) {
            // Software libx264 fallback
            code = [self runStreamingCommand:ffmpeg
                                        args:@[@"-y", @"-i", inputPath, @"-map", @"0:v:0?", @"-map", @"0:a:0?", @"-map", @"0:s?",
                                               @"-c:v", @"libx264", @"-preset", @"veryfast", @"-crf", @"21", @"-pix_fmt", @"yuv420p",
                                               @"-c:a", @"aac", @"-b:a", @"192k", @"-c:s", @"mov_text",
                                               @"-movflags", @"+faststart", mp4Out]
                                         env:nil taskId:task[@"id"] outputCapture:nil lineHandler:nil];
        }
    }

    if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:mp4Out]) {
        [[NSFileManager defaultManager] removeItemAtPath:inputPath error:nil];
        return mp4Out;
    }
    return inputPath;
}

- (NSString *)muxExternalSubtitlesIntoFile:(NSString *)videoPath
                              subtitleUrls:(NSArray<NSString *> *)subUrls
                                 userAgent:(NSString *)ua
                                   referer:(NSString *)referer
                                    ffmpeg:(NSString *)ffmpeg
                                      curl:(NSString *)curl
                                      task:(NSMutableDictionary *)task {
    if (!videoPath || subUrls.count == 0 || !ffmpeg || !curl) return videoPath;
    NSMutableArray<NSString *> *downloadedSubs = [NSMutableArray array];
    NSString *tid = task[@"id"];

    NSInteger idx = 0;
    for (NSString *subUrl in subUrls) {
        if (idx >= 3) break;
        if (![subUrl isKindOfClass:[NSString class]] || subUrl.length < 8) continue;
        NSString *ext = [[[NSURL URLWithString:subUrl].path pathExtension] lowercaseString];
        if (ext.length == 0) ext = @"vtt";
        NSString *tmpSub = [MP_TMP_DIR stringByAppendingPathComponent:[NSString stringWithFormat:@"mp_sub_%@_%ld.%@", tid, (long)idx, ext]];
        NSMutableArray *cArgs = [NSMutableArray arrayWithObjects:@"-fsSL", @"--max-time", @"15", @"-A", ua, nil];
        if (referer.length > 0) [cArgs addObjectsFromArray:@[@"-e", referer]];
        [cArgs addObjectsFromArray:@[subUrl, @"-o", tmpSub]];
        if ([self runStreamingCommand:curl args:cArgs env:nil taskId:tid outputCapture:nil lineHandler:nil] == 0) {
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:tmpSub error:nil];
            if ([attrs fileSize] > 20) {
                [downloadedSubs addObject:tmpSub];
                idx++;
            }
        }
    }

    if (downloadedSubs.count == 0) return videoPath;

    @synchronized (self.tasks) {
        task[@"status"] = @"merging";
    }

    NSString *vExt = [[videoPath pathExtension] lowercaseString];
    NSString *muxOut = [[videoPath stringByDeletingPathExtension] stringByAppendingFormat:@"_sub.%@", vExt.length ? vExt : @"mp4"];
    NSMutableArray *ffArgs = [NSMutableArray arrayWithObjects:@"-y", @"-i", videoPath, nil];
    for (NSString *sp in downloadedSubs) {
        [ffArgs addObjectsFromArray:@[@"-i", sp]];
    }
    [ffArgs addObjectsFromArray:@[@"-map", @"0:v?", @"-map", @"0:a?"]];
    for (NSUInteger i = 0; i < downloadedSubs.count; i++) {
        [ffArgs addObjectsFromArray:@[@"-map", [NSString stringWithFormat:@"%lu:0", (unsigned long)(i + 1)]]];
    }
    [ffArgs addObjectsFromArray:@[@"-c:v", @"copy", @"-c:a", @"copy"]];
    if ([vExt isEqualToString:@"mp4"] || [vExt isEqualToString:@"mov"] || [vExt isEqualToString:@"m4v"]) {
        [ffArgs addObjectsFromArray:@[@"-c:s", @"mov_text", @"-movflags", @"+faststart"]];
    } else {
        [ffArgs addObjectsFromArray:@[@"-c:s", @"srt"]];
    }
    [ffArgs addObject:muxOut];

    int code = [self runStreamingCommand:ffmpeg args:ffArgs env:nil taskId:tid outputCapture:nil lineHandler:nil];
    for (NSString *sp in downloadedSubs) {
        [[NSFileManager defaultManager] removeItemAtPath:sp error:nil];
    }

    if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:muxOut]) {
        [[NSFileManager defaultManager] removeItemAtPath:videoPath error:nil];
        return muxOut;
    }
    return videoPath;
}

- (void)executeDownloadTask:(NSMutableDictionary *)task {
    [self ensureDirectories];
    NSString *taskId = task[@"id"];
    NSString *url = task[@"url"];
    NSString *title = task[@"title"] ?: @"MediaPulse_Video";
    NSString *referer = task[@"referer"] ?: @"";
    NSString *origin = task[@"origin"] ?: @"";
    NSString *ua = [task[@"userAgent"] length] > 0 ? task[@"userAgent"] : @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
    NSString *cookiesText = task[@"cookies"] ?: @"";
    NSArray<NSString *> *subUrls = task[@"subtitleUrls"] ?: @[];
    MPOutputMode mode = task[@"mode"] ? [task[@"mode"] integerValue] : [MPConfig defaultOutputMode];
    NSInteger maxHeight = [task[@"maxHeight"] integerValue];
    NSInteger threads = [MPConfig isMultiThreadEnabled] ? [MPConfig threadCount] : 1;

    NSString *cookiePath = [self writeTempCookiesFile:cookiesText taskId:taskId];
    NSString *cookieHeader = [self cookieHeaderFromNetscape:cookiesText];

    NSString *ffmpeg = [self resolveBinary:@"ffmpeg"];
    NSString *aria2c = [self resolveBinary:@"aria2c"];
    NSString *curl = [self resolveBinary:@"curl"];
    NSString *nm3u8 = [self resolveBinary:@"N_m3u8DL-RE"];
    NSString *ytdlp = [self resolveBinary:@"yt-dlp"];
    if (!ytdlp) {
        [self ensureYtDlpInstalled];
        ytdlp = [self resolveBinary:@"yt-dlp"];
    }

    // 1. DRM Pre-Check for HLS/DASH manifests
    NSMutableDictionary *checkHeaders = [NSMutableDictionary dictionaryWithObject:ua forKey:@"User-Agent"];
    if (referer.length > 0) checkHeaders[@"Referer"] = referer;
    if (cookieHeader.length > 0) checkHeaders[@"Cookie"] = cookieHeader;

    NSDictionary *drmCheck = [self checkManifestDRM:url headers:checkHeaders];
    if ([drmCheck[@"isDRM"] boolValue]) {
        if (cookiePath) [[NSFileManager defaultManager] removeItemAtPath:cookiePath error:nil];
        @synchronized (self.tasks) {
            task[@"status"] = @"drm_blocked";
            task[@"error"] = drmCheck[@"reason"] ?: @"DRM Protected";
        }
        [self persistQueue];
        notify_post(MP_NOTIFY_QUEUE_UPDATED);
        return;
    }

    BOOL success = NO;
    NSString *finalOutputPath = nil;
    NSString *lastError = @"";
    NSString *lowerUrl = [url lowercaseString];
    BOOL isStreamManifest = ([lowerUrl containsString:@".m3u8"] || [lowerUrl containsString:@".mpd"]);
    BOOL isDirectFile = [self isDirectMediaFileURL:url];

    // =========================================================================
    // PATH A: Direct Media Files -> Ultra-Fast Multi-Connection aria2c (16x)
    // =========================================================================
    if (!success && isDirectFile && aria2c && ![self isTaskCancelled:taskId]) {
        @synchronized (self.tasks) { task[@"engine"] = @"aria2c"; }
        NSString *ext = [[[NSURL URLWithString:url].path pathExtension] lowercaseString];
        if (ext.length == 0) ext = @"mp4";
        NSString *safeName = [NSString stringWithFormat:@"%@_%ld.%@", [self sanitizeFilename:title], (long)[[NSDate date] timeIntervalSince1970], ext];
        NSString *targetPath = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:safeName];

        NSString *tStr = [NSString stringWithFormat:@"%ld", (long)threads];
        NSMutableArray *aArgs = [NSMutableArray arrayWithObjects:
                                 @"-x", tStr, @"-s", tStr, @"-k", @"1M",
                                 @"--min-split-size=1M",
                                 @"--max-connection-per-server", tStr,
                                 @"--continue=true",
                                 @"--file-allocation=none",
                                 @"--check-certificate=false",
                                 @"--summary-interval=1",
                                 @"--console-log-level=notice",
                                 @"-d", MP_DOWNLOADS_DIR,
                                 @"-o", safeName,
                                 @"-U", ua, nil];
        if (referer.length > 0) [aArgs addObjectsFromArray:@[@"--referer", referer]];
        if (cookieHeader.length > 0) [aArgs addObjectsFromArray:@[@"--header", [NSString stringWithFormat:@"Cookie: %@", cookieHeader]]];
        if (origin.length > 0) [aArgs addObjectsFromArray:@[@"--header", [NSString stringWithFormat:@"Origin: %@", origin]]];
        if ([MPConfig isSpeedPulseProxyEnabled]) [aArgs addObjectsFromArray:@[@"--all-proxy", [MPConfig proxyAddress]]];
        [aArgs addObject:url];

        NSMutableString *ariaLog = [NSMutableString string];
        int code = [self runStreamingCommand:aria2c args:aArgs env:nil taskId:taskId outputCapture:ariaLog lineHandler:^(NSString *line) {
            [self parseAria2Line:line task:task];
        }];

        if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:targetPath]) {
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:targetPath error:nil];
            // Verify it's not an HTML error page disguised as a media file
            if ([attrs fileSize] > 4096) {
                finalOutputPath = targetPath;
                if ([MPConfig isAutoSubtitleEnabled] && subUrls.count > 0 && mode != MPOutputModeAudioOnly) {
                    finalOutputPath = [self muxExternalSubtitlesIntoFile:finalOutputPath subtitleUrls:subUrls userAgent:ua referer:referer ffmpeg:ffmpeg curl:curl task:task];
                }
                if (mode == MPOutputModeAudioOnly && ffmpeg) {
                    NSString *aFmt = [MPConfig preferredAudioFormat];
                    NSString *aOut = [[finalOutputPath stringByDeletingPathExtension] stringByAppendingFormat:@".%@", aFmt];
                    if ([self runStreamingCommand:ffmpeg args:@[@"-y", @"-i", finalOutputPath, @"-vn", @"-q:a", @"0", aOut] env:nil taskId:taskId outputCapture:nil lineHandler:nil] == 0) {
                        [[NSFileManager defaultManager] removeItemAtPath:finalOutputPath error:nil];
                        finalOutputPath = aOut;
                    }
                } else if (mode == MPOutputModePhotosMP4 && ffmpeg) {
                    finalOutputPath = [self postProcessForPhotosIfNeeded:finalOutputPath ffmpeg:ffmpeg task:task];
                }
                success = YES;
            } else {
                [[NSFileManager defaultManager] removeItemAtPath:targetPath error:nil];
            }
        } else {
            lastError = [self extractShortError:ariaLog fallback:@"aria2c failed"];
        }
    }

    // =========================================================================
    // PATH B: Optional N_m3u8DL-RE Turbo Engine for HLS / DASH
    // =========================================================================
    if (!success && isStreamManifest && nm3u8 && mode != MPOutputModeAudioOnly && ![self isTaskCancelled:taskId]) {
        @synchronized (self.tasks) { task[@"engine"] = @"N_m3u8DL-RE"; }
        NSString *saveName = [NSString stringWithFormat:@"%@_%ld", [self sanitizeFilename:title], (long)[[NSDate date] timeIntervalSince1970]];
        NSString *muxFmt = (mode == MPOutputModePhotosMP4) ? @"mp4" : ([[MPConfig preferredContainer] isEqualToString:@"mkv"] ? @"mkv" : @"mp4");
        NSMutableArray *nArgs = [NSMutableArray arrayWithObjects:
                                 url,
                                 @"--save-dir", MP_DOWNLOADS_DIR,
                                 @"--tmp-dir", MP_TMP_DIR,
                                 @"--save-name", saveName,
                                 @"--thread-count", [NSString stringWithFormat:@"%ld", (long)threads],
                                 @"--auto-select",
                                 @"--sub-format", @"SRT",
                                 @"-M", [NSString stringWithFormat:@"format=%@:muxer=ffmpeg", muxFmt],
                                 @"-H", [NSString stringWithFormat:@"User-Agent: %@", ua],
                                 nil];
        if (referer.length > 0) [nArgs addObjectsFromArray:@[@"-H", [NSString stringWithFormat:@"Referer: %@", referer]]];
        if (cookieHeader.length > 0) [nArgs addObjectsFromArray:@[@"-H", [NSString stringWithFormat:@"Cookie: %@", cookieHeader]]];
        if (ffmpeg) [nArgs addObjectsFromArray:@[@"--ffmpeg-binary-path", ffmpeg]];

        NSMutableString *nLog = [NSMutableString string];
        int code = [self runStreamingCommand:nm3u8 args:nArgs env:nil taskId:taskId outputCapture:nLog lineHandler:^(NSString *line) {
            if ([line containsString:@"%"]) {
                NSRange pctR = [line rangeOfString:@"%"];
                if (pctR.location >= 2) {
                    NSUInteger start = (pctR.location > 6) ? pctR.location - 6 : 0;
                    NSString *slice = [line substringWithRange:NSMakeRange(start, pctR.location - start)];
                    NSCharacterSet *nonNum = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet];
                    NSArray *parts = [slice componentsSeparatedByCharactersInSet:nonNum];
                    NSString *lastNum = [parts lastObject];
                    if (lastNum.length > 0) [self updateTask:task progress:[lastNum doubleValue] speed:@"" eta:@""];
                }
            }
        }];
        NSString *candidate = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", saveName, muxFmt]];
        if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
            finalOutputPath = (mode == MPOutputModePhotosMP4 && ffmpeg) ? [self postProcessForPhotosIfNeeded:candidate ffmpeg:ffmpeg task:task] : candidate;
            success = YES;
        }
    }

    // =========================================================================
    // PATH C: Universal yt-dlp Hybrid Engine (16x Fragments + Smart http:aria2c)
    // =========================================================================
    if (!success && ytdlp && ![self isTaskCancelled:taskId]) {
        @synchronized (self.tasks) { task[@"engine"] = @"yt-dlp"; }
        NSString *outputTemplate = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:@"%(title).100B [%(id).16s].%(ext)s"];

        // Run up to 2 attempts: 1st with full subtitles embedded, 2nd safe fallback without embed-subs if subs caused error
        for (int attempt = 0; attempt < 2 && !success && ![self isTaskCancelled:taskId]; attempt++) {
            BOOL tryEmbedSubs = (attempt == 0) && [MPConfig isAutoSubtitleEnabled] && (mode != MPOutputModeAudioOnly);
            BOOL tryWriteSubsOnly = (attempt == 1) && [MPConfig isAutoSubtitleEnabled] && (mode != MPOutputModeAudioOnly);

            NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:
                @"--no-mtime",
                @"--no-playlist",
                @"--newline",
                @"--progress",
                @"--progress-template", @"download:MP_PROG|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s",
                @"--print", @"after_move:MP_OUTPUT:%(filepath)s",
                @"--retries", @"5",
                @"--fragment-retries", @"10",
                @"--concurrent-fragments", [NSString stringWithFormat:@"%ld", (long)threads],
                @"--no-check-certificates",
                @"--user-agent", ua,
                nil];

            if (referer.length > 0) [args addObjectsFromArray:@[@"--referer", referer]];
            if (origin.length > 0) [args addObjectsFromArray:@[@"--add-header", [NSString stringWithFormat:@"Origin:%@", origin]]];
            if (cookiePath) [args addObjectsFromArray:@[@"--cookies", cookiePath]];
            if ([MPConfig isSpeedPulseProxyEnabled]) [args addObjectsFromArray:@[@"--proxy", [MPConfig proxyAddress]]];
            if (ffmpeg) [args addObjectsFromArray:@[@"--ffmpeg-location", ffmpeg]];

            // CRITICAL FIX: Use aria2c ONLY for direct http/https streams, NEVER for m3u8/hls/dash!
            if (aria2c && [MPConfig isMultiThreadEnabled] && !isStreamManifest) {
                NSString *ariaArgs = [NSString stringWithFormat:@"-x %ld -s %ld -k 1M --min-split-size=1M --max-connection-per-server=%ld --file-allocation=none --check-certificate=false",
                                      (long)threads, (long)threads, (long)threads];
                [args addObjectsFromArray:@[
                    @"--downloader", @"http:aria2c",
                    @"--downloader", @"https:aria2c",
                    @"--downloader", @"m3u8:native",
                    @"--downloader", @"dash:native",
                    @"--downloader-args", [NSString stringWithFormat:@"aria2c:%@", ariaArgs]
                ]];
            }

            if (mode == MPOutputModeAudioOnly) {
                NSString *audioFmt = [MPConfig preferredAudioFormat];
                [args addObjectsFromArray:@[
                    @"-f", @"bestaudio/best",
                    @"-x",
                    @"--audio-format", audioFmt,
                    @"--audio-quality", @"0",
                    @"--embed-thumbnail",
                    @"--add-metadata"
                ]];
            } else if (mode == MPOutputModePhotosMP4) {
                NSString *fmtSel;
                if (maxHeight > 0) {
                    fmtSel = [NSString stringWithFormat:
                              @"bv*[vcodec^=avc1][height<=%ld]+ba[acodec^=mp4a]/bv*[vcodec^=hev1][height<=%ld]+ba[acodec^=mp4a]/bv*[height<=%ld]+ba/b[height<=%ld]/bv*+ba/b",
                              (long)maxHeight, (long)maxHeight, (long)maxHeight, (long)maxHeight];
                } else {
                    fmtSel = @"bv*[vcodec^=avc1]+ba[acodec^=mp4a]/bv*[vcodec^=hev1]+ba[acodec^=mp4a]/bv*+ba/b";
                }
                [args addObjectsFromArray:@[
                    @"-f", fmtSel,
                    @"--merge-output-format", @"mp4",
                    @"--embed-metadata"
                ]];
            } else {
                NSString *fmtSel = (maxHeight > 0)
                    ? [NSString stringWithFormat:@"bv*[height<=%ld]+ba/b[height<=%ld]/bv*+ba/b", (long)maxHeight, (long)maxHeight]
                    : @"bv*+ba/b";
                [args addObjectsFromArray:@[@"-f", fmtSel, @"--embed-metadata", @"--embed-chapters"]];
                NSString *container = [MPConfig preferredContainer];
                if (![container isEqualToString:@"auto"]) {
                    [args addObjectsFromArray:@[@"--merge-output-format", container]];
                }
            }

            if (tryEmbedSubs) {
                NSString *langs = [NSString stringWithFormat:@"%@,-live_chat", [MPConfig preferredSubtitleLang]];
                [args addObjectsFromArray:@[@"--write-subs", @"--write-auto-subs", @"--sub-langs", langs, @"--convert-subs", @"srt", @"--embed-subs"]];
            } else if (tryWriteSubsOnly) {
                NSString *langs = [NSString stringWithFormat:@"%@,-live_chat", [MPConfig preferredSubtitleLang]];
                [args addObjectsFromArray:@[@"--write-subs", @"--sub-langs", langs, @"--convert-subs", @"srt"]];
            }

            [args addObjectsFromArray:@[@"-o", outputTemplate, url]];

            NSMutableString *ytLog = [NSMutableString string];
            __block NSString *capturedFile = nil;
            int code = [self runStreamingCommand:ytdlp args:args env:nil taskId:taskId outputCapture:ytLog lineHandler:^(NSString *line) {
                [self parseYtDlpLine:line task:task outFileRef:&capturedFile];
            }];

            // Save last log for diagnostics
            [ytLog writeToFile:[MP_TMP_DIR stringByAppendingPathComponent:@"mediapulse_last.log"] atomically:YES encoding:NSUTF8StringEncoding error:nil];

            if (code == 0) {
                finalOutputPath = capturedFile;
                if (finalOutputPath && [MPConfig isAutoSubtitleEnabled] && subUrls.count > 0 && mode != MPOutputModeAudioOnly) {
                    finalOutputPath = [self muxExternalSubtitlesIntoFile:finalOutputPath subtitleUrls:subUrls userAgent:ua referer:referer ffmpeg:ffmpeg curl:curl task:task];
                }
                if (finalOutputPath && mode == MPOutputModePhotosMP4 && ffmpeg) {
                    finalOutputPath = [self postProcessForPhotosIfNeeded:finalOutputPath ffmpeg:ffmpeg task:task];
                }
                success = YES;
            } else {
                NSString *lowLog = [ytLog lowercaseString];
                if ([lowLog containsString:@"drm"]) {
                    @synchronized (self.tasks) {
                        task[@"status"] = @"drm_blocked";
                        task[@"error"] = @"DRM Protected Stream";
                    }
                    if (cookiePath) [[NSFileManager defaultManager] removeItemAtPath:cookiePath error:nil];
                    [self persistQueue];
                    notify_post(MP_NOTIFY_QUEUE_UPDATED);
                    return;
                }
                lastError = [self extractShortError:ytLog fallback:@"yt-dlp failed"];
                // Only retry on attempt 0 if subtitles were enabled (maybe subtitle muxing caused failure)
                if (!tryEmbedSubs) break;
            }
        }
    }

    // =========================================================================
    // PATH D: Bulletproof FFmpeg Fallback (for raw/extensionless HLS/DASH/Streams)
    // =========================================================================
    if (!success && ffmpeg && ![self isTaskCancelled:taskId]) {
        @synchronized (self.tasks) { task[@"engine"] = @"ffmpeg"; }
        NSString *ext = (mode == MPOutputModeAudioOnly) ? [MPConfig preferredAudioFormat]
                      : (mode == MPOutputModePhotosMP4 ? @"mp4" : @"mkv");
        NSString *outFile = [MP_DOWNLOADS_DIR stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_%ld.%@", [self sanitizeFilename:title], (long)[[NSDate date] timeIntervalSince1970], ext]];

        NSMutableString *hdrBlob = [NSMutableString string];
        if (referer.length > 0) [hdrBlob appendFormat:@"Referer: %@\r\n", referer];
        if (origin.length > 0) [hdrBlob appendFormat:@"Origin: %@\r\n", origin];
        if (cookieHeader.length > 0) [hdrBlob appendFormat:@"Cookie: %@\r\n", cookieHeader];

        NSMutableArray *ffArgs = [NSMutableArray arrayWithObjects:
                                  @"-y",
                                  @"-reconnect", @"1",
                                  @"-reconnect_streamed", @"1",
                                  @"-reconnect_delay_max", @"5",
                                  @"-user_agent", ua, nil];
        if (hdrBlob.length > 0) [ffArgs addObjectsFromArray:@[@"-headers", hdrBlob]];
        [ffArgs addObjectsFromArray:@[@"-i", url]];

        if (mode == MPOutputModeAudioOnly) {
            [ffArgs addObjectsFromArray:@[@"-vn", @"-q:a", @"0", outFile]];
        } else {
            [ffArgs addObjectsFromArray:@[@"-map", @"0:v?", @"-map", @"0:a?", @"-map", @"0:s?", @"-c", @"copy"]];
            if ([ext isEqualToString:@"mp4"]) {
                [ffArgs addObjectsFromArray:@[@"-bsf:a", @"aac_adtstoasc", @"-c:s", @"mov_text", @"-movflags", @"+faststart"]];
            }
            [ffArgs addObject:outFile];
        }

        NSMutableString *ffLog = [NSMutableString string];
        int code = [self runStreamingCommand:ffmpeg args:ffArgs env:nil taskId:taskId outputCapture:ffLog lineHandler:^(NSString *line) {
            if ([line containsString:@"speed="]) {
                NSRange r = [line rangeOfString:@"speed="];
                NSString *sp = [[line substringFromIndex:r.location + 6] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                [self updateTask:task progress:-1 speed:sp eta:@""];
            }
        }];
        if (code == 0 && [[NSFileManager defaultManager] fileExistsAtPath:outFile]) {
            finalOutputPath = outFile;
            if ([MPConfig isAutoSubtitleEnabled] && subUrls.count > 0 && mode != MPOutputModeAudioOnly) {
                finalOutputPath = [self muxExternalSubtitlesIntoFile:finalOutputPath subtitleUrls:subUrls userAgent:ua referer:referer ffmpeg:ffmpeg curl:curl task:task];
            }
            if (mode == MPOutputModePhotosMP4) {
                finalOutputPath = [self postProcessForPhotosIfNeeded:finalOutputPath ffmpeg:ffmpeg task:task];
            }
            success = YES;
        } else if (lastError.length == 0) {
            lastError = [self extractShortError:ffLog fallback:@"All engines failed"];
        }
    }

    if (cookiePath) {
        [[NSFileManager defaultManager] removeItemAtPath:cookiePath error:nil];
    }

    BOOL wasCancelled = [self isTaskCancelled:taskId];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    @synchronized (self.tasks) {
        double started = [task[@"startedAt"] doubleValue];
        if (started > 0) task[@"elapsed"] = @((NSInteger)MAX(0, now - started));
        if (wasCancelled) {
            task[@"status"] = @"cancelled";
        } else if (success) {
            task[@"status"] = @"completed";
            task[@"progress"] = @(100.0);
            task[@"speed"] = @"";
            task[@"eta"] = @"";
            task[@"outputPath"] = finalOutputPath ?: @"";
            task[@"error"] = @"";
        } else {
            task[@"status"] = @"failed";
            task[@"speed"] = @"";
            task[@"eta"] = @"";
            task[@"error"] = lastError.length > 0 ? lastError : @"Download failed";
        }
        task[@"finishedAt"] = @(now);
    }
    [self persistQueue];
    notify_post(MP_NOTIFY_QUEUE_UPDATED);
}

- (NSString *)extractShortError:(NSString *)log fallback:(NSString *)fallback {
    if (!log || log.length == 0) return fallback;
    NSArray *lines = [log componentsSeparatedByString:@"\n"];
    for (NSInteger i = (NSInteger)lines.count - 1; i >= 0; i--) {
        NSString *l = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([l containsString:@"ERROR:"] || [l containsString:@"Error"] || [l containsString:@"403"] || [l containsString:@"404"]) {
            if (l.length > 140) l = [l substringToIndex:140];
            return l;
        }
    }
    return fallback;
}

@end
