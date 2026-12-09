//
//  Dead10ccFix.m
//  LiveContainer
//
//  Created by s s on 2025/5/21.
//
#include <sys/xattr.h>
#include "utils.h"
#include <unistd.h>
#include "./libproc.h"
#include <sys/stat.h>
#include <sys/xattr.h>
#include "./proc_info.h"
#include <fcntl.h>
#include <spawn.h>
#include <dlfcn.h>
@import Foundation;

//extern int _sqlite3_lockstate(const char *path, int pid);

static const int kDead10ccMaxBackgroundRescans = 3;

@interface Dead10ccFix : NSObject
@property(nonatomic) BOOL methodInited;
@property(nonatomic) int deboundeToken;
@property(nonatomic) int backgroundRescanCount;
- (void)handleAppDidEnterBackground:(NSNotification *)notification;
- (void)handleAppDidBecomeActive:(NSNotification *)notification;
- (void)handleAppDidEnterBackgroundReal;
- (void)_handleTaskCompletionAndTerminate:(id)arg1;
@end
@interface UIApplication : NSObject
@property (nonatomic, readonly) NSTimeInterval backgroundTimeRemaining;
+ (instancetype)sharedApplication;
- (int)applicationState;
@end

Dead10ccFix* fix = nil;

void initDead10ccFix(void) {
    fix = [[Dead10ccFix alloc] init];

    if(NSUserDefaults.isLiveProcess) {
        [NSNotificationCenter.defaultCenter addObserver:fix selector:@selector(handleAppDidEnterBackground:) name:NSExtensionHostDidEnterBackgroundNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:fix selector:@selector(handleAppDidBecomeActive:) name:NSExtensionHostDidBecomeActiveNotification object:nil];
    } else if (NSUserDefaults.isSharedApp) {
        [NSNotificationCenter.defaultCenter addObserver:fix selector:@selector(handleAppDidEnterBackground:) name:@"UIApplicationDidEnterBackgroundNotification" object:nil];
        [NSNotificationCenter.defaultCenter addObserver:fix selector:@selector(handleAppDidBecomeActive:) name:@"UIApplicationDidBecomeActiveNotification" object:nil];
    } else {
        // Private container fallback so SQLite/file locks are also exempted from 0xdead10cc on suspend.
        [NSNotificationCenter.defaultCenter addObserver:fix selector:@selector(handleAppDidEnterBackground:) name:@"UIApplicationDidEnterBackgroundNotification" object:nil];
        [NSNotificationCenter.defaultCenter addObserver:fix selector:@selector(handleAppDidBecomeActive:) name:@"UIApplicationDidBecomeActiveNotification" object:nil];
    }
}




@implementation Dead10ccFix

- (void)handleAppDidEnterBackgroundReal {
    NSSet* locks = [self _lock_lockedFilePathsIgnoring:[NSMutableSet set]];
    for(NSString* path in locks) {
        unsigned char value = 0x01;

        int result = setxattr([path UTF8String], "com.apple.runningboard.can-suspend-locked", &value, sizeof(value), 0, 0);
        if (result != 0) {
            NSLog(@"[LC] Dead10ccFix: setxattr failed for %@: %s", path, strerror(errno));
        }
    }
}

// https://gist.github.com/JJTech0130/07e2458df592faad1d2ba72283a0ca50
- (NSMutableSet *)_lock_lockedFilePathsIgnoring: (NSMutableSet *)ignoring {
    int pid = getpid();
    int pidinfo_size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (pidinfo_size <= 0) {
        return nil;
    }

    void *pidinfo = malloc(pidinfo_size);
    if (!pidinfo) {
        return nil;
    }
    pidinfo_size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, pidinfo, pidinfo_size);
    if (pidinfo_size <= 0) {
        free(pidinfo);
        return nil;
    }

    NSMutableSet *openFilePaths = [NSMutableSet set];

    if (pidinfo_size >= (int)sizeof(struct proc_fdinfo)) {
        uint64_t count = (uint64_t)pidinfo_size / sizeof(struct proc_fdinfo);
        struct proc_fdinfo *fdinfo = (struct proc_fdinfo *)pidinfo;

        for (uint64_t i = 0; i < count; i++) {
            struct proc_fdinfo *entry = &fdinfo[i];
            if (entry->proc_fdtype == PROX_FDTYPE_VNODE) {
                struct vnode_fdinfowithpath vnodeinfo = {0};
                int vnodeinfo_size = proc_pidfdinfo(pid, entry->proc_fd, PROC_PIDFDVNODEPATHINFO, &vnodeinfo, sizeof(vnodeinfo));
                if (vnodeinfo_size <= 0 || vnodeinfo_size < (int)sizeof(vnodeinfo)) {
                    continue;
                }

                size_t pathlen = strnlen(vnodeinfo.pvip.vip_path, sizeof(vnodeinfo.pvip.vip_path));
                if (pathlen == 0 || pathlen == sizeof(vnodeinfo.pvip.vip_path)) {
                    continue;
                }

                NSString *path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:vnodeinfo.pvip.vip_path length:pathlen];
                if (path == nil) {
                    continue;
                }

                path = [path stringByStandardizingPath];
                [openFilePaths addObject:path];
            }
        }
    }
    free(pidinfo);

    NSMutableSet *lockedFilePaths = [NSMutableSet set];

    for (NSString *path in openFilePaths) {
        char *path_c = (char *)[path UTF8String];
        struct stat statbuf;
        if (stat(path_c, &statbuf) != 0) {
            // _rbs_process_log with %{public}@ Could not stat %{public}@: %{public}s
            NSLog(@"Could not stat %@: %s", path, strerror(errno));
            continue;
        }

        if ((statbuf.st_mode & S_IFMT) != S_IFREG) {
            // _rbs_process_log with %{public}@ Not checking lock on special file: %{public}@
//            NSLog(@"Not checking lock on special file: %@", path);
            continue;
        }

        for (NSString *ignoringPath in ignoring) {
            if ([path hasPrefix:ignoringPath]) {
                // _rbs_process_log with %{public}@: Ignoring file %{public}@ because it is in an allowed path:  %{public}@
//                NSLog(@"Ignoring file %@ because it is in an allowed path: %@", path, ignoringPath);
                continue;
            }
        }

        if ([path hasSuffix:@"-shm"] || [path hasSuffix:@"-wal"] || [path hasSuffix:@"-journal"]) {
            // _rbs_process_log with %{public}@ Ignoring SQLite journal file: %{public}@
//            NSLog(@"Ignoring SQLite journal file: %@", path);
            continue;
        }

        if (getxattr(path_c, "com.apple.runningboard.can-suspend-locked", NULL, 0, 0, 0) == 1) {
            char value;
            getxattr(path_c, "com.apple.runningboard.can-suspend-locked", &value, sizeof(value), 0, 0);
            if (value != 0) {
                // _rbs_process_log with %{public}@ Ignoring file with can-suspend-locked: %{public}@
//                NSLog(@"Ignoring file with can-suspend-locked: %@", path);
                continue;
            }
        }
        static int (*sqlite3LockStateFn)(char*, int) = NULL;
        static dispatch_once_t lockStateOnce;
        dispatch_once(&lockStateOnce, ^{
            sqlite3LockStateFn = (int (*)(char*, int))dlsym(RTLD_DEFAULT, "_sqlite3_lockstate");
        });
        int sqlite_lock = sqlite3LockStateFn ? sqlite3LockStateFn(path_c, pid) : -1;
        // Mark unlocked SQLite databases too: the guest keeps writing in the background and may lock
        // them after this scan. Once marked, later scans skip them via the xattr check above.

        if (sqlite_lock == 0 || sqlite_lock == 1) {
            [lockedFilePaths addObject:path];
        } else {
            int fd = open(path_c, O_RDONLY | O_NOCTTY);
            if (fd < 0) {
                continue;
            }

            struct flock fl;
            memset(&fl, 0, sizeof(fl));
            fl.l_type = F_WRLCK;
            fl.l_pid = pid;

            int lock = fcntl(fd, F_GETLKPID, &fl);
            close(fd);
            if (lock == -1) {
                continue;
            }

            if ((fl.l_type &~ F_UNLCK) == 1) {
                [lockedFilePaths addObject:path];
            }
        }
    }

    return lockedFilePaths;
}

- (void)handleAppDidBecomeActive:(NSNotification *)notification {
    dispatch_block_t activeBlock = ^{
        self.deboundeToken += 1;
        self.backgroundRescanCount = 0;
    };
    if ([NSThread isMainThread]) {
        activeBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), activeBlock);
    }
}

- (void)handleAppDidEnterBackground:(NSNotification *)notification {
    dispatch_block_t handleBlock = ^{
        self.backgroundRescanCount = 0;
        if(!self->_methodInited) {
            self->_methodInited = YES;
            // hack: steal -[UIApplication _handleTaskCompletionAndTerminate:]
            Class class = NSClassFromString(@"UIApplication");
            SEL sel = @selector(_handleTaskCompletionAndTerminate:);
            Method method = class_getInstanceMethod(class, sel);
            if (method) {
                class_addMethod(Dead10ccFix.class, sel, method_getImplementation(method), method_getTypeEncoding(method));
            }
        }
        // Mark files as soon as we enter background; waiting until background tasks finish races with suspension.
        [self handleAppDidEnterBackgroundReal];
        // this will call _UIApplicationCallWhenBackgroundTaskCountReachesZero which calls _terminateWithStatus: when no background tasks are left
        if ([self respondsToSelector:@selector(_handleTaskCompletionAndTerminate:)]) {
            [self _handleTaskCompletionAndTerminate:self];
        }
    };
    if ([NSThread isMainThread]) {
        handleBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), handleBlock);
    }
}

- (void)_terminateWithStatus:(int)status {
    [self handleAppDidEnterBackgroundReal];
    int appState = [[NSClassFromString(@"UIApplication") sharedApplication] applicationState];
    if (appState != 0 && self.backgroundRescanCount < kDead10ccMaxBackgroundRescans) {
        self.backgroundRescanCount += 1;
        int64_t delaySeconds = 2 * self.backgroundRescanCount;
        self.deboundeToken += 1;
        int curToken = self.deboundeToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delaySeconds * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (self.deboundeToken != curToken) {
                return;
            }
            if ([[NSClassFromString(@"UIApplication") sharedApplication] applicationState] == 0) {
                return;
            }
            if ([self respondsToSelector:@selector(_handleTaskCompletionAndTerminate:)]) {
                [self _handleTaskCompletionAndTerminate:self];
            } else {
                [self handleAppDidEnterBackgroundReal];
            }
        });
    }
}

- (BOOL)waitForBackgroundTaskCompletion {
    // Fake implementation from UIApplicationSceneTransitionContext for _handleTaskCompletionAndTerminate:
    return YES;
}

@end
