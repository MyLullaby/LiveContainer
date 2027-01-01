#import "../utils.h"
#import "../../litehook/src/litehook.h"
#import "LCGlobalRebind.h"
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

static const char *const hiddenVariables[] = {
    "LC_HOME_PATH", "LP_HOME_PATH", "LC_GLOBAL_TWEAKS_FOLDER", "LC_JITLESS_TEST_LOADED", "DYLD_INSERT_LIBRARIES"
};
static NSString *hostBundlePath;
static char *(*originalGetenv)(const char *) = NULL;
static NSDictionary *(*originalEnvironment)(id, SEL);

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

static char *hookGetenv(const char *name) {
    if (!originalGetenv) return NULL;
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

void EnvironmentGuestHooksInit(bool hideLiveContainer) {
    if (!hideLiveContainer) return;
    NSString *bundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByResolvingSymlinksInPath;
    if ([bundlePath.pathExtension isEqualToString:@"appex"]) {
        bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    }
    hostBundlePath = [bundlePath stringByAppendingString:@"/"];
    if ([hostBundlePath hasPrefix:@"/private/"]) hostBundlePath = [hostBundlePath substringFromIndex:8];

    // Preserve the real environment for LC and its bundled helpers, including TweakLoader.
    void *libSystem = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOLOAD);
    void *symGetenv = libSystem ? dlsym(libSystem, "getenv") : NULL;
    if (!symGetenv) {
        symGetenv = dlsym(RTLD_DEFAULT, "getenv");
    }
    originalGetenv = (char *(*)(const char *))symGetenv;
    if (originalGetenv) {
        LCGlobalRebindAdd((void *)originalGetenv, (void *)hookGetenv, NULL);
    }
    // shortcut: API queries only; migrate host state before hiding direct environ access.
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
