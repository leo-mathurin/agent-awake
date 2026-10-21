#include "HotspotIPC.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t connection = -1;
static uint64_t lifetimeDeadline;
static pid_t originalCaller;
static void AACancel(int number) {
    (void)number;
    if (connection >= 0) close(connection);
    _exit(AACancelled);
}
static int AAComplete(AAOutcome outcome) {
    if (connection >= 0) { close(connection); connection = -1; }
    const char *result = AAResult(outcome);
    (void)write(STDOUT_FILENO, result, strlen(result));
    return outcome;
}
static void *AAWatchClient(void *unused) {
    (void)unused;
    for (;;) {
        AAOutcome outcome = AARequestFinished;
        if (originalCaller <= 1 || getppid() != originalCaller) outcome = AACancelled;
        else if (AANow() >= lifetimeDeadline) outcome = AATimedOut;
        if (outcome != AARequestFinished) _exit(outcome);
        struct timespec delay = { .tv_nsec = 20 * 1000000 };
        nanosleep(&delay, NULL);
    }
}
static AAOutcome AAIOFailure(void) {
    if (errno == ETIMEDOUT) return AATimedOut;
    if (errno == ECANCELED) return AACancelled;
    return AASessionUnavailable;
}

int main(int argc, const char *argv[]) {
    pid_t caller = getppid();
    struct sigaction action = { .sa_handler = AACancel };
    sigemptyset(&action.sa_mask);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    signal(SIGPIPE, SIG_IGN);
    if (argc != 5 || (strcmp(argv[1], "connect") && strcmp(argv[1], "check")) ||
        strlen(argv[2]) > 255 || !AANameValid(argv[2])) return AAComplete(AAInvalidRequest);
    if (!argv[4][0]) return AAComplete(AAInvalidRequest);
    for (const char *p = argv[4]; *p; p++) if (*p < '0' || *p > '9') return AAComplete(AAInvalidRequest);
    errno = 0;
    unsigned long timeout = strtoul(argv[4], NULL, 10);
    if (errno || timeout < 1 || timeout > 20) return AAComplete(AAInvalidRequest);
    AARequest request = { .mode = strcmp(argv[1], "connect") == 0 ? AAConnect : AACheck,
        .deadline = AANow() + timeout * AA_NSEC };
    strlcpy(request.deviceName, argv[2], sizeof(request.deviceName));
#ifndef AA_TESTING_ALLOW_USER_CLIENT
    if (getuid() != 0 || geteuid() != 0) return AAComplete(AASessionUnavailable);
#endif
    lifetimeDeadline = request.deadline;
    originalCaller = caller;
    pthread_t watcher;
    if (pthread_create(&watcher, NULL, AAWatchClient, NULL) != 0) return AAComplete(AAFailed);
    AALease lease;
    if (!AAOpenLease(argv[3], &lease)) return AAComplete(AASessionUnavailable);
    request.uid = lease.uid;
    request.device = lease.device;
    request.inode = lease.inode;
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    if (!AASocketPath(&lease, path, sizeof(path))) return AAComplete(AAInvalidRequest);
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    strlcpy(address.sun_path, AA_SOCKET_NAME, sizeof(address.sun_path));
    if (fchdir(lease.fd) != 0) return AAComplete(AASessionUnavailable);
    if (!AALeaseMatches(&lease)) return AAComplete(AASessionUnavailable);
    struct stat socketInfo;
    if (fstatat(lease.fd, AA_SOCKET_NAME, &socketInfo, AT_SYMLINK_NOFOLLOW) != 0 ||
        !AAPrivateFile(&socketInfo, lease.uid, S_IFSOCK)) return AAComplete(AASessionUnavailable);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return AAComplete(AAFailed);
    connection = fd;
    if (!AASetSocketFlags(fd)) return AAComplete(AAFailed);
    int connected = connect(fd, (struct sockaddr *)&address, sizeof(address));
    if (connected < 0 && errno != EINPROGRESS) return AAComplete(AASessionUnavailable);
    if (connected < 0 && !AAWait(fd, POLLOUT, request.deadline, caller)) return AAComplete(AAIOFailure());
    int error = 0;
    socklen_t length = sizeof(error);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) != 0 || error != 0)
        return AAComplete(AASessionUnavailable);
    uid_t peer;
    gid_t group;
    if (getpeereid(connection, &peer, &group) != 0 || peer != lease.uid || !AALeaseMatches(&lease))
        return AAComplete(AASessionUnavailable);
    unsigned char header[AA_REQUEST_SIZE], result[AA_RESULT_SIZE];
    if (!AAEncodeRequest(&request, header)) return AAComplete(AAInvalidRequest);
    if (!AAWriteBytes(connection, header, sizeof(header), request.deadline, caller) ||
        !AAWriteBytes(connection, request.deviceName, strlen(request.deviceName), request.deadline, caller) ||
        !AAReadBytes(connection, result, sizeof(result), request.deadline, caller)) return AAComplete(AAIOFailure());
    AAOutcome outcome;
    if (!AADecodeResult(result, &outcome)) return AAComplete(AAFailed);
    unsigned char extra;
    if (!AAWait(connection, POLLIN, request.deadline, caller)) return AAComplete(AAIOFailure());
    if (recv(connection, &extra, 1, 0) != 0) return AAComplete(AAFailed);
    if (!AALeaseMatches(&lease)) return AAComplete(AASessionUnavailable);
    return AAComplete(outcome);
}
