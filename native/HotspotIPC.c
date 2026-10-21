#include "HotspotIPC.h"
#include <CoreFoundation/CoreFoundation.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

uint64_t AANow(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) _exit(AAFailed);
    return (uint64_t)now.tv_sec * AA_NSEC + (uint64_t)now.tv_nsec;
}

bool AAOutcomeValid(unsigned outcome) {
    return outcome == AARequestFinished || (outcome >= AATargetMissing && outcome <= AAInvalidRequest);
}

const char *AAResult(AAOutcome outcome) {
    switch (outcome) {
        case AARequestFinished: return "request_finished\n";
        case AATargetMissing: return "target_missing\n";
        case AAAmbiguousTarget: return "ambiguous_target\n";
        case AASessionUnavailable: return "session_unavailable\n";
        case AAUnsupported: return "unsupported\n";
        case AAFailed: return "failed\n";
        case AATimedOut: return "timed_out\n";
        case AACancelled: return "cancelled\n";
        case AAInvalidRequest: return "invalid_request\n";
    }
    return "failed\n";
}

bool AAConsoleMatches(uid_t uid) {
#ifdef AA_TESTING
    (void)uid;
    const char *marker = getenv("AA_TEST_CONSOLE_MARKER");
    return !marker || access(marker, F_OK) == 0;
#else
    uid_t consoleUID = 0;
    CFStringRef name = SCDynamicStoreCopyConsoleUser(NULL, &consoleUID, NULL);
    bool valid = name && uid > 0 && consoleUID == uid &&
        !CFEqual(name, CFSTR("loginwindow")) && !CFEqual(name, CFSTR("_mbsetupuser"));
    if (name) CFRelease(name);
    return valid;
#endif
}

bool AAPrivateFile(const struct stat *info, uid_t uid, mode_t type) {
    return (info->st_mode & S_IFMT) == type && info->st_uid == uid &&
        !(info->st_mode & (S_IRWXG | S_IRWXO));
}

static int AAOpenDirectory(const char *path) {
    if (!path || path[0] != '/' || strlen(path) >= PATH_MAX) return -1;
    char copy[PATH_MAX];
    strlcpy(copy, path, sizeof(copy));
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;
    char *state = NULL;
    for (char *part = strtok_r(copy, "/", &state); part; part = strtok_r(NULL, "/", &state)) {
        if (strcmp(part, ".") == 0 || strcmp(part, "..") == 0) { close(fd); return -1; }
        int next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(fd);
        if (next < 0) return -1;
        fd = next;
    }
    return fd;
}

bool AAOpenLease(const char *path, AALease *lease) {
    int fd = AAOpenDirectory(path);
    struct stat info;
    if (fd < 0) return false;
    if (fstat(fd, &info) != 0 || info.st_uid == 0 || !AAPrivateFile(&info, info.st_uid, S_IFDIR) ||
        !AAConsoleMatches(info.st_uid)) { close(fd); return false; }
    *lease = (AALease){ .fd = fd, .path = path, .uid = info.st_uid,
        .device = (uint64_t)info.st_dev, .inode = (uint64_t)info.st_ino };
    return true;
}

bool AALeaseMatches(const AALease *lease) {
    AALease current;
    if (!AAOpenLease(lease->path, &current)) return false;
    struct stat held;
    bool valid = current.uid == lease->uid && current.device == lease->device && current.inode == lease->inode &&
        fstat(lease->fd, &held) == 0 && AAPrivateFile(&held, lease->uid, S_IFDIR) &&
        (uint64_t)held.st_dev == lease->device && (uint64_t)held.st_ino == lease->inode;
    close(current.fd);
    return valid;
}

bool AASocketPath(const AALease *lease, char *path, size_t size) {
    int length = snprintf(path, size, "%s/%s", lease->path, AA_SOCKET_NAME);
    return length > 0 && (size_t)length < size && (size_t)length < sizeof(((struct sockaddr_un *)0)->sun_path);
}

bool AASetSocketFlags(int fd) {
    int one = 1;
    return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) == 0;
}

bool AAWait(int fd, short events, uint64_t deadline, pid_t caller) {
    for (;;) {
        if (caller && (caller <= 1 || getppid() != caller)) { errno = ECANCELED; return false; }
        uint64_t now = AANow();
        if (now >= deadline) { errno = ETIMEDOUT; return false; }
        uint64_t ms = (deadline - now + 999999) / 1000000;
        int timeout = (int)(ms > 20 ? 20 : ms);
        struct pollfd pfd = { .fd = fd, .events = events };
        int ready = poll(&pfd, 1, timeout);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) return false;
        if (ready && (pfd.revents & (events | POLLHUP | POLLERR | POLLNVAL))) return true;
    }
}

bool AAReadBytes(int fd, void *bytes, size_t size, uint64_t deadline, pid_t caller) {
    size_t done = 0;
    while (done < size) {
        if (!AAWait(fd, POLLIN, deadline, caller)) return false;
        ssize_t count = recv(fd, (char *)bytes + done, size - done, 0);
        if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (count <= 0) { errno = ECONNRESET; return false; }
        done += (size_t)count;
    }
    return true;
}

bool AAWriteBytes(int fd, const void *bytes, size_t size, uint64_t deadline, pid_t caller) {
    size_t done = 0;
    while (done < size) {
        if (!AAWait(fd, POLLOUT, deadline, caller)) return false;
        ssize_t count = send(fd, (const char *)bytes + done, size - done, 0);
        if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (count <= 0) return false;
        done += (size_t)count;
    }
    return true;
}

static void AAPut(unsigned char *bytes, uint64_t value, size_t count) {
    for (size_t i = 0; i < count; i++) bytes[count - i - 1] = (unsigned char)(value >> (i * 8));
}
static uint64_t AAGet(const unsigned char *bytes, size_t count) {
    uint64_t value = 0;
    for (size_t i = 0; i < count; i++) value = (value << 8) | bytes[i];
    return value;
}

bool AANameValid(const char *name) {
    size_t length = strlen(name);
    if (length == 0 || length > 255) return false;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) if (*p < 32 || *p == 127) return false;
    CFStringRef string = CFStringCreateWithBytes(NULL, (const UInt8 *)name, length, kCFStringEncodingUTF8, false);
    if (!string) return false;
    CFRelease(string);
    return true;
}

bool AAEncodeRequest(const AARequest *request, unsigned char header[AA_REQUEST_SIZE]) {
    if (!AANameValid(request->deviceName)) return false;
    memset(header, 0, AA_REQUEST_SIZE);
    memcpy(header, "AAH1", 4);
    header[4] = 1;
    header[5] = (unsigned char)request->mode;
    AAPut(header + 6, strlen(request->deviceName), 2);
    AAPut(header + 8, request->uid, 4);
    AAPut(header + 12, request->device, 8);
    AAPut(header + 20, request->inode, 8);
    AAPut(header + 28, request->deadline, 8);
    return true;
}

bool AADecodeRequest(const unsigned char header[AA_REQUEST_SIZE], AARequest *request, size_t *nameLength) {
    if (memcmp(header, "AAH1", 4) || header[4] != 1 || (header[5] != AACheck && header[5] != AAConnect) ||
        AAGet(header + 36, 4) != 0) return false;
    *nameLength = (size_t)AAGet(header + 6, 2);
    if (*nameLength < 1 || *nameLength > 255) return false;
    *request = (AARequest){ .mode = header[5], .uid = (uid_t)AAGet(header + 8, 4),
        .device = AAGet(header + 12, 8), .inode = AAGet(header + 20, 8), .deadline = AAGet(header + 28, 8) };
    uint64_t now = AANow();
    return request->uid > 0 && request->deadline > now && request->deadline <= now + 20 * AA_NSEC;
}

void AAEncodeResult(AAOutcome outcome, unsigned char frame[AA_RESULT_SIZE]) {
    memcpy(frame, "AAR1", 4);
    frame[4] = 1;
    frame[5] = 0;
    AAPut(frame + 6, outcome, 2);
}
bool AADecodeResult(const unsigned char frame[AA_RESULT_SIZE], AAOutcome *outcome) {
    unsigned value = (unsigned)AAGet(frame + 6, 2);
    if (memcmp(frame, "AAR1", 4) || frame[4] != 1 || frame[5] != 0 || !AAOutcomeValid(value)) return false;
    *outcome = (AAOutcome)value;
    return true;
}
