#import "HotspotBackend.h"
#import "HotspotIPC.h"
#import "LocationAuthorization.h"
#ifndef AA_TESTING
#import <AppKit/AppKit.h>
#endif
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

@implementation AATarget
@end
@implementation AAConnectionInfo
@end
@implementation AANetwork
@end

typedef enum { AADiscovering, AAActivating, AAAssociating, AACompleted } AAOperationState;
static AARequest request;
static AALease lease;
static int statusFD = -1;
static atomic_bool finished;

static void AAFinish(AAOutcome outcome) __attribute__((noreturn));
static void AAFinish(AAOutcome outcome) {
    if (!atomic_exchange(&finished, true) && statusFD >= 0) {
        unsigned char frame[AA_RESULT_SIZE];
        AAEncodeResult(outcome, frame);
        (void)send(statusFD, frame, sizeof(frame), MSG_DONTWAIT);
    }
    _exit(outcome);
}

static void AAGate(void) {
    if (AANow() >= request.deadline) AAFinish(AATimedOut);
    struct pollfd pfd = { .fd = statusFD, .events = POLLIN };
    int ready;
    do { ready = poll(&pfd, 1, 0); } while (ready < 0 && errno == EINTR);
    if (ready != 0) AAFinish(AACancelled);
    if (getuid() != lease.uid || geteuid() != lease.uid || getgid() != getegid() || !AALeaseMatches(&lease))
        AAFinish(AASessionUnavailable);
}

static void *AAWatchLifetime(void *unused) {
    (void)unused;
    for (;;) {
        uint64_t now = AANow();
        if (now >= request.deadline) AAFinish(AATimedOut);
        uint64_t milliseconds = (request.deadline - now + 999999) / 1000000;
        int timeout = milliseconds > INT_MAX ? INT_MAX : (int)milliseconds;
        struct pollfd pfd = { .fd = statusFD, .events = POLLIN };
        int ready = poll(&pfd, 1, timeout);
        if (ready > 0 || (ready < 0 && errno != EINTR)) AAFinish(AACancelled);
    }
}
@interface AAOperation : NSObject
@property AAOperationState state;
@property(strong) id<AAHotspotBackend> backend;
@property(strong) AATarget *target;
@property NSUInteger discoveryVersion;
- (void)start;
@end

@implementation AAOperation
- (void)finish:(AAOutcome)outcome {
    self.state = AACompleted;
    [self.backend stopDiscovery];
    AAFinish(outcome);
}

- (void)found:(NSArray<AATarget *> *)targets {
    if (self.state != AADiscovering) return;
    AAGate();
    if (![targets isKindOfClass:[NSArray class]]) { [self finish:AAUnsupported]; return; }
    NSString *name = [NSString stringWithUTF8String:request.deviceName];
    AATarget *match = nil;
    for (AATarget *target in targets) {
        if (![target isKindOfClass:[AATarget class]] || ![target.name isKindOfClass:[NSString class]] ||
            ![target.identifier isKindOfClass:[NSString class]] || target.name.length == 0 ||
            target.identifier.length == 0 || !target.handle) { [self finish:AAUnsupported]; return; }
        if (![target.name isEqualToString:name]) continue;
        if (match) { [self finish:AAAmbiguousTarget]; return; }
        match = target;
    }
    self.target = match;
    NSUInteger version = ++self.discoveryVersion;
    if (!match) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self.state != AADiscovering || version != self.discoveryVersion) return;
        AAGate();
        if (request.mode == AACheck) { [self finish:AARequestFinished]; return; }
        self.state = AAActivating;
        [self.backend stopDiscovery];
        AAGate();
        [self.backend activate:self.target completion:^(AAConnectionInfo *info) {
            if (self.state != AAActivating) return;
            AAGate();
            if (![info isKindOfClass:[AAConnectionInfo class]] ||
                ![info.name isKindOfClass:[NSString class]] || ![info.password isKindOfClass:[NSString class]] ||
                ![info.channel isKindOfClass:[NSNumber class]] || info.name.length == 0 ||
                [info.name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 32 ||
                [info.name rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound ||
                [info.password lengthOfBytesUsingEncoding:NSUTF8StringEncoding] < 8 ||
                [info.password lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 63 ||
                info.channel.doubleValue != info.channel.integerValue ||
                info.channel.integerValue < 1 || info.channel.integerValue > 233) { [self finish:AAFailed]; return; }
            self.state = AAAssociating;
            AAGate();
            BOOL scanFailed = NO;
            NSArray<AANetwork *> *networks = [self.backend scan:info failed:&scanFailed];
            AAGate();
            if (scanFailed || ![networks isKindOfClass:[NSArray class]] || networks.count != 1 ||
                ![networks.firstObject isKindOfClass:[AANetwork class]] ||
                !networks.firstObject.secured || !networks.firstObject.handle) { [self finish:AAFailed]; return; }
            AAGate();
            BOOL associated = [self.backend associate:networks.firstObject info:info];
            AAGate();
            [self finish:associated ? AARequestFinished : AAFailed];
        }];
    });
}

- (void)start {
    AAGate();
    self.state = AADiscovering;
    self.backend = AAMakeBackend();
    if (![self.backend startDiscovery:^(NSArray<AATarget *> *targets) { [self found:targets]; }]) {
        [self finish:AAUnsupported];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.state == AADiscovering) { AAGate(); [self finish:AATargetMissing]; }
    });
}
@end

static BOOL AALockInstance(int *lockFD) {
    *lockFD = openat(lease.fd, AA_LOCK_NAME, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    struct stat held, named;
    return *lockFD >= 0 && fstat(*lockFD, &held) == 0 && held.st_nlink == 1 &&
        AAPrivateFile(&held, lease.uid, S_IFREG) && flock(*lockFD, LOCK_EX | LOCK_NB) == 0 &&
        fstatat(lease.fd, AA_LOCK_NAME, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
        named.st_ino == held.st_ino && named.st_dev == held.st_dev && AALeaseMatches(&lease);
}

static BOOL AARemoveSocket(const struct stat *expected) {
    struct stat info;
    if (fstatat(lease.fd, AA_SOCKET_NAME, &info, AT_SYMLINK_NOFOLLOW) != 0) return errno == ENOENT;
    if (!AAPrivateFile(&info, lease.uid, S_IFSOCK) ||
        (expected && (expected->st_ino != info.st_ino || expected->st_dev != info.st_dev))) return NO;
    return AALeaseMatches(&lease) && unlinkat(lease.fd, AA_SOCKET_NAME, 0) == 0;
}

static void AAServe(const char *path) {
    if (!AAOpenLease(path, &lease) || lease.uid != getuid()) AAFinish(AASessionUnavailable);
    int lockFD;
    if (!AALockInstance(&lockFD)) AAFinish(AASessionUnavailable);
    (void)lockFD;
    if (!AARemoveSocket(NULL)) AAFinish(AASessionUnavailable);
    char socketPath[sizeof(((struct sockaddr_un *)0)->sun_path)];
    if (!AASocketPath(&lease, socketPath, sizeof(socketPath))) AAFinish(AAInvalidRequest);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0 || !AASetSocketFlags(listener)) AAFinish(AAFailed);
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    strlcpy(address.sun_path, AA_SOCKET_NAME, sizeof(address.sun_path));
    if (fchdir(lease.fd) != 0) AAFinish(AASessionUnavailable);
    umask(077);
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(listener, 1) != 0)
        AAFinish(AAFailed);
    struct stat socketInfo;
    if (fstatat(lease.fd, AA_SOCKET_NAME, &socketInfo, AT_SYMLINK_NOFOLLOW) != 0 ||
        !AAPrivateFile(&socketInfo, lease.uid, S_IFSOCK) || !AALeaseMatches(&lease)) AAFinish(AASessionUnavailable);
    for (;;) {
        struct pollfd pfd = { .fd = listener, .events = POLLIN };
        int ready = poll(&pfd, 1, -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) AAFinish(AAFailed);
        int client = accept(listener, NULL, NULL);
        if (client < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (client < 0 || !AASetSocketFlags(client)) AAFinish(AAFailed);
        uid_t peer;
        gid_t group;
        if (getpeereid(client, &peer, &group) != 0) { close(client); continue; }
#ifdef AA_TESTING_ALLOW_USER_CLIENT
        if (peer != getuid()) { close(client); continue; }
#else
        if (peer != 0) { close(client); continue; }
#endif
        statusFD = client;
        uint64_t handshake = AANow() + 2 * AA_NSEC;
        unsigned char header[AA_REQUEST_SIZE];
        size_t nameLength;
        if (!AAReadBytes(client, header, sizeof(header), handshake, 0) ||
            !AADecodeRequest(header, &request, &nameLength)) AAFinish(AAInvalidRequest);
        if (request.deadline < handshake) handshake = request.deadline;
        if (!AAReadBytes(client, request.deviceName, nameLength, handshake, 0)) AAFinish(AAInvalidRequest);
        request.deviceName[nameLength] = '\0';
        if (strlen(request.deviceName) != nameLength || !AANameValid(request.deviceName)) AAFinish(AAInvalidRequest);
        if (request.uid != lease.uid || request.device != lease.device || request.inode != lease.inode ||
            !AALeaseMatches(&lease)) AAFinish(AASessionUnavailable);
        close(listener);
        if (!AARemoveSocket(&socketInfo)) AAFinish(AASessionUnavailable);
        pthread_t watcher;
        if (pthread_create(&watcher, NULL, AAWatchLifetime, NULL) != 0) AAFinish(AAFailed);
        @autoreleasepool {
            AAGate();
#ifndef AA_TESTING
            [NSApplication sharedApplication];
#endif
            AAObserveAuthorization(request.deadline, ^(BOOL allowed) {
                AAGate();
                if (!allowed) AAFinish(AASessionUnavailable);
                AAOperation *operation = [AAOperation new];
                [operation start];
            });
#ifndef AA_TESTING
            [NSApp run];
#else
            dispatch_main();
#endif
        }
        AAFinish(AAFailed);
    }
}

int main(int argc, const char *argv[]) {
    if (getuid() == 0 || geteuid() == 0 || getuid() != geteuid() || getgid() != getegid()) _exit(AASessionUnavailable);
    atomic_init(&finished, false);
    signal(SIGPIPE, SIG_IGN);
#ifndef AA_TESTING
    int quiet = open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (quiet < 0 || dup2(quiet, STDOUT_FILENO) < 0 || dup2(quiet, STDERR_FILENO) < 0) _exit(AAFailed);
    close(quiet);
#endif
    if (argc == 3 && strcmp(argv[1], "--serve") == 0) AAServe(argv[2]);
    if (argc != 1) _exit(AAInvalidRequest);
    @autoreleasepool {
#ifndef AA_TESTING
        [NSApplication sharedApplication];
#endif
        AARequestAuthorizationForUser();
#ifndef AA_TESTING
        [NSApp run];
#else
        dispatch_main();
#endif
    }
    _exit(AAFailed);
}
