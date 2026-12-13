#import "../utils.h"
#import "../../litehook/src/litehook.h"
#include "Dyld.h"
#include <crt_externs.h>
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;
extern bool LCStealthIsHiddenPath(const char *path);
extern kern_return_t litehook_unprotect(vm_address_t addr, vm_size_t size);

static const char *const hiddenVariables[] = {
    "LC_HOME_PATH", "LP_HOME_PATH", "LC_GLOBAL_TWEAKS_FOLDER", "LC_JITLESS_TEST_LOADED", "DYLD_INSERT_LIBRARIES"
};
static NSString *hostBundlePath;
static char *(*originalGetenv)(const char *) = getenv;
static NSDictionary *(*originalEnvironment)(id, SEL);
static char **guestEnviron;
static bool hideLiveContainerEnabled;
static BOOL (*originalFileExistsAtPath)(id, SEL, NSString *);
static int (*originalStat)(const char *, struct stat *);
static int (*originalLstat)(const char *, struct stat *);
static int (*originalAccess)(const char *, int);
static FILE *(*originalFopen)(const char *, const char *);

static const char *const jailbreakPaths[] = {
    "/Applications/Cydia.app", "/Library/MobileSubstrate/MobileSubstrate.dylib", "/User/Applications/",
    "/bin/bash", "/usr/sbin/sshd", "/etc/apt", "/private/var/lib/apt/", "/private/jailbreak.txt",
    "/panguaxe", "/panguaxe.installed", "/xuanyuansword", "/xuanyuansword.installed"
};

static BOOL isJailbreakPath(const char *path) {
    if (!path || LCStealthIsHiddenPath(path)) return YES;
    for (NSUInteger i = 0; i < sizeof(jailbreakPaths) / sizeof(*jailbreakPaths); i++) {
        if (!strcmp(path, jailbreakPaths[i])) return YES;
    }
    return NO;
}

static void rebindGuestConstFunctionPointer(const mach_header_u *header, void *replacee, void *replacement) {
    unsigned long sectionSize = 0;
    uint8_t *sectionStart = getsectiondata((const struct mach_header_64 *)header, "__DATA_CONST", "__const", &sectionSize);
    void **pointers = (void **)sectionStart;
    for (NSUInteger i = 0; i < sectionSize / sizeof(*pointers); i++) {
        if (pointers[i] != replacee) continue;
        kern_return_t kr = litehook_unprotect((vm_address_t)&pointers[i], sizeof(*pointers));
#if __arm64__
        bool needsTPRORevert = false;
        if (kr != KERN_SUCCESS) {
            assert(os_tpro_is_supported());
            os_thread_self_restrict_tpro_to_rw();
            needsTPRORevert = true;
            kr = litehook_unprotect((vm_address_t)&pointers[i], sizeof(*pointers));
        }
#endif
        if (kr != KERN_SUCCESS) continue;
        pointers[i] = ptrauth_strip(replacement, ptrauth_key_function_pointer);
#if __arm64__
        if (needsTPRORevert) os_thread_self_restrict_tpro_to_ro();
#endif
    }
}

static BOOL isHostCaller(const void *caller) {
    Dl_info info = {};
    if (!dladdr(caller, &info) || !info.dli_fname) return NO;
    const char *path = info.dli_fname;
    if (!strncmp(path, "/private/", 9)) path += 8;
    const char *prefix = hostBundlePath.fileSystemRepresentation;
    return !strncmp(path, prefix, strlen(prefix));
}

static BOOL isHiddenDyldVariable(const char *name, const char *val) {
    if (!name || strncmp(name, "DYLD_", 5) != 0 || !val) return NO;
    return strstr(val, "LiveContainer") != NULL || strstr(val, "TweakLoader") != NULL || strstr(val, "/Tweaks/") != NULL;
}

static BOOL isHiddenEnvironmentEntry(const char *entry) {
    if (!entry) return NO;
    for (NSUInteger i = 0; i < sizeof(hiddenVariables) / sizeof(*hiddenVariables); i++) {
        size_t nameLength = strlen(hiddenVariables[i]);
        if (!strncmp(entry, hiddenVariables[i], nameLength) && entry[nameLength] == '=') return YES;
    }
    const char *separator = strchr(entry, '=');
    if (!separator || strncmp(entry, "DYLD_", 5)) return NO;
    NSString *value = @(separator + 1);
    return [value containsString:@"LiveContainer"] || [value containsString:@"TweakLoader"] || [value containsString:@"/Tweaks/"];
}

static char **buildGuestEnviron(void) {
    char **original = environ;
    NSUInteger count = 0;
    while (original[count]) count++;
    char **filtered = calloc(count + 1, sizeof(*filtered));
    NSUInteger visible = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (!isHiddenEnvironmentEntry(original[i])) filtered[visible++] = original[i];
    }
    return filtered;
}

static char *hookGetenv(const char *name) {
    if (!name) return originalGetenv(name);
    for (NSUInteger i = 0; i < sizeof(hiddenVariables) / sizeof(*hiddenVariables); i++) {
        if (!strcmp(name, hiddenVariables[i]) && !isHostCaller(__builtin_return_address(0))) return NULL;
    }
    char *val = originalGetenv(name);
    if (val && !isHostCaller(__builtin_return_address(0)) && isHiddenDyldVariable(name, val)) {
        return NULL;
    }
    return val;
}

static NSDictionary *hookEnvironment(id self, SEL selector) {
    NSDictionary *environment = originalEnvironment(self, selector);
    if (isHostCaller(__builtin_return_address(0))) return environment;
    NSMutableDictionary *filtered = environment.mutableCopy;
    for (NSUInteger i = 0; i < sizeof(hiddenVariables) / sizeof(*hiddenVariables); i++) {
        [filtered removeObjectForKey:@(hiddenVariables[i])];
    }
    for (NSString *key in filtered.allKeys) {
        NSString *val = filtered[key];
        if ([key hasPrefix:@"DYLD_"] &&
            ([val containsString:@"LiveContainer"] || [val containsString:@"TweakLoader"] || [val containsString:@"/Tweaks/"])) {
            [filtered removeObjectForKey:key];
        }
    }
    return filtered.copy;
}

static BOOL hookFileExistsAtPath(id self, SEL selector, NSString *path) {
    if (path.length && isJailbreakPath(path.fileSystemRepresentation)) return NO;
    return originalFileExistsAtPath(self, selector, path);
}

static int hookStat(const char *path, struct stat *buffer) {
    if (isJailbreakPath(path)) {
        errno = ENOENT;
        return -1;
    }
    return originalStat(path, buffer);
}

static int hookLstat(const char *path, struct stat *buffer) {
    if (isJailbreakPath(path)) {
        errno = ENOENT;
        return -1;
    }
    return originalLstat(path, buffer);
}

static int hookAccess(const char *path, int mode) {
    if (isJailbreakPath(path)) {
        errno = ENOENT;
        return -1;
    }
    return originalAccess(path, mode);
}

static FILE *hookFopen(const char *path, const char *mode) {
    if (isJailbreakPath(path)) {
        errno = ENOENT;
        return NULL;
    }
    return originalFopen(path, mode);
}

char **LCGuestEnviron(void) {
    if (!hideLiveContainerEnabled) return environ;
    if (!guestEnviron) guestEnviron = buildGuestEnviron();
    return guestEnviron;
}

void EnvironmentGuestHooksInit(bool hideLiveContainer) {
    if (!hideLiveContainer) return;
    NSString *bundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByResolvingSymlinksInPath;
    if ([bundlePath.pathExtension isEqualToString:@"appex"]) {
        bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    }
    hostBundlePath = [bundlePath stringByAppendingString:@"/"];
    if ([hostBundlePath hasPrefix:@"/private/"]) hostBundlePath = [hostBundlePath substringFromIndex:8];
    hideLiveContainerEnabled = hideLiveContainer;

    guestEnviron = buildGuestEnviron();
    // Preserve the real environment for LC and its bundled helpers, including TweakLoader.
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, getenv, hookGetenv, nil);

    Method fileExistsMethod = class_getInstanceMethod(NSFileManager.class, @selector(fileExistsAtPath:));
    originalFileExistsAtPath = (void *)method_getImplementation(fileExistsMethod);
    method_setImplementation(fileExistsMethod, (IMP)hookFileExistsAtPath);

    Method method = class_getInstanceMethod(NSProcessInfo.class, @selector(environment));
    originalEnvironment = (void *)method_getImplementation(method);
    method_setImplementation(method, (IMP)hookEnvironment);
    Class swiftProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if (swiftProcessInfo) {
        // Match the existing arguments hook: Swift reads the same environment as ObjC.
        if (!class_addMethod(swiftProcessInfo, @selector(environment), (IMP)hookEnvironment, method_getTypeEncoding(method))) {
            method_setImplementation(class_getInstanceMethod(swiftProcessInfo, @selector(environment)), (IMP)hookEnvironment);
        }
    }
}

void LCGuestEnvironRebind(const void *guestHeader) {
    if (!hideLiveContainerEnabled || !guestHeader) return;
    const mach_header_u *header = (const mach_header_u *)guestHeader;
    // Guest code loading the imported _environ symbol reads the address of libSystem's
    // environ variable from its GOT. Point that slot at a resident LC variable instead.
    litehook_rebind_symbol(header, (void *)_NSGetEnviron(), &guestEnviron, nil);
    litehook_rebind_symbol(header, stat, hookStat, nil);
    litehook_rebind_symbol(header, lstat, hookLstat, nil);
    litehook_rebind_symbol(header, access, hookAccess, nil);
    litehook_rebind_symbol(header, fopen, hookFopen, nil);

    // Imported C functions also live in __DATA_CONST,__const function-pointer tables.
    rebindGuestConstFunctionPointer(header, getenv, hookGetenv);
    rebindGuestConstFunctionPointer(header, _dyld_image_count, hook_dyld_image_count);
    rebindGuestConstFunctionPointer(header, _dyld_get_image_header, hook_dyld_get_image_header);
    rebindGuestConstFunctionPointer(header, _dyld_get_image_vmaddr_slide, hook_dyld_get_image_vmaddr_slide);
    rebindGuestConstFunctionPointer(header, _dyld_get_image_name, hook_dyld_get_image_name);
    rebindGuestConstFunctionPointer(header, dlsym, hook_dlsym);
    rebindGuestConstFunctionPointer(header, stat, hookStat);
    rebindGuestConstFunctionPointer(header, lstat, hookLstat);
    rebindGuestConstFunctionPointer(header, access, hookAccess);
    rebindGuestConstFunctionPointer(header, fopen, hookFopen);
}
