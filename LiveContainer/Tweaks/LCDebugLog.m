#import "LCDebugLog.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import <Security/SecBase.h>
#import <UIKit/UIKit.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static const unsigned long long LCMaxLogBytes = 50ULL * 1024ULL * 1024ULL;
static const unsigned long long LCTrimTargetBytes = 40ULL * 1024ULL * 1024ULL;
static const NSUInteger LCDefaultPreviewBytes = 512U * 1024U;
static const size_t LCStreamChunkBytes = 256U * 1024U;
static const off_t LCMaxIncrementalSyncBytes = 2LL * 1024LL * 1024LL;

static NSString *const LCUnifiedLogFilename = @"livecontainer.log";
static NSString *const LCLogGenerationFilename = @"log.gen";
static NSString *const LCSyncStateFilename = @"sync.state";
static NSString *const LCSyncLockFilename = @"sync.lock";
static NSString *const LCSyncStagingFilename = @"sync.staging";
static NSString *const LCDeviceIDFilename = @"device.id";
static NSString *const LCICloudLogsFolderName = @"_LCLogs";
static NSString *const LCICloudStorageBookmarkKey = @"LCICloudStorageBookmark";

typedef struct {
    uint64_t generation;
    int64_t offset;
} LCSyncState;

static NSURL *g_iCloudSyncRootURL = nil;
static BOOL g_ownsSecurityScope = NO;
static NSString *g_iCloudFileName = nil;
static NSString *g_launchDeviceName = nil;
static NSDate *g_lastSyncDate = nil;
static NSString *g_lastSyncError = nil;
static dispatch_block_t g_pendingSyncBlock = nil;

static id LCDebugSyncLock(void) {
    static NSObject *lockObj;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lockObj = [[NSObject alloc] init];
    });
    return lockObj;
}

static dispatch_queue_t LCDebugSyncQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        queue = dispatch_queue_create("com.livecontainer.debuglog.sync", attr);
    });
    return queue;
}

static NSURL *LCDebugDirectory(void) {
    return [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer/DebugLogs" isDirectory:YES];
}

static NSURL *LCDebugFileURL(NSString *filename) {
    return [LCDebugDirectory() URLByAppendingPathComponent:filename isDirectory:NO];
}

static int LCOpenFileWithLock(NSString *filename, int flags, BOOL blockingLock) {
    NSURL *directory = LCDebugDirectory();
    if (!directory) return -1;
    struct stat info;
    if ((stat(directory.fileSystemRepresentation, &info) != 0 || !S_ISDIR(info.st_mode)) &&
        ![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil]) {
        return -1;
    }
    NSURL *url = [directory URLByAppendingPathComponent:filename isDirectory:NO];
    int fd = open(url.fileSystemRepresentation, flags | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        return -1;
    }
    int lockOp = blockingLock ? LOCK_EX : (LOCK_EX | LOCK_NB);
    if (flock(fd, lockOp) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int LCOpenDebugLog(NSString *filename) {
    return LCOpenFileWithLock(filename, O_CREAT | O_RDWR | O_APPEND, YES);
}

static BOOL LCWriteAll(int fd, const char *bytes, size_t length) {
    size_t written = 0;
    while (written < length) {
        ssize_t count = write(fd, bytes + written, length - written);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return NO;
        written += (size_t)count;
    }
    return YES;
}

static BOOL LCPWriteAll(int fd, const char *bytes, size_t length, off_t offset) {
    size_t written = 0;
    while (written < length) {
        ssize_t count = pwrite(fd, bytes + written, length - written, offset + (off_t)written);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return NO;
        written += (size_t)count;
    }
    return YES;
}

static ssize_t LCPReadRetry(int fd, void *buffer, size_t length, off_t offset) {
    ssize_t count;
    do {
        count = pread(fd, buffer, length, offset);
    } while (count < 0 && errno == EINTR);
    return count;
}

static uint64_t LCReadLogGenerationLocked(void) {
    NSURL *url = LCDebugFileURL(LCLogGenerationFilename);
    if (!url) return 1;
    int fd = open(url.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return 1;
    uint64_t gen = 0;
    ssize_t n = LCPReadRetry(fd, &gen, sizeof(gen), 0);
    if (n != (ssize_t)sizeof(gen) || gen == 0) {
        gen = 1;
        LCPWriteAll(fd, (const char *)&gen, sizeof(gen), 0);
    }
    close(fd);
    return gen;
}

static uint64_t LCBumpLogGenerationLocked(void) {
    NSURL *url = LCDebugFileURL(LCLogGenerationFilename);
    if (!url) return 1;
    int fd = open(url.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return 1;
    uint64_t gen = 0;
    ssize_t n = LCPReadRetry(fd, &gen, sizeof(gen), 0);
    if (n != (ssize_t)sizeof(gen) || gen == 0) {
        gen = 1;
    }
    gen += 1;
    LCPWriteAll(fd, (const char *)&gen, sizeof(gen), 0);
    close(fd);
    return gen;
}

static LCSyncState LCReadSyncState(void) {
    LCSyncState state = {0, 0};
    NSURL *url = LCDebugFileURL(LCSyncStateFilename);
    if (!url) return state;
    int fd = open(url.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return state;
    ssize_t n = LCPReadRetry(fd, &state, sizeof(state), 0);
    close(fd);
    if (n != (ssize_t)sizeof(state)) {
        state.generation = 0;
        state.offset = 0;
    }
    return state;
}

static void LCWriteSyncState(uint64_t generation, off_t offset) {
    NSURL *url = LCDebugFileURL(LCSyncStateFilename);
    if (!url) return;
    int fd = open(url.fileSystemRepresentation, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return;
    LCSyncState state = {generation, (int64_t)offset};
    LCPWriteAll(fd, (const char *)&state, sizeof(state), 0);
    close(fd);
}

static BOOL LCIsValidDeviceShortID(NSString *value) {
    if (value.length < 6 || value.length > 16) {
        return NO;
    }
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar ch = [value characterAtIndex:i];
        BOOL valid = (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z');
        if (!valid) {
            return NO;
        }
    }
    return YES;
}

static NSString *LCReadOrCreateDeviceShortID(void) {
    int fd = LCOpenFileWithLock(LCDeviceIDFilename, O_CREAT | O_RDWR, YES);
    if (fd < 0) {
        return nil;
    }
    char buffer[32];
    ssize_t n = LCPReadRetry(fd, buffer, sizeof(buffer) - 1, 0);
    if (n > 0) {
        buffer[n] = '\0';
        NSString *raw = [NSString stringWithUTF8String:buffer];
        NSString *existing = [[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
        if (LCIsValidDeviceShortID(existing)) {
            close(fd);
            return existing;
        }
    }
    uint8_t bytes[3];
    arc4random_buf(bytes, sizeof(bytes));
    NSString *generated = [NSString stringWithFormat:@"%02x%02x%02x", bytes[0], bytes[1], bytes[2]];
    const char *utf8 = generated.UTF8String;
    BOOL saved = (utf8 != NULL && ftruncate(fd, 0) == 0 && LCPWriteAll(fd, utf8, strlen(utf8), 0));
    close(fd);
    return saved ? generated : nil;
}

static NSString *LCSanitizeLogFileName(NSString *rawName, NSString * _Nullable deviceID) {
    NSString *baseName = @"LiveContainer";
    if ([rawName isKindOfClass:NSString.class] && rawName.length > 0) {
        NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"];
        NSCharacterSet *controls = NSCharacterSet.controlCharacterSet;
        NSCharacterSet *whitespace = NSCharacterSet.whitespaceAndNewlineCharacterSet;
        NSMutableString *result = [NSMutableString stringWithCapacity:rawName.length];
        BOOL lastWasDash = NO;
        for (NSUInteger i = 0; i < rawName.length; i++) {
            unichar ch = [rawName characterAtIndex:i];
            if ([controls characterIsMember:ch] || [invalid characterIsMember:ch] || [whitespace characterIsMember:ch]) {
                if (!lastWasDash && result.length > 0) {
                    [result appendString:@"-"];
                    lastWasDash = YES;
                }
                continue;
            }
            [result appendFormat:@"%C", ch];
            lastWasDash = (ch == '-');
        }
        NSString *trimmed = [result stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@".- "]];
        if (trimmed.length > 0) {
            baseName = trimmed;
        }
    }
    if (deviceID.length > 0) {
        return [NSString stringWithFormat:@"%@-%@.log", baseName, deviceID];
    }
    return [baseName stringByAppendingString:@".log"];
}

static void LCCaptureDeviceLogFileNameIfNeeded(void) {
    __block NSString *name;
    @synchronized(LCDebugSyncLock()) {
        if (g_iCloudFileName.length > 0) {
            return;
        }
        name = g_launchDeviceName;
    }
    if (!name) {
        if (NSThread.isMainThread) {
            name = UIDevice.currentDevice.name;
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{
                name = UIDevice.currentDevice.name;
            });
        }
    }
    NSString *deviceID = LCReadOrCreateDeviceShortID();
    if (deviceID.length == 0) {
        return;
    }
    NSString *fileName = LCSanitizeLogFileName(name, deviceID);
    @synchronized(LCDebugSyncLock()) {
        if (g_iCloudFileName.length == 0) {
            g_iCloudFileName = fileName;
            g_launchDeviceName = nil;
        }
    }
}

// Memory-safe in-place rolling trim (256 KB buffer, no large heap allocations).
// Caller MUST hold LOCK_EX on fd.
static BOOL LCTrimLogInPlaceLocked(int fd, off_t currentSize) {
    off_t keepStart = currentSize > (off_t)LCTrimTargetBytes ? (currentSize - (off_t)LCTrimTargetBytes) : 0;
    off_t readOffset = keepStart;

    if (keepStart > 0) {
        char scanBuf[4096];
        off_t scanPos = keepStart;
        BOOL foundNewline = NO;
        while (scanPos < currentSize && (scanPos - keepStart) < (off_t)(1024 * 1024)) {
            size_t toRead = (size_t)MIN((off_t)sizeof(scanBuf), currentSize - scanPos);
            ssize_t n = LCPReadRetry(fd, scanBuf, toRead, scanPos);
            if (n <= 0) break;
            char *nl = memchr(scanBuf, '\n', (size_t)n);
            if (nl) {
                readOffset = scanPos + (off_t)(nl - scanBuf) + 1;
                foundNewline = YES;
                break;
            }
            scanPos += n;
        }
        if (!foundNewline) {
            readOffset = keepStart;
        }
    }
    if (readOffset > currentSize) {
        readOffset = currentSize;
    }

    char *buffer = malloc(LCStreamChunkBytes);
    if (!buffer) {
        return NO;
    }

    off_t writeOffset = 0;
    while (readOffset < currentSize) {
        size_t toRead = (size_t)MIN((off_t)LCStreamChunkBytes, currentSize - readOffset);
        ssize_t n = LCPReadRetry(fd, buffer, toRead, readOffset);
        if (n <= 0) {
            free(buffer);
            return NO;
        }
        if (!LCPWriteAll(fd, buffer, (size_t)n, writeOffset)) {
            free(buffer);
            return NO;
        }
        readOffset += n;
        writeOffset += n;
    }
    free(buffer);

    if (ftruncate(fd, writeOffset) != 0) {
        return NO;
    }
    lseek(fd, 0, SEEK_END);
    LCBumpLogGenerationLocked();
    return YES;
}

static void LCScheduleICloudSync(NSTimeInterval delaySeconds) {
    @synchronized(LCDebugSyncLock()) {
        if (!g_iCloudSyncRootURL) {
            return;
        }
        if (g_pendingSyncBlock) {
            dispatch_block_cancel(g_pendingSyncBlock);
            g_pendingSyncBlock = nil;
        }
        dispatch_block_t block = dispatch_block_create(0, ^{
            @synchronized(LCDebugSyncLock()) {
                g_pendingSyncBlock = nil;
            }
            [LCDebugLog syncToICloudNow:nil];
        });
        g_pendingSyncBlock = block;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)), LCDebugSyncQueue(), block);
    }
}

static BOOL LCStreamCopyFD(int srcFD, int dstFD, off_t *copiedBytesOut) {
    char *buffer = malloc(LCStreamChunkBytes);
    if (!buffer) {
        return NO;
    }
    off_t readOffset = 0;
    off_t total = 0;
    while (YES) {
        ssize_t n = LCPReadRetry(srcFD, buffer, LCStreamChunkBytes, readOffset);
        if (n < 0) {
            free(buffer);
            return NO;
        }
        if (n == 0) {
            break;
        }
        if (!LCWriteAll(dstFD, buffer, (size_t)n)) {
            free(buffer);
            return NO;
        }
        readOffset += n;
        total += n;
    }
    free(buffer);
    if (copiedBytesOut) *copiedBytesOut = total;
    return YES;
}

static void LCSetSyncResult(BOOL success, NSString *errorMessage) {
    @synchronized(LCDebugSyncLock()) {
        if (success) {
            g_lastSyncDate = NSDate.date;
            g_lastSyncError = nil;
        } else {
            g_lastSyncError = errorMessage;
        }
    }
}

static BOOL LCPerformICloudSync(BOOL forced, NSError **errorOut) {
    NSURL *rootURL = nil;
    NSString *fileName = nil;
    @synchronized(LCDebugSyncLock()) {
        rootURL = g_iCloudSyncRootURL;
        fileName = g_iCloudFileName;
    }
    if (!rootURL) {
        if (forced && errorOut) {
            *errorOut = [NSError errorWithDomain:NSCocoaErrorDomain
                                            code:NSFileNoSuchFileError
                                        userInfo:@{NSLocalizedDescriptionKey: @"尚未在设置中绑定外部 iCloud 文件夹。"}];
        }
        return NO;
    }
    if (fileName.length == 0) {
        LCCaptureDeviceLogFileNameIfNeeded();
        @synchronized(LCDebugSyncLock()) {
            fileName = g_iCloudFileName ?: @"LiveContainer.log";
        }
    }

    int syncLockFD = LCOpenFileWithLock(LCSyncLockFilename, O_CREAT | O_RDWR, forced);
    if (syncLockFD < 0) {
        if (!forced && errno == EWOULDBLOCK) {
            return YES;
        }
        NSString *msg = @"无法获取日志同步锁。";
        LCSetSyncResult(NO, msg);
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    BOOL result = NO;
    NSError *syncError = nil;

    do {
        NSURL *logsDir = [rootURL URLByAppendingPathComponent:LCICloudLogsFolderName isDirectory:YES];
        if (![NSFileManager.defaultManager createDirectoryAtURL:logsDir withIntermediateDirectories:YES attributes:nil error:&syncError]) {
            break;
        }
        NSURL *targetURL = [logsDir URLByAppendingPathComponent:fileName isDirectory:NO];

        int logFD = LCOpenDebugLog(LCUnifiedLogFilename);
        if (logFD < 0) {
            syncError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"无法打开本地统一日志文件。"}];
            break;
        }
        uint64_t currentGen = LCReadLogGenerationLocked();
        struct stat localStat;
        off_t localSize = (fstat(logFD, &localStat) == 0) ? localStat.st_size : 0;
        close(logFD);

        LCSyncState state = LCReadSyncState();
        struct stat targetStat;
        BOOL targetExists = (stat(targetURL.fileSystemRepresentation, &targetStat) == 0);
        off_t targetSize = targetExists ? targetStat.st_size : -1;

        if (localSize == 0 && (!targetExists || targetSize == 0)) {
            LCWriteSyncState(currentGen, 0);
            result = YES;
            break;
        }

        if (state.generation == currentGen && state.offset == localSize && targetExists && targetSize == localSize) {
            result = YES;
            break;
        }

        // Fast path: incremental append when generation matches and delta is small.
        if (state.generation == currentGen &&
            state.offset > 0 &&
            state.offset < localSize &&
            (localSize - state.offset) <= LCMaxIncrementalSyncBytes &&
            targetExists &&
            targetSize == state.offset) {
            NSMutableData *deltaData = nil;
            uint64_t verifiedGen = 0;
            int readFD = LCOpenDebugLog(LCUnifiedLogFilename);
            if (readFD >= 0) {
                verifiedGen = LCReadLogGenerationLocked();
                struct stat st2;
                if (verifiedGen == currentGen && fstat(readFD, &st2) == 0 && st2.st_size >= localSize) {
                    size_t deltaLen = (size_t)(localSize - state.offset);
                    deltaData = [NSMutableData dataWithLength:deltaLen];
                    size_t got = 0;
                    while (got < deltaLen) {
                        ssize_t n = LCPReadRetry(readFD, (char *)deltaData.mutableBytes + got, deltaLen - got, state.offset + (off_t)got);
                        if (n <= 0) {
                            deltaData = nil;
                            break;
                        }
                        got += (size_t)n;
                    }
                }
                close(readFD);
            }

            if (deltaData) {
                __block BOOL writeOK = NO;
                __block NSError *innerError = nil;
                NSError *coordError = nil;
                NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
                [coordinator coordinateWritingItemAtURL:targetURL options:0 error:&coordError byAccessor:^(NSURL *newURL) {
                    int dstFD = open(newURL.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CLOEXEC, 0644);
                    if (dstFD < 0) {
                        innerError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"无法追加写入 iCloud 日志文件。"}];
                        return;
                    }
                    writeOK = LCWriteAll(dstFD, deltaData.bytes, deltaData.length);
                    if (!writeOK) {
                        innerError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"追加写入 iCloud 日志失败。"}];
                    }
                    close(dstFD);
                }];
                if (writeOK && !coordError && !innerError) {
                    LCWriteSyncState(verifiedGen, localSize);
                    result = YES;
                    break;
                }
                // Fall back to full rewrite only if append target diverged; otherwise report coordinator error.
                if (coordError || innerError) {
                    syncError = coordError ?: innerError;
                    break;
                }
            }
        }

        // Full streaming mirror via local staging file so livecontainer.log lock is released before FileProvider I/O.
        NSURL *stagingURL = LCDebugFileURL(LCSyncStagingFilename);
        int stagingFD = open(stagingURL.fileSystemRepresentation, O_CREAT | O_TRUNC | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (stagingFD < 0) {
            syncError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"无法创建日志同步临时文件。"}];
            break;
        }
        uint64_t snapshotGen = 0;
        off_t copiedBytes = 0;
        BOOL stagedOK = NO;
        int srcFD = LCOpenDebugLog(LCUnifiedLogFilename);
        if (srcFD >= 0) {
            snapshotGen = LCReadLogGenerationLocked();
            stagedOK = LCStreamCopyFD(srcFD, stagingFD, &copiedBytes);
            close(srcFD);
        }
        if (!stagedOK) {
            close(stagingFD);
            syncError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"复制本地日志到临时文件失败。"}];
            break;
        }

        __block BOOL mirrorOK = NO;
        __block NSError *innerError = nil;
        NSError *coordError = nil;
        NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        [coordinator coordinateWritingItemAtURL:targetURL options:NSFileCoordinatorWritingForReplacing error:&coordError byAccessor:^(NSURL *newURL) {
            NSURL *parentDir = newURL.URLByDeletingLastPathComponent;
            NSString *tmpName = [NSString stringWithFormat:@".%@.tmp", newURL.lastPathComponent];
            NSURL *tmpURL = [parentDir URLByAppendingPathComponent:tmpName isDirectory:NO];
            int tmpFD = open(tmpURL.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
            if (tmpFD < 0) {
                innerError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"无法创建 iCloud 日志临时文件。"}];
                return;
            }
            BOOL copied = LCStreamCopyFD(stagingFD, tmpFD, NULL);
            close(tmpFD);
            if (!copied) {
                unlink(tmpURL.fileSystemRepresentation);
                innerError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"写入 iCloud 日志临时文件失败。"}];
                return;
            }
            if (rename(tmpURL.fileSystemRepresentation, newURL.fileSystemRepresentation) != 0) {
                unlink(tmpURL.fileSystemRepresentation);
                innerError = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: @"替换 iCloud 日志文件失败。"}];
                return;
            }
            mirrorOK = YES;
        }];
        close(stagingFD);
        unlink(stagingURL.fileSystemRepresentation);

        if (mirrorOK && !coordError && !innerError) {
            LCWriteSyncState(snapshotGen, copiedBytes);
            result = YES;
        } else {
            syncError = coordError ?: innerError ?: [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:@{NSLocalizedDescriptionKey: @"同步日志到 iCloud 失败。"}];
        }
    } while (NO);

    close(syncLockFD);
    LCSetSyncResult(result, syncError.localizedDescription);
    if (!result && errorOut) {
        *errorOut = syncError;
    }
    return result;
}

static NSString *LCReadTail(NSString *filename, NSUInteger maxBytes) {
    int fd = LCOpenDebugLog(filename);
    if (fd < 0) return @"无法读取共享诊断日志。";
    struct stat info;
    NSMutableData *data = [NSMutableData new];
    BOOL truncatedHead = NO;
    if (fstat(fd, &info) == 0 && info.st_size > 0) {
        off_t fileSize = info.st_size;
        off_t startOffset = 0;
        if ((unsigned long long)fileSize > (unsigned long long)maxBytes) {
            startOffset = fileSize - (off_t)maxBytes;
            truncatedHead = YES;
        }
        size_t toRead = (size_t)(fileSize - startOffset);
        data.length = toRead;
        size_t got = 0;
        while (got < toRead) {
            ssize_t count = LCPReadRetry(fd, (char *)data.mutableBytes + got, toRead - got, startOffset + (off_t)got);
            if (count <= 0) {
                data.length = got;
                break;
            }
            got += (size_t)count;
        }
    }
    close(fd);
    if (data.length == 0) {
        return @"";
    }
    if (truncatedHead) {
        const char *bytes = data.bytes;
        const char *nl = memchr(bytes, '\n', data.length);
        if (nl && (size_t)(nl - bytes + 1) < data.length) {
            data = [[data subdataWithRange:NSMakeRange((NSUInteger)(nl - bytes + 1), data.length - (NSUInteger)(nl - bytes + 1))] mutableCopy];
        }
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"日志内容无法解码，请清空后重试。";
}

static NSString *LCFilterLines(NSString *text, NSArray<NSString *> *markers) {
    if (text.length == 0) return @"";
    NSMutableArray<NSString *> *matched = [NSMutableArray array];
    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        for (NSString *marker in markers) {
            if ([line containsString:marker]) {
                [matched addObject:line];
                break;
            }
        }
    }];
    return [matched componentsJoinedByString:@"\n"];
}

static void LCClearFileIfExists(NSString *filename) {
    int fd = LCOpenDebugLog(filename);
    if (fd >= 0) {
        ftruncate(fd, 0);
        close(fd);
    }
}

static NSData *LCLogLine(NSDate *date, NSString *host, NSString *guest, NSString *category, NSString *message) {
    if (message.length > 8192) {
        message = [[message substringWithRange:[message rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 8192)]] stringByAppendingString:@"…[truncated]"];
    }
    NSString *line = [NSString stringWithFormat:@"%@ [%@] host=%@ guest=%@ pid=%d %@\n",
                      date,
                      category ?: @"General",
                      host ?: @"unknown",
                      guest ?: @"library",
                      getpid(),
                      message ?: @""];
    return [line dataUsingEncoding:NSUTF8StringEncoding];
}

static void LCAppendLogData(NSData *data) {
    if (!data.length) return;

    int fd = LCOpenDebugLog(LCUnifiedLogFilename);
    if (fd < 0) {
        NSLog(@"%@", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
        return;
    }
    struct stat info;
    if (fstat(fd, &info) == 0 && (unsigned long long)(info.st_size + (off_t)data.length) > LCMaxLogBytes) {
        LCTrimLogInPlaceLocked(fd, info.st_size);
    }
    if (!LCWriteAll(fd, data.bytes, data.length)) {
        NSLog(@"%@", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    }
    close(fd);
    LCScheduleICloudSync(2.5);
}

static void LCAppendLog(NSString *category, NSString *message) {
    LCAppendLogData(LCLogLine(NSDate.date, NSUserDefaults.lcAppUrlScheme, NSUserDefaults.lcGuestAppId, category, message));
}

// Keep the local writer separate from potentially slow iCloud transfers. Only
// this serial queue touches the batch. Capture timestamps and identity on the caller.
static NSMutableData *LCLaunchBatch;
static char LCLaunchQueueKey;

static dispatch_queue_t LCLaunchLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        queue = dispatch_queue_create("com.livecontainer.debuglog.launch", attr);
        dispatch_queue_set_specific(queue, &LCLaunchQueueKey, &LCLaunchQueueKey, NULL);
    });
    return queue;
}

static void LCWriteLaunchBatch(void) {
    NSData *batch = LCLaunchBatch;
    LCLaunchBatch = nil;
    if (batch.length) LCAppendLogData(batch);
}

void LCLaunchLog(NSString *category, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (NSUserDefaults.isLiveProcess || NSUserDefaults.isSideStore) {
        LCAppendLog(category, message);
        return;
    }
    NSDate *date = NSDate.date;
    NSString *host = [NSUserDefaults.lcAppUrlScheme copy];
    NSString *guest = [NSUserDefaults.lcGuestAppId copy];
    NSString *label = [category copy];
    dispatch_async(LCLaunchLogQueue(), ^{
        NSData *line = LCLogLine(date, host, guest, label, message);
        if (!line.length) return;
        if (LCLaunchBatch.length + line.length > 64 * 1024) LCWriteLaunchBatch();
        if (!LCLaunchBatch) {
            LCLaunchBatch = [NSMutableData data];
            // A read, clear or explicit flush can close this batch before the timer fires.
            __weak NSMutableData *scheduledBatch = LCLaunchBatch;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC), LCLaunchLogQueue(), ^{
                if (scheduledBatch == LCLaunchBatch) LCWriteLaunchBatch();
            });
        }
        [LCLaunchBatch appendData:line];
    });
}

@implementation LCDebugLog

+ (void)flushLaunchLogs {
    if (dispatch_get_specific(&LCLaunchQueueKey)) {
        LCWriteLaunchBatch();
    } else {
        dispatch_sync(LCLaunchLogQueue(), ^{ LCWriteLaunchBatch(); });
    }
}

+ (BOOL)isEnabled {
    return YES;
}

+ (BOOL)setLoggingEnabled:(BOOL)enabled {
    return YES;
}

+ (NSString *)readLogs {
    return [self readLogsWithMaxBytes:LCDefaultPreviewBytes];
}

+ (NSString *)readLogsWithMaxBytes:(NSUInteger)maxBytes {
    [self flushLaunchLogs];
    return LCReadTail(LCUnifiedLogFilename, maxBytes);
}

+ (BOOL)clearLogs {
    [self flushLaunchLogs];
    int fd = LCOpenDebugLog(LCUnifiedLogFilename);
    if (fd < 0) return NO;
    BOOL success = (ftruncate(fd, 0) == 0);
    if (success) {
        LCBumpLogGenerationLocked();
    }
    close(fd);
    LCClearFileIfExists(@"debug.log");
    LCClearFileIfExists(@"keychain.log");
    LCClearFileIfExists(@"cloudkit.log");
    if (success) {
        LCScheduleICloudSync(0.2);
    }
    return success;
}

+ (NSString *)readKeychainLogs {
    return LCFilterLines([self readLogs], @[@"[LCKeychain]", @"[Keychain]", @"[KeychainShadow]"]);
}

+ (BOOL)clearKeychainLogs {
    return [self clearLogs];
}

+ (NSString *)readCloudKitLogs {
    return LCFilterLines([self readLogs], @[@"[CloudKit]"]);
}

+ (BOOL)clearCloudKitLogs {
    return [self clearLogs];
}

+ (unsigned long long)logFileSize {
    [self flushLaunchLogs];
    NSURL *url = LCDebugFileURL(LCUnifiedLogFilename);
    if (!url) return 0;
    struct stat info;
    if (stat(url.fileSystemRepresentation, &info) != 0 || info.st_size < 0) {
        return 0;
    }
    return (unsigned long long)info.st_size;
}

+ (unsigned long long)maxLogFileSize {
    return LCMaxLogBytes;
}

+ (nullable NSURL *)logFileURL {
    [self flushLaunchLogs];
    return LCDebugFileURL(LCUnifiedLogFilename);
}

+ (void)configureICloudSyncRootURL:(nullable NSURL *)rootURL {
    // Snapshot the device name before entering the guest. The first sync can
    // resolve the on-disk device ID without a round trip to the main queue.
    if (rootURL && !NSUserDefaults.isLiveProcess && !NSUserDefaults.isSideStore && NSThread.isMainThread) {
        NSString *name = UIDevice.currentDevice.name;
        @synchronized(LCDebugSyncLock()) {
            if (!g_iCloudFileName) g_launchDeviceName = name;
        }
    } else if (rootURL) {
        LCCaptureDeviceLogFileNameIfNeeded();
    }
    @synchronized(LCDebugSyncLock()) {
        BOOL preserveExisting = NO;
        if (rootURL && g_iCloudSyncRootURL) {
            NSString *existingPath = g_iCloudSyncRootURL.URLByStandardizingPath.path;
            NSString *newPath = rootURL.URLByStandardizingPath.path;
            preserveExisting = (existingPath.length > 0 && newPath.length > 0 && [existingPath isEqualToString:newPath]);
        }
        if (!preserveExisting) {
            if (g_ownsSecurityScope && g_iCloudSyncRootURL) {
                [g_iCloudSyncRootURL stopAccessingSecurityScopedResource];
            }
            g_ownsSecurityScope = NO;
            g_iCloudSyncRootURL = rootURL;
            if (!rootURL) {
                g_lastSyncError = nil;
            }
        }
    }
    if (rootURL) {
        LCScheduleICloudSync(0.5);
    }
}

+ (void)refreshICloudSyncFromHostDefaults {
    LCCaptureDeviceLogFileNameIfNeeded();
    NSData *bookmark = [NSUserDefaults.standardUserDefaults dataForKey:LCICloudStorageBookmarkKey];
    if (![bookmark isKindOfClass:NSData.class] || bookmark.length == 0) {
        @synchronized(LCDebugSyncLock()) {
            if (g_ownsSecurityScope && g_iCloudSyncRootURL) {
                [g_iCloudSyncRootURL stopAccessingSecurityScopedResource];
            }
            g_ownsSecurityScope = NO;
            g_iCloudSyncRootURL = nil;
            g_lastSyncError = nil;
        }
        return;
    }

    BOOL stale = NO;
    NSError *error = nil;
    NSURL *resolved = [NSURL URLByResolvingBookmarkData:bookmark
                                                options:0
                                          relativeToURL:nil
                                    bookmarkDataIsStale:&stale
                                                  error:&error];
    BOOL accessed = resolved ? [resolved startAccessingSecurityScopedResource] : NO;
    @synchronized(LCDebugSyncLock()) {
        if (g_ownsSecurityScope && g_iCloudSyncRootURL) {
            [g_iCloudSyncRootURL stopAccessingSecurityScopedResource];
        }
        if (resolved && accessed) {
            g_iCloudSyncRootURL = resolved;
            g_ownsSecurityScope = YES;
            g_lastSyncError = nil;
        } else {
            g_iCloudSyncRootURL = nil;
            g_ownsSecurityScope = NO;
            g_lastSyncError = error.localizedDescription ?: @"外部 iCloud 文件夹授权已失效";
        }
    }
    if (resolved && accessed) {
        LCScheduleICloudSync(0.5);
    }
}

+ (BOOL)syncToICloudNow:(NSError * _Nullable * _Nullable)error {
    [self flushLaunchLogs];
    return LCPerformICloudSync(YES, error);
}

+ (nullable NSString *)iCloudSyncTargetDescription {
    @synchronized(LCDebugSyncLock()) {
        if (!g_iCloudSyncRootURL) {
            return nil;
        }
        NSString *folderName = g_iCloudSyncRootURL.lastPathComponent.length > 0 ? g_iCloudSyncRootURL.lastPathComponent : g_iCloudSyncRootURL.path;
        NSString *fileName = g_iCloudFileName.length > 0 ? g_iCloudFileName : @"LiveContainer.log";
        return [NSString stringWithFormat:@"%@/%@/%@", folderName, LCICloudLogsFolderName, fileName];
    }
}

+ (nullable NSDate *)lastICloudSyncDate {
    @synchronized(LCDebugSyncLock()) {
        return g_lastSyncDate;
    }
}

+ (nullable NSString *)lastICloudSyncError {
    @synchronized(LCDebugSyncLock()) {
        return g_lastSyncError;
    }
}

+ (void)recordMessage:(NSString *)message category:(NSString *)category {
    LCAppendLog(category, message);
}

@end

void LCDebugLogMessage(NSString *category, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    LCAppendLog(category, message);
}

void LCKeychainLogMessage(NSString *operation, NSString *itemClass, int status, NSString *reason) {
    if (status == errSecSuccess || status == errSecItemNotFound || status == errSecDuplicateItem) return;
    LCAppendLog(@"LCKeychain",
                [NSString stringWithFormat:@"op=%@ class=%@ status=%d reason=%@", operation, itemClass, status, reason]);
}

void LCCloudKitLogMessage(NSString *api, NSString * _Nullable detail) {
    static NSMutableSet<NSString *> *seenKeys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        seenKeys = [NSMutableSet set];
    });
    NSString *key = [NSString stringWithFormat:@"%@|%@", api ?: @"", detail ?: @""];
    @synchronized(seenKeys) {
        if ([seenKeys containsObject:key] || seenKeys.count >= 256) {
            return;
        }
        [seenKeys addObject:key];
    }

    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *displayName = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"api=%@", api ?: @"unknown"]];
    if ([displayName isKindOfClass:NSString.class] && displayName.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"app=%@", displayName]];
    }
    if (detail.length > 0) {
        [parts addObject:detail];
    }
    [parts addObject:@"status=unsupported-blocked"];
    NSString *message = [parts componentsJoinedByString:@" "];

    LCAppendLog(@"CloudKit", message);
    NSLog(@"[LC][CloudKit] %@", message);
}
