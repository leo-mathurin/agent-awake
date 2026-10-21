#ifndef AA_HOTSPOT_IPC_H
#define AA_HOTSPOT_IPC_H
#include <stdbool.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/types.h>

#if defined(AA_TESTING_ALLOW_USER_CLIENT) && !defined(AA_TESTING)
#error User client tests require the isolated fake build
#endif

#define AA_NSEC 1000000000ULL
#define AA_REQUEST_SIZE 40
#define AA_RESULT_SIZE 8
#define AA_SOCKET_NAME ".hotspot.sock"
#define AA_LOCK_NAME ".hotspot.lock"

typedef enum {
    AARequestFinished = 0, AATargetMissing = 10, AAAmbiguousTarget,
    AASessionUnavailable, AAUnsupported, AAFailed, AATimedOut,
    AACancelled, AAInvalidRequest
} AAOutcome;

typedef enum { AACheck = 1, AAConnect = 2 } AARequestMode;
typedef struct {
    AARequestMode mode;
    char deviceName[256];
    uid_t uid;
    uint64_t device;
    uint64_t inode;
    uint64_t deadline;
} AARequest;

typedef struct {
    int fd;
    const char *path;
    uid_t uid;
    uint64_t device;
    uint64_t inode;
} AALease;

uint64_t AANow(void);
const char *AAResult(AAOutcome outcome);
bool AAOutcomeValid(unsigned outcome);
bool AAConsoleMatches(uid_t uid);
bool AAOpenLease(const char *path, AALease *lease);
bool AALeaseMatches(const AALease *lease);
bool AAPrivateFile(const struct stat *info, uid_t uid, mode_t type);
bool AASocketPath(const AALease *lease, char *path, size_t size);
bool AASetSocketFlags(int fd);
bool AAReadBytes(int fd, void *bytes, size_t size, uint64_t deadline, pid_t caller);
bool AAWriteBytes(int fd, const void *bytes, size_t size, uint64_t deadline, pid_t caller);
bool AAWait(int fd, short events, uint64_t deadline, pid_t caller);
bool AAEncodeRequest(const AARequest *request, unsigned char header[AA_REQUEST_SIZE]);
bool AADecodeRequest(const unsigned char header[AA_REQUEST_SIZE], AARequest *request, size_t *nameLength);
bool AANameValid(const char *name);
void AAEncodeResult(AAOutcome outcome, unsigned char frame[AA_RESULT_SIZE]);
bool AADecodeResult(const unsigned char frame[AA_RESULT_SIZE], AAOutcome *outcome);
#endif
