#import "../utils.h"
#import "../../litehook/src/litehook.h"
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

extern char **environ;

static const char *const hiddenVariables[] = {
    "LC_HOME_PATH", "LP_HOME_PATH", "LC_GLOBAL_TWEAKS_FOLDER", "LC_JITLESS_TEST_LOADED", "DYLD_INSERT_LIBRARIES"
};
static NSString *hostBundlePath;
static char *(*originalGetenv)(const char *) = getenv;
static NSDictionary *(*originalEnvironment)(id, SEL);
static char **guestEnviron;
static bool hideLiveContainerEnabled;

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

    // Preserve the real environment for LC and its bundled helpers, including TweakLoader.
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, getenv, hookGetenv, nil);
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
