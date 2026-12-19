#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <fcntl.h>
#import <libgen.h>
#import <mach-o/dyld.h>
#import <malloc/malloc.h>
#import <signal.h>
#import <spawn.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/file.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <sys/un.h>
#import <unistd.h>

extern char **environ;

static NSString *const kBundleID = @"build.robin.RedmiBudsBar";
static NSString *const kAutoCheckKey = @"SUEnableAutomaticChecks";
static NSString *const kLastCheckKey = @"SULastCheckTime";
static NSString *const kNextRetryKey = @"SUNextRetryTime";
static NSString *const kAlwaysShowKey = @"alwaysShowMenuBarIcon";
static NSString *const kVerifiedRedmiKey = @"verifiedBudsAddress";
static NSString *const kVerifiedHuaweiKey = @"verifiedHuaweiBudsAddress";

static const double kUpdateCheckInterval = 24.0 * 60.0 * 60.0;

static bool resolveSibling(const char *name, char *out, size_t outSize) {
    char raw[4096];
    uint32_t sz = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &sz) != 0) return false;
    char resolved[4096];
    const char *base = realpath(raw, resolved) ? resolved : raw;
    char copy[4096];
    strlcpy(copy, base, sizeof(copy));
    char *dir = dirname(copy);
    int n = snprintf(out, outSize, "%s/%s", dir, name);
    return n > 0 && (size_t)n < outSize;
}

static bool cacheDirectory(char *out, size_t outSize) {
    const char *home = getenv("HOME");
    if (!home || !*home) return false;
    int n = snprintf(out, outSize, "%s/Library/Caches/build.robin.RedmiBudsBar", home);
    if (n <= 0 || (size_t)n >= outSize) return false;
    mkdir(out, 0700);
    return true;
}

static int acquireInstanceLock(int waitMs) {
    char dir[4096];
    if (!cacheDirectory(dir, sizeof(dir))) return -1;
    char lockPath[4096];
    int n = snprintf(lockPath, sizeof(lockPath), "%s/instance.lock", dir);
    if (n <= 0 || (size_t)n >= sizeof(lockPath)) return -1;

    int fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) return -1;

    int attempts = waitMs > 0 ? (waitMs / 20) : 1;
    if (attempts < 1) attempts = 1;
    for (int i = 0; i < attempts; i++) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
            return fd;
        }
        if (i + 1 < attempts) {
            usleep(20000);
        }
    }
    close(fd);
    return -1;
}

static bool matchesSupportedBuds(IOBluetoothDevice *device) {
    if (!device) return false;
    NSString *name = device.name;
    if (name.length > 0) {
        if ([name rangeOfString:@"REDMI Buds 8 Pro" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return true;
        }
        if ([name rangeOfString:@"HUAWEI FreeBuds SE 4 ANC" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return true;
        }
    }
    NSString *address = device.addressString;
    if (address.length == 0) return false;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([address isEqualToString:[defaults stringForKey:kVerifiedRedmiKey]]) return true;
    if ([address isEqualToString:[defaults stringForKey:kVerifiedHuaweiKey]]) return true;
    return false;
}

@interface HeadlessWatcher : NSObject {
    int _lockFD;
    int _sockFD;
    char _sockPath[4096];
    dispatch_source_t _sockSource;
    dispatch_source_t _updateTimer;
    dispatch_source_t _termSource;
    dispatch_source_t _intSource;
    IOBluetoothUserNotification *_connectNote;
    bool _handingOff;
}
- (void)run;
@end

@implementation HeadlessWatcher

- (instancetype)init {
    self = [super init];
    if (self) {
        _lockFD = -1;
        _sockFD = -1;
        _sockPath[0] = '\0';
        _handingOff = false;
    }
    return self;
}

- (void)cleanupIPC {
    if (_updateTimer) {
        dispatch_source_cancel(_updateTimer);
        _updateTimer = nil;
    }
    if (_connectNote) {
        [_connectNote unregister];
        _connectNote = nil;
    }
    if (_sockSource) {
        dispatch_source_cancel(_sockSource);
        _sockSource = nil;
        _sockFD = -1;
    } else if (_sockFD >= 0) {
        close(_sockFD);
        _sockFD = -1;
    }
    if (_sockPath[0] != '\0') {
        unlink(_sockPath);
        _sockPath[0] = '\0';
    }
    if (_lockFD >= 0) {
        flock(_lockFD, LOCK_UN);
        close(_lockFD);
        _lockFD = -1;
    }
}

- (void)handoffToUIWithArg:(const char *)arg {
    if (_handingOff) return;
    _handingOff = true;
    [self cleanupIPC];

    char uiPath[4096];
    if (resolveSibling("RedmiBudsBarUI", uiPath, sizeof(uiPath))) {
        pid_t pid = 0;
        char *argv[3];
        argv[0] = uiPath;
        if (arg && *arg) {
            argv[1] = (char *)arg;
            argv[2] = NULL;
        } else {
            argv[1] = NULL;
            argv[2] = NULL;
        }
        posix_spawn(&pid, uiPath, NULL, NULL, argv, environ);
    }
    _exit(0);
}

- (void)shutdown {
    [self cleanupIPC];
    _exit(0);
}

- (void)setupSignals {
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    _termSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_termSource, ^{ [self shutdown]; });
    dispatch_resume(_termSource);

    _intSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_intSource, ^{ [self shutdown]; });
    dispatch_resume(_intSource);
}

- (void)setupControlSocket {
    char dir[4096];
    if (!cacheDirectory(dir, sizeof(dir))) return;
    int n = snprintf(_sockPath, sizeof(_sockPath), "%s/control.sock", dir);
    if (n <= 0 || (size_t)n >= sizeof(_sockPath)) {
        _sockPath[0] = '\0';
        return;
    }
    unlink(_sockPath);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, O_NONBLOCK);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(_sockPath) >= sizeof(addr.sun_path)) {
        close(fd);
        return;
    }
    strlcpy(addr.sun_path, _sockPath, sizeof(addr.sun_path));

    if (bind(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0 || listen(fd, 8) != 0) {
        close(fd);
        return;
    }

    _sockFD = fd;
    _sockSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_sockSource, ^{
        while (true) {
            int client = accept(fd, NULL, NULL);
            if (client < 0) break;
            int flags = fcntl(client, F_GETFL);
            if (flags >= 0) fcntl(client, F_SETFL, flags & ~O_NONBLOCK);
            struct timeval tv;
            tv.tv_sec = 0;
            tv.tv_usec = 250000;
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

            char buf[256];
            size_t total = 0;
            while (total + 1 < sizeof(buf)) {
                ssize_t len = read(client, buf + total, sizeof(buf) - 1 - total);
                if (len <= 0) break;
                total += (size_t)len;
                if (memchr(buf, '\n', total) != NULL) break;
            }
            buf[total] = '\0';
            while (total > 0 && (buf[total - 1] == '\n' || buf[total - 1] == '\r' || buf[total - 1] == ' ')) {
                buf[--total] = '\0';
            }
            if (total > 0) {
                (void)write(client, "ok\n", 3);
                close(client);
                if (strcmp(buf, "quit") == 0) {
                    [self shutdown];
                } else if (strcmp(buf, "enable-login") == 0) {
                    [self handoffToUIWithArg:"--enable-login"];
                } else {
                    [self handoffToUIWithArg:"--show"];
                }
            } else {
                close(client);
            }
        }
    });
    dispatch_source_set_cancel_handler(_sockSource, ^{ close(fd); });
    dispatch_resume(_sockSource);
}

- (void)scheduleUpdateCheck {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id autoObj = [defaults objectForKey:kAutoCheckKey];
    bool enabled = (autoObj == nil) ? true : [defaults boolForKey:kAutoCheckKey];
    if (!enabled) return;

    NSDictionary *info = [NSBundle mainBundle].infoDictionary;
    NSString *feedURL = info[@"SUFeedURL"];
    NSString *pubKey = info[@"SUPublicEDKey"];
    if (feedURL.length == 0 || pubKey.length == 0) return;

    NSDate *now = [NSDate date];
    NSDate *lastCheck = [defaults objectForKey:kLastCheckKey];
    double elapsed = [lastCheck isKindOfClass:[NSDate class]]
        ? [now timeIntervalSinceDate:lastCheck]
        : kUpdateCheckInterval;
    double delay = kUpdateCheckInterval - elapsed;
    NSDate *nextRetry = [defaults objectForKey:kNextRetryKey];
    if ([nextRetry isKindOfClass:[NSDate class]]) {
        double retryRemaining = [nextRetry timeIntervalSinceDate:now];
        if (retryRemaining > delay) delay = retryRemaining;
    }
    if (delay < 60.0) delay = 60.0;

    uint64_t leewaySec = (uint64_t)(delay * 0.1);
    if (leewaySec < 10) leewaySec = 10;
    if (leewaySec > 900) leewaySec = 900;

    _updateTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_time_t wall = dispatch_walltime(NULL, (int64_t)(delay * (double)NSEC_PER_SEC));
    dispatch_source_set_timer(_updateTimer, wall, DISPATCH_TIME_FOREVER, leewaySec * NSEC_PER_SEC);
    dispatch_source_set_event_handler(_updateTimer, ^{
        [self handoffToUIWithArg:"--check-update-bg"];
    });
    dispatch_resume(_updateTimer);
}

- (void)bluetoothConnected:(IOBluetoothUserNotification *)note device:(IOBluetoothDevice *)device {
    (void)note;
    if (_handingOff) return;
    if (matchesSupportedBuds(device)) {
        [self handoffToUIWithArg:NULL];
    }
}

- (void)run {
    _lockFD = acquireInstanceLock(1000);
    if (_lockFD < 0) _exit(0);

    [self setupSignals];

    @autoreleasepool {
        if ([[NSUserDefaults standardUserDefaults] boolForKey:kAlwaysShowKey]) {
            [self handoffToUIWithArg:NULL];
        }

        // Register for connect notifications BEFORE scanning paired devices so an earbuds
        // connection arriving during startup can never slip through the gap.
        _connectNote = [IOBluetoothDevice registerForConnectNotifications:self
                                                                 selector:@selector(bluetoothConnected:device:)];

        NSArray *paired = [IOBluetoothDevice pairedDevices];
        for (IOBluetoothDevice *dev in paired) {
            if ([dev isConnected] && matchesSupportedBuds(dev)) {
                [self handoffToUIWithArg:NULL];
            }
        }

        [self setupControlSocket];
        [self scheduleUpdateCheck];
    }

    malloc_zone_pressure_relief(NULL, 0);
    CFRunLoopRun();
    [self shutdown];
}

@end

int main(void) {
    @autoreleasepool {
        HeadlessWatcher *watcher = [HeadlessWatcher new];
        [watcher run];
    }
    return 0;
}
