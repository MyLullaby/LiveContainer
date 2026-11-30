//
//  LCPluginPathRedirect.m
//  LiveContainer
//
//  Redirects hardcoded jailbreak resource paths (e.g. /Library/Application Support/...
//  and /var/jb/Library/...) and bundle identifiers recorded in LCPluginPathRedirects.plist
//  to their installed locations inside the guest .app bundle.
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "utils.h"
#import "Tweaks.h"

static NSArray<NSArray<NSString *> *> *gPathRedirects = nil;
static NSDictionary<NSString *, NSString *> *gIdentifierRedirects = nil;

static NSString *LCPluginNormalizePrefix(NSString *path) {
    if (![path isKindOfClass:NSString.class] || path.length == 0) return nil;
    NSString *p = path;
    while (p.length > 1 && [p hasSuffix:@"/"]) {
        p = [p substringToIndex:p.length - 1];
    }
    if ([p hasPrefix:@"/private/"]) {
        p = [p substringFromIndex:8];
    }
    if (![p hasPrefix:@"/"] || p.length <= 1) return nil;
    return p;
}

static NSString *LCPluginRedirectPath(NSString *path) {
    if (!path || path.length < 2 || !gPathRedirects.count) {
        return path;
    }
    if ([path characterAtIndex:0] != '/') {
        return path;
    }

    NSString *candidate = path;
    if ([candidate hasPrefix:@"/private/"]) {
        candidate = [candidate substringFromIndex:8];
    }
    while (candidate.length > 1 && [candidate hasSuffix:@"/"]) {
        candidate = [candidate substringToIndex:candidate.length - 1];
    }

    for (NSArray<NSString *> *entry in gPathRedirects) {
        NSString *from = entry[0];
        NSString *fromSlash = entry[1];
        NSString *to = entry[2];
        if ([candidate isEqualToString:from]) {
            return to;
        }
        if ([candidate hasPrefix:fromSlash]) {
            return [to stringByAppendingString:[candidate substringFromIndex:from.length]];
        }
    }
    return path;
}

static NSURL *LCPluginRedirectFileURL(NSURL *url) {
    if (!url || !url.isFileURL || !gPathRedirects.count) {
        return url;
    }
    NSString *origPath = url.path;
    NSString *redirected = LCPluginRedirectPath(origPath);
    if (redirected != origPath && ![redirected isEqualToString:origPath]) {
        return [NSURL fileURLWithPath:redirected];
    }
    return url;
}

@implementation NSBundle (LCPluginPathRedirect)

+ (instancetype)lcpr_bundleWithPath:(NSString *)path {
    return [self lcpr_bundleWithPath:LCPluginRedirectPath(path)];
}

- (instancetype)lcpr_initWithPath:(NSString *)path {
    return [self lcpr_initWithPath:LCPluginRedirectPath(path)];
}

+ (instancetype)lcpr_bundleWithURL:(NSURL *)url {
    return [self lcpr_bundleWithURL:LCPluginRedirectFileURL(url)];
}

- (instancetype)lcpr_initWithURL:(NSURL *)url {
    return [self lcpr_initWithURL:LCPluginRedirectFileURL(url)];
}

+ (NSBundle *)lcpr_bundleWithIdentifier:(NSString *)identifier {
    NSBundle *existing = [self lcpr_bundleWithIdentifier:identifier];
    if (existing || !identifier.length) {
        return existing;
    }
    NSString *mappedPath = gIdentifierRedirects[identifier];
    if (mappedPath.length > 0) {
        return [NSBundle bundleWithPath:mappedPath];
    }
    return nil;
}

@end

@implementation NSFileManager (LCPluginPathRedirect)

- (BOOL)lcpr_fileExistsAtPath:(NSString *)path {
    return [self lcpr_fileExistsAtPath:LCPluginRedirectPath(path)];
}

- (BOOL)lcpr_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory {
    return [self lcpr_fileExistsAtPath:LCPluginRedirectPath(path) isDirectory:isDirectory];
}

- (NSArray<NSString *> *)lcpr_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    return [self lcpr_contentsOfDirectoryAtPath:LCPluginRedirectPath(path) error:error];
}

- (NSArray<NSURL *> *)lcpr_contentsOfDirectoryAtURL:(NSURL *)url
                         includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys
                                            options:(NSDirectoryEnumerationOptions)mask
                                              error:(NSError **)error {
    return [self lcpr_contentsOfDirectoryAtURL:LCPluginRedirectFileURL(url)
                    includingPropertiesForKeys:keys
                                       options:mask
                                         error:error];
}

- (NSDictionary<NSFileAttributeKey, id> *)lcpr_attributesOfItemAtPath:(NSString *)path error:(NSError **)error {
    return [self lcpr_attributesOfItemAtPath:LCPluginRedirectPath(path) error:error];
}

@end

@implementation NSData (LCPluginPathRedirect)

+ (instancetype)lcpr_dataWithContentsOfFile:(NSString *)path {
    return [self lcpr_dataWithContentsOfFile:LCPluginRedirectPath(path)];
}

+ (instancetype)lcpr_dataWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    return [self lcpr_dataWithContentsOfFile:LCPluginRedirectPath(path) options:readOptionsMask error:errorPtr];
}

@end

@implementation NSDictionary (LCPluginPathRedirect)

+ (id)lcpr_dictionaryWithContentsOfFile:(NSString *)path {
    return [self lcpr_dictionaryWithContentsOfFile:LCPluginRedirectPath(path)];
}

@end

void LCPluginPathRedirectInit(NSString *appBundlePath) {
    if (!appBundlePath.length) return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *plistPath = [appBundlePath stringByAppendingPathComponent:@"LCPluginPathRedirects.plist"];
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        if (![raw isKindOfClass:NSDictionary.class] || raw.count == 0) {
            return;
        }

        NSURL *rootURL = [NSURL fileURLWithPath:appBundlePath isDirectory:YES].standardizedURL;
        NSString *resolvedRoot = rootURL.path;
        NSString *resolvedRootSlash = [resolvedRoot hasSuffix:@"/"] ? resolvedRoot : [resolvedRoot stringByAppendingString:@"/"];
        NSFileManager *fm = NSFileManager.defaultManager;

        NSMutableArray<NSArray<NSString *> *> *pathEntries = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSString *> *idEntries = [NSMutableDictionary dictionary];

        for (id rawKey in raw) {
            id rawVal = raw[rawKey];
            if (![rawKey isKindOfClass:NSString.class] || ![rawVal isKindOfClass:NSString.class]) continue;
            NSString *key = (NSString *)rawKey;
            NSString *relTarget = (NSString *)rawVal;
            if (!relTarget.length || [relTarget hasPrefix:@"/"]) continue;

            NSString *targetPath = [rootURL URLByAppendingPathComponent:relTarget].standardizedURL.path;
            if (!targetPath || ![targetPath hasPrefix:resolvedRootSlash] || ![fm fileExistsAtPath:targetPath]) {
                continue;
            }

            if ([key hasPrefix:@"id:"]) {
                NSString *bundleID = [key substringFromIndex:3];
                if (bundleID.length > 0) {
                    idEntries[bundleID] = targetPath;
                }
            } else {
                NSString *normalizedFrom = LCPluginNormalizePrefix(key);
                if (normalizedFrom.length > 1) {
                    [pathEntries addObject:@[
                        normalizedFrom,
                        [normalizedFrom stringByAppendingString:@"/"],
                        targetPath
                    ]];
                }
            }
        }

        if (pathEntries.count == 0 && idEntries.count == 0) {
            return;
        }

        // Longest prefix first so more specific paths match before parent paths.
        [pathEntries sortUsingComparator:^NSComparisonResult(NSArray<NSString *> *a, NSArray<NSString *> *b) {
            NSUInteger lenA = a[0].length;
            NSUInteger lenB = b[0].length;
            if (lenA > lenB) return NSOrderedAscending;
            if (lenA < lenB) return NSOrderedDescending;
            return [a[0] compare:b[0]];
        }];

        gPathRedirects = [pathEntries copy];
        gIdentifierRedirects = [idEntries copy];

        if (gPathRedirects.count > 0) {
            swizzleClassMethod(NSBundle.class, @selector(bundleWithPath:), @selector(lcpr_bundleWithPath:));
            swizzle(NSBundle.class, @selector(initWithPath:), @selector(lcpr_initWithPath:));
            swizzleClassMethod(NSBundle.class, @selector(bundleWithURL:), @selector(lcpr_bundleWithURL:));
            swizzle(NSBundle.class, @selector(initWithURL:), @selector(lcpr_initWithURL:));

            swizzle(NSFileManager.class, @selector(fileExistsAtPath:), @selector(lcpr_fileExistsAtPath:));
            swizzle(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:), @selector(lcpr_fileExistsAtPath:isDirectory:));
            swizzle(NSFileManager.class, @selector(contentsOfDirectoryAtPath:error:), @selector(lcpr_contentsOfDirectoryAtPath:error:));
            swizzle(NSFileManager.class, @selector(contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:), @selector(lcpr_contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:));
            swizzle(NSFileManager.class, @selector(attributesOfItemAtPath:error:), @selector(lcpr_attributesOfItemAtPath:error:));

            swizzleClassMethod(NSData.class, @selector(dataWithContentsOfFile:), @selector(lcpr_dataWithContentsOfFile:));
            swizzleClassMethod(NSData.class, @selector(dataWithContentsOfFile:options:error:), @selector(lcpr_dataWithContentsOfFile:options:error:));
            swizzleClassMethod(NSDictionary.class, @selector(dictionaryWithContentsOfFile:), @selector(lcpr_dictionaryWithContentsOfFile:));
        }

        if (gIdentifierRedirects.count > 0) {
            swizzleClassMethod(NSBundle.class, @selector(bundleWithIdentifier:), @selector(lcpr_bundleWithIdentifier:));
        }

        NSLog(@"[LCPluginPathRedirect] Active (%lu path redirects, %lu bundle ID redirects)",
              (unsigned long)gPathRedirects.count, (unsigned long)gIdentifierRedirects.count);
    });
}
