#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
@import UniformTypeIdentifiers;
#import <objc/runtime.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import "Tweaks.h"
#import "LCDebugLog.h"

static NSString *const LCICloudVirtualFilesDidChangeNotification = @"LCICloudVirtualFilesDidChangeNotification";
static NSString *const LCICloudKVStoreFilename = @"LCUbiquitousKeyValueStore.plist";
static const NSUInteger LCICloudMaxDirectoryWatchers = 64;

static BOOL g_iCloudHooksActive = NO;
static BOOL g_isExternalBacking = NO;
static NSURL *g_retainedExternalRootURL = nil;
static NSURL *g_ubiquityBaseRootURL = nil;
static NSArray<NSString *> *g_managedRootPrefixes = nil;
static NSString *g_defaultContainerID = nil;
static NSData *g_ubiquityIdentityToken = nil;

static id g_iCloudStateLock = nil;
static NSMutableOrderedSet<NSString *> *g_knownContainerIDs = nil;
static NSMutableDictionary<NSString *, NSURL *> *g_containerURLCache = nil;

static id g_kvLock = nil;
static NSMutableDictionary<NSString *, id> *g_kvStoreDict = nil;
static NSDate *g_kvLastModDate = nil;
static BOOL g_kvLoaded = NO;
static BOOL g_kvDirty = NO;

static const void *kLCVirtualMetadataQueryStateKey = &kLCVirtualMetadataQueryStateKey;

// MARK: - Path Normalization & Containment Helpers

static NSString *LCICloudNormalizePath(NSString *path) {
    if (![path isKindOfClass:NSString.class] || path.length == 0) {
        return nil;
    }
    NSString *normalized = [path stringByStandardizingPath];
    if ([normalized hasPrefix:@"/private/var/"]) {
        normalized = [normalized substringFromIndex:@"/private".length];
    }
    while (normalized.length > 1 && [normalized hasSuffix:@"/"]) {
        normalized = [normalized substringToIndex:normalized.length - 1];
    }
    return normalized;
}

static BOOL LCICloudIsManagedPath(NSString *path) {
    if (!g_iCloudHooksActive || g_managedRootPrefixes.count == 0) {
        return NO;
    }
    NSString *normalized = LCICloudNormalizePath(path);
    if (normalized.length == 0) {
        return NO;
    }
    for (NSString *prefix in g_managedRootPrefixes) {
        if ([normalized isEqualToString:prefix]) {
            return YES;
        }
        if ([normalized hasPrefix:prefix] && normalized.length > prefix.length &&
            [normalized characterAtIndex:prefix.length] == '/') {
            return YES;
        }
    }
    return NO;
}

// Fast, recursion-free check: inspects only isFileURL and path, never resource values.
static BOOL LCICloudIsManagedURL(NSURL *url) {
    if (!g_iCloudHooksActive || ![url isKindOfClass:NSURL.class] || !url.isFileURL) {
        return NO;
    }
    return LCICloudIsManagedPath(url.path);
}

static NSString *LCICloudSanitizeContainerIdentifier(NSString *identifier) {
    NSString *raw = ([identifier isKindOfClass:NSString.class] && identifier.length > 0) ? identifier : g_defaultContainerID;
    if (raw.length == 0) {
        raw = @"default";
    }
    NSMutableString *sanitized = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar ch = [raw characterAtIndex:i];
        BOOL allowed = (ch >= 'A' && ch <= 'Z') ||
                       (ch >= 'a' && ch <= 'z') ||
                       (ch >= '0' && ch <= '9') ||
                       ch == '.' || ch == '_' || ch == '-';
        [sanitized appendFormat:@"%C", (unichar)(allowed ? ch : '_')];
    }
    if (sanitized.length == 0 || [sanitized isEqualToString:@"."] || [sanitized isEqualToString:@".."]) {
        return @"default";
    }
    return [sanitized copy];
}

static NSURL *LCICloudContainerURLForIdentifier(NSString *containerIdentifier) {
    if (!g_iCloudHooksActive || !g_ubiquityBaseRootURL) {
        return nil;
    }
    NSString *sanitized = LCICloudSanitizeContainerIdentifier(containerIdentifier);
    @synchronized(g_iCloudStateLock) {
        [g_knownContainerIDs addObject:sanitized];
        NSURL *cached = g_containerURLCache[sanitized];
        if (cached) {
            return cached;
        }
        NSURL *containerURL = [g_ubiquityBaseRootURL URLByAppendingPathComponent:sanitized isDirectory:YES];
        NSURL *docsURL = [containerURL URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *dirError = nil;
        if (![fm createDirectoryAtURL:docsURL withIntermediateDirectories:YES attributes:nil error:&dirError]) {
            LCDebugLog(@"iCloud", @"failed to create container dir %@: %@", docsURL.path, dirError.localizedDescription);
        }
        g_containerURLCache[sanitized] = containerURL;
        return containerURL;
    }
}

static NSData *LCICloudMakeIdentityToken(NSString *seed) {
    NSData *seedData = [seed dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(seedData.bytes, (CC_LONG)seedData.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSString *LCICloudPlaceholderLogicalName(NSString *fileName) {
    if (fileName.length > 8 && [fileName hasPrefix:@"."] && [fileName hasSuffix:@".icloud"]) {
        return [fileName substringWithRange:NSMakeRange(1, fileName.length - 8)];
    }
    return nil;
}

static BOOL LCICloudItemOrPlaceholderExistsAtURL(NSURL *url, BOOL *isPlaceholderOut) {
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL) {
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:url.path]) {
        if (isPlaceholderOut) *isPlaceholderOut = NO;
        return YES;
    }
    NSString *name = url.lastPathComponent;
    NSString *parent = url.path.stringByDeletingLastPathComponent;
    if (name.length > 0 && parent.length > 0) {
        NSString *placeholderPath = [parent stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.icloud", name]];
        if ([fm fileExistsAtPath:placeholderPath]) {
            if (isPlaceholderOut) *isPlaceholderOut = YES;
            return YES;
        }
    }
    return NO;
}

static void LCICloudPostVirtualFilesDidChange(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:LCICloudVirtualFilesDidChangeNotification object:nil];
}

// MARK: - Method Swizzling Helper

static void LCICloudInstallHook(Class cls, SEL selector, IMP replacement, IMP *originalOut) {
    if (!cls || !selector || !replacement) {
        return;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        return;
    }
    const char *types = method_getTypeEncoding(method);
    if (!class_addMethod(cls, selector, replacement, types)) {
        IMP previous = method_setImplementation(method, replacement);
        if (originalOut && !*originalOut) {
            *originalOut = previous;
        }
    } else if (originalOut && !*originalOut) {
        *originalOut = method_getImplementation(method);
    }
}

// MARK: - NSFileManager Hooks

static id (*orig_NSFM_ubiquityIdentityToken)(id self, SEL _cmd) = NULL;
static NSURL *(*orig_NSFM_URLForUbiquityContainerIdentifier)(id self, SEL _cmd, NSString *containerIdentifier) = NULL;
static BOOL (*orig_NSFM_isUbiquitousItemAtURL)(id self, SEL _cmd, NSURL *url) = NULL;
static BOOL (*orig_NSFM_setUbiquitous)(id self, SEL _cmd, BOOL flag, NSURL *url, NSURL *destinationURL, NSError **error) = NULL;
static BOOL (*orig_NSFM_startDownloading)(id self, SEL _cmd, NSURL *url, NSError **error) = NULL;
static BOOL (*orig_NSFM_evictUbiquitousItem)(id self, SEL _cmd, NSURL *url, NSError **error) = NULL;
static NSURL *(*orig_NSFM_URLForPublishing)(id self, SEL _cmd, NSURL *url, NSDate **outDate, NSError **error) = NULL;

static id hook_NSFM_ubiquityIdentityToken(id self, SEL _cmd) {
    if (g_iCloudHooksActive && g_ubiquityIdentityToken) {
        return g_ubiquityIdentityToken;
    }
    return orig_NSFM_ubiquityIdentityToken ? orig_NSFM_ubiquityIdentityToken(self, _cmd) : nil;
}

static NSURL *hook_NSFM_URLForUbiquityContainerIdentifier(id self, SEL _cmd, NSString *containerIdentifier) {
    if (g_iCloudHooksActive) {
        return LCICloudContainerURLForIdentifier(containerIdentifier);
    }
    return orig_NSFM_URLForUbiquityContainerIdentifier ? orig_NSFM_URLForUbiquityContainerIdentifier(self, _cmd, containerIdentifier) : nil;
}

static BOOL hook_NSFM_isUbiquitousItemAtURL(id self, SEL _cmd, NSURL *url) {
    if (LCICloudIsManagedURL(url)) {
        return YES;
    }
    return orig_NSFM_isUbiquitousItemAtURL ? orig_NSFM_isUbiquitousItemAtURL(self, _cmd, url) : NO;
}

static BOOL hook_NSFM_setUbiquitous(id self, SEL _cmd, BOOL flag, NSURL *url, NSURL *destinationURL, NSError **error) {
    if (LCICloudIsManagedURL(url) || LCICloudIsManagedURL(destinationURL)) {
        if (![url isKindOfClass:NSURL.class] || !url.isFileURL ||
            ![destinationURL isKindOfClass:NSURL.class] || !destinationURL.isFileURL) {
            if (error) {
                *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                             code:NSFileWriteInvalidFileNameError
                                         userInfo:@{NSLocalizedDescriptionKey: @"Invalid file URL for ubiquity move."}];
            }
            return NO;
        }
        NSFileManager *fm = (NSFileManager *)self;
        NSURL *destParent = destinationURL.URLByDeletingLastPathComponent;
        if (destParent && ![fm createDirectoryAtURL:destParent withIntermediateDirectories:YES attributes:nil error:error]) {
            return NO;
        }
        NSString *srcNorm = LCICloudNormalizePath(url.path);
        NSString *dstNorm = LCICloudNormalizePath(destinationURL.path);
        if (srcNorm && dstNorm && [srcNorm isEqualToString:dstNorm]) {
            return YES;
        }
        BOOL moved = [fm moveItemAtURL:url toURL:destinationURL error:error];
        if (moved) {
            LCICloudPostVirtualFilesDidChange();
        }
        return moved;
    }
    return orig_NSFM_setUbiquitous ? orig_NSFM_setUbiquitous(self, _cmd, flag, url, destinationURL, error) : NO;
}

static BOOL hook_NSFM_startDownloading(id self, SEL _cmd, NSURL *url, NSError **error) {
    if (LCICloudIsManagedURL(url)) {
        NSFileManager *fm = (NSFileManager *)self;
        if (g_isExternalBacking && orig_NSFM_startDownloading) {
            NSError *origError = nil;
            if (orig_NSFM_startDownloading(self, _cmd, url, &origError)) {
                return YES;
            }
            if ([fm fileExistsAtPath:url.path]) {
                if (error) *error = nil;
                return YES;
            }
            if (error) *error = origError;
            return NO;
        }
        if ([fm fileExistsAtPath:url.path]) {
            if (error) *error = nil;
            return YES;
        }
        if (error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                         code:NSFileReadNoSuchFileError
                                     userInfo:@{NSFilePathErrorKey: url.path ?: @""}];
        }
        return NO;
    }
    return orig_NSFM_startDownloading ? orig_NSFM_startDownloading(self, _cmd, url, error) : NO;
}

static BOOL hook_NSFM_evictUbiquitousItem(id self, SEL _cmd, NSURL *url, NSError **error) {
    if (LCICloudIsManagedURL(url)) {
        if (g_isExternalBacking && orig_NSFM_evictUbiquitousItem) {
            NSError *origError = nil;
            if (orig_NSFM_evictUbiquitousItem(self, _cmd, url, &origError)) {
                return YES;
            }
        }
        if (error) *error = nil;
        return YES;
    }
    return orig_NSFM_evictUbiquitousItem ? orig_NSFM_evictUbiquitousItem(self, _cmd, url, error) : NO;
}

static NSURL *hook_NSFM_URLForPublishing(id self, SEL _cmd, NSURL *url, NSDate **outDate, NSError **error) {
    if (LCICloudIsManagedURL(url)) {
        if (error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                         code:NSFeatureUnsupportedError
                                     userInfo:@{NSLocalizedDescriptionKey: @"Publishing ubiquity items is not supported in simulated iCloud storage."}];
        }
        return nil;
    }
    return orig_NSFM_URLForPublishing ? orig_NSFM_URLForPublishing(self, _cmd, url, outDate, error) : nil;
}

// MARK: - NSURL Ubiquitous Resource Value Hooks

static BOOL (*orig_NSURL_getResourceValue)(id self, SEL _cmd, id *value, NSURLResourceKey key, NSError **error) = NULL;
static NSDictionary<NSURLResourceKey, id> *(*orig_NSURL_resourceValuesForKeys)(id self, SEL _cmd, NSArray<NSURLResourceKey> *keys, NSError **error) = NULL;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static BOOL LCICloudIsUbiquitousResourceKey(NSURLResourceKey key) {
    if (![key isKindOfClass:NSString.class]) {
        return NO;
    }
    return [key isEqualToString:NSURLIsUbiquitousItemKey] ||
           [key isEqualToString:NSURLUbiquitousItemDownloadingStatusKey] ||
           [key isEqualToString:NSURLUbiquitousItemIsDownloadingKey] ||
           [key isEqualToString:NSURLUbiquitousItemIsUploadedKey] ||
           [key isEqualToString:NSURLUbiquitousItemIsUploadingKey] ||
           [key isEqualToString:NSURLUbiquitousItemHasUnresolvedConflictsKey] ||
           [key isEqualToString:NSURLUbiquitousItemDownloadingErrorKey] ||
           [key isEqualToString:NSURLUbiquitousItemUploadingErrorKey] ||
           [key isEqualToString:NSURLUbiquitousItemIsDownloadedKey];
}

static id LCICloudSyntheticValueForKey(NSURLResourceKey key, BOOL isPlaceholder) {
    if ([key isEqualToString:NSURLIsUbiquitousItemKey]) {
        return @YES;
    }
    if ([key isEqualToString:NSURLUbiquitousItemDownloadingStatusKey]) {
        return isPlaceholder ? NSURLUbiquitousItemDownloadingStatusNotDownloaded : NSURLUbiquitousItemDownloadingStatusCurrent;
    }
    if ([key isEqualToString:NSURLUbiquitousItemIsDownloadedKey]) {
        return @(!isPlaceholder);
    }
    if ([key isEqualToString:NSURLUbiquitousItemIsUploadedKey]) {
        return @YES;
    }
    if ([key isEqualToString:NSURLUbiquitousItemIsDownloadingKey] ||
        [key isEqualToString:NSURLUbiquitousItemIsUploadingKey] ||
        [key isEqualToString:NSURLUbiquitousItemHasUnresolvedConflictsKey]) {
        return @NO;
    }
    // NSURLUbiquitousItemDownloadingErrorKey / NSURLUbiquitousItemUploadingErrorKey
    return nil;
}
#pragma clang diagnostic pop

static BOOL hook_NSURL_getResourceValue(id self, SEL _cmd, id *value, NSURLResourceKey key, NSError **error) {
    if (!g_iCloudHooksActive || ![self isKindOfClass:NSURL.class] || !LCICloudIsManagedURL((NSURL *)self) || !LCICloudIsUbiquitousResourceKey(key)) {
        return orig_NSURL_getResourceValue ? orig_NSURL_getResourceValue(self, _cmd, value, key, error) : NO;
    }

    NSURL *url = (NSURL *)self;
    id origValue = nil;
    NSError *origError = nil;
    BOOL origOK = orig_NSURL_getResourceValue ? orig_NSURL_getResourceValue(self, _cmd, &origValue, key, &origError) : NO;

    if (g_isExternalBacking && orig_NSURL_getResourceValue) {
        if ([key isEqualToString:NSURLIsUbiquitousItemKey] && origOK && [origValue boolValue]) {
            if (value) *value = origValue;
            return YES;
        }
        if (![key isEqualToString:NSURLIsUbiquitousItemKey] && origOK && origValue != nil) {
            id realUbiquitous = nil;
            if (orig_NSURL_getResourceValue(self, _cmd, &realUbiquitous, NSURLIsUbiquitousItemKey, nil) && [realUbiquitous boolValue]) {
                if (value) *value = origValue;
                return YES;
            }
        }
    }

    BOOL isPlaceholder = NO;
    if (!LCICloudItemOrPlaceholderExistsAtURL(url, &isPlaceholder)) {
        if (error) *error = origError ?: [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:@{NSFilePathErrorKey: url.path ?: @""}];
        return NO;
    }

    if (value) {
        *value = LCICloudSyntheticValueForKey(key, isPlaceholder);
    }
    if (error) *error = nil;
    return YES;
}

static NSDictionary<NSURLResourceKey, id> *hook_NSURL_resourceValuesForKeys(id self, SEL _cmd, NSArray<NSURLResourceKey> *keys, NSError **error) {
    NSDictionary<NSURLResourceKey, id> *values = orig_NSURL_resourceValuesForKeys ? orig_NSURL_resourceValuesForKeys(self, _cmd, keys, error) : nil;
    if (!g_iCloudHooksActive || ![self isKindOfClass:NSURL.class] || !LCICloudIsManagedURL((NSURL *)self) || !keys.count) {
        return values;
    }

    BOOL hasUbiquitousKey = NO;
    for (NSURLResourceKey key in keys) {
        if (LCICloudIsUbiquitousResourceKey(key)) {
            hasUbiquitousKey = YES;
            break;
        }
    }
    if (!hasUbiquitousKey) {
        return values;
    }

    if (!values) {
        return nil;
    }

    BOOL shouldPreserveReal = NO;
    if (g_isExternalBacking) {
        id realUbiquitous = values[NSURLIsUbiquitousItemKey];
        if (!realUbiquitous && orig_NSURL_getResourceValue) {
            orig_NSURL_getResourceValue(self, @selector(getResourceValue:forKey:error:), &realUbiquitous, NSURLIsUbiquitousItemKey, nil);
        }
        shouldPreserveReal = [realUbiquitous boolValue];
    }
    if (shouldPreserveReal) {
        return values;
    }

    BOOL isPlaceholder = NO;
    if (!LCICloudItemOrPlaceholderExistsAtURL((NSURL *)self, &isPlaceholder)) {
        return values;
    }

    NSMutableDictionary<NSURLResourceKey, id> *mutable = [values mutableCopy];
    for (NSURLResourceKey key in keys) {
        if (!LCICloudIsUbiquitousResourceKey(key)) {
            continue;
        }
        id synthetic = LCICloudSyntheticValueForKey(key, isPlaceholder);
        if (synthetic) {
            mutable[key] = synthetic;
        } else {
            [mutable removeObjectForKey:key];
        }
    }
    return [mutable copy];
}

// MARK: - LCVirtualMetadataItem

@interface LCVirtualMetadataItem : NSMetadataItem
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *virtualAttributes;
@property (nonatomic, copy, readonly) NSString *logicalPath;
@property (nonatomic, assign, readonly) BOOL isPlaceholder;
@property (nonatomic, copy, readonly) NSDate *modificationDate;
@property (nonatomic, assign, readonly) unsigned long long fileSize;
- (instancetype)initWithAttributes:(NSDictionary<NSString *, id> *)attributes
                       logicalPath:(NSString *)logicalPath
                     isPlaceholder:(BOOL)isPlaceholder
                  modificationDate:(NSDate *)modificationDate
                          fileSize:(unsigned long long)fileSize;
@end

@implementation LCVirtualMetadataItem

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
- (instancetype)initWithAttributes:(NSDictionary<NSString *, id> *)attributes
                       logicalPath:(NSString *)logicalPath
                     isPlaceholder:(BOOL)isPlaceholder
                  modificationDate:(NSDate *)modificationDate
                          fileSize:(unsigned long long)fileSize {
    self = [super init];
    if (self) {
        _virtualAttributes = [attributes copy] ?: @{};
        _logicalPath = [logicalPath copy] ?: @"";
        _isPlaceholder = isPlaceholder;
        _modificationDate = [modificationDate copy];
        _fileSize = fileSize;
    }
    return self;
}
#pragma clang diagnostic pop

- (id)valueForAttribute:(NSString *)key {
    return key ? _virtualAttributes[key] : nil;
}

- (NSDictionary<NSString *, id> *)valuesForAttributes:(NSArray<NSString *> *)keys {
    NSMutableDictionary<NSString *, id> *result = [NSMutableDictionary dictionaryWithCapacity:keys.count];
    for (NSString *key in keys) {
        id val = _virtualAttributes[key];
        if (val) {
            result[key] = val;
        }
    }
    return result;
}

- (NSArray<NSString *> *)attributes {
    return _virtualAttributes.allKeys;
}

- (id)valueForKey:(NSString *)key {
    if (!key) return nil;
    id val = _virtualAttributes[key];
    if (val) return val;
    return [super valueForKey:key];
}

- (id)valueForUndefinedKey:(NSString *)key {
    return nil;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:LCVirtualMetadataItem.class]) return NO;
    LCVirtualMetadataItem *other = (LCVirtualMetadataItem *)object;
    return [_logicalPath isEqualToString:other.logicalPath];
}

- (NSUInteger)hash {
    return _logicalPath.hash;
}

@end

// MARK: - NSMetadataQuery Interception

@interface LCVirtualMetadataQueryState : NSObject
@property (nonatomic, weak) NSMetadataQuery *query;
@property (nonatomic, strong) dispatch_queue_t scanQueue;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL gathering;
@property (nonatomic, assign) BOOL stopped;
@property (nonatomic, assign) NSInteger disableUpdatesCount;
@property (nonatomic, assign) BOOL hasPendingUpdate;
@property (nonatomic, copy) NSArray *results;
@property (nonatomic, copy) NSArray<LCVirtualMetadataItem *> *rawItems;
@property (nonatomic, copy) NSArray *pendingResults;
@property (nonatomic, copy) NSArray<LCVirtualMetadataItem *> *pendingRawItems;
@property (nonatomic, strong) NSDictionary *pendingUserInfo;
@property (nonatomic, strong) NSMutableArray<dispatch_source_t> *watchers;
@property (nonatomic, strong) dispatch_block_t debouncedRescan;
@property (nonatomic, strong) id changeObserver;
@property (nonatomic, assign) NSUInteger generation;
- (void)cancelWatchers;
- (void)cleanupObserver;
@end

@implementation LCVirtualMetadataQueryState

- (instancetype)init {
    self = [super init];
    if (self) {
        _scanQueue = dispatch_queue_create("com.livecontainer.icloud.metadata-query", DISPATCH_QUEUE_SERIAL);
        _results = @[];
        _rawItems = @[];
        _watchers = [NSMutableArray array];
    }
    return self;
}

- (void)cancelWatchers {
    for (dispatch_source_t source in _watchers) {
        dispatch_source_cancel(source);
    }
    [_watchers removeAllObjects];
    if (_debouncedRescan) {
        dispatch_block_cancel(_debouncedRescan);
        _debouncedRescan = nil;
    }
}

- (void)cleanupObserver {
    if (_changeObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_changeObserver];
        _changeObserver = nil;
    }
}

- (void)dealloc {
    [self cancelWatchers];
    [self cleanupObserver];
}

@end

static BOOL LCICloudQueryShouldBeIntercepted(NSMetadataQuery *query) {
    if (!g_iCloudHooksActive || !query) {
        return NO;
    }
    NSArray *scopes = query.searchScopes;
    if (scopes.count == 0) {
        return NO;
    }
    for (id scope in scopes) {
        if ([scope isKindOfClass:NSString.class]) {
            if ([scope isEqualToString:NSMetadataQueryUbiquitousDocumentsScope] ||
                [scope isEqualToString:NSMetadataQueryUbiquitousDataScope] ||
                [scope isEqualToString:NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]) {
                return YES;
            }
        } else if ([scope isKindOfClass:NSURL.class] && LCICloudIsManagedURL((NSURL *)scope)) {
            return YES;
        }
    }
    return NO;
}

static LCVirtualMetadataQueryState *LCICloudQueryState(NSMetadataQuery *query, BOOL create) {
    LCVirtualMetadataQueryState *state = objc_getAssociatedObject(query, kLCVirtualMetadataQueryStateKey);
    if (!state && create) {
        state = [[LCVirtualMetadataQueryState alloc] init];
        state.query = query;
        objc_setAssociatedObject(query, kLCVirtualMetadataQueryStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static void LCICloudPostQueryNotification(NSMetadataQuery *query, NSNotificationName name, NSDictionary *userInfo) {
    if (!query || !name) {
        return;
    }
    NSOperationQueue *queue = query.operationQueue;
    dispatch_block_t block = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:name object:query userInfo:userInfo];
    };
    if (queue) {
        [queue addOperationWithBlock:block];
    } else if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

static BOOL LCICloudShouldSkipEntry(NSString *fileName, BOOL isPlaceholder) {
    if (fileName.length == 0) return YES;
    if ([fileName isEqualToString:@".DS_Store"]) return YES;
    if ([fileName isEqualToString:LCICloudKVStoreFilename]) return YES;
    if (!isPlaceholder && [fileName hasPrefix:@"."]) return YES;
    return NO;
}

static NSArray<LCVirtualMetadataItem *> *LCICloudScanItemsForQuery(NSMetadataQuery *query, NSArray<NSString *> **watchedDirsOut) {
    NSArray *scopes = query.searchScopes;
    BOOL includeDocs = NO;
    BOOL includeData = NO;
    NSMutableArray<NSURL *> *explicitURLs = [NSMutableArray array];

    for (id scope in scopes) {
        if ([scope isKindOfClass:NSString.class]) {
            if ([scope isEqualToString:NSMetadataQueryUbiquitousDocumentsScope]) {
                includeDocs = YES;
            } else if ([scope isEqualToString:NSMetadataQueryUbiquitousDataScope]) {
                includeData = YES;
            }
        } else if ([scope isKindOfClass:NSURL.class] && LCICloudIsManagedURL((NSURL *)scope)) {
            [explicitURLs addObject:(NSURL *)scope];
        }
    }

    NSArray<NSString *> *containerIDs = nil;
    @synchronized(g_iCloudStateLock) {
        if (g_knownContainerIDs.count == 0 && g_defaultContainerID.length > 0) {
            [g_knownContainerIDs addObject:LCICloudSanitizeContainerIdentifier(g_defaultContainerID)];
        }
        containerIDs = g_knownContainerIDs.array;
    }

    NSMutableArray<NSDictionary *> *scanRoots = [NSMutableArray array];
    NSMutableOrderedSet<NSString *> *watchedDirs = [NSMutableOrderedSet orderedSet];
    NSFileManager *fm = NSFileManager.defaultManager;

    for (NSString *containerID in containerIDs) {
        NSURL *containerURL = LCICloudContainerURLForIdentifier(containerID);
        if (!containerURL) continue;
        NSURL *docsURL = [containerURL URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        NSString *docsNorm = LCICloudNormalizePath(docsURL.path);
        if (includeDocs) {
            [scanRoots addObject:@{@"url": docsURL}];
        }
        if (includeData) {
            NSMutableDictionary *entry = [@{@"url": containerURL} mutableCopy];
            if (!includeDocs && docsNorm) {
                entry[@"skipPrefix"] = docsNorm;
            }
            [scanRoots addObject:entry];
        }
    }
    for (NSURL *url in explicitURLs) {
        [scanRoots addObject:@{@"url": url}];
    }

    NSMutableDictionary<NSString *, LCVirtualMetadataItem *> *itemsByPath = [NSMutableDictionary dictionary];
    NSPredicate *predicate = query.predicate;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (NSDictionary *rootEntry in scanRoots) {
        NSURL *rootURL = rootEntry[@"url"];
        NSString *skipPrefix = rootEntry[@"skipPrefix"];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:rootURL.path isDirectory:&isDir] || !isDir) {
            continue;
        }
        NSString *rootNorm = LCICloudNormalizePath(rootURL.path);
        if (rootNorm) {
            [watchedDirs addObject:rootNorm];
        }

        NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:rootURL
                                              includingPropertiesForKeys:@[NSURLNameKey, NSURLIsDirectoryKey, NSURLFileSizeKey, NSURLCreationDateKey, NSURLContentModificationDateKey]
                                                                 options:0
                                                            errorHandler:nil];
        for (NSURL *entryURL in enumerator) {
            NSString *rawName = entryURL.lastPathComponent;
            NSString *logicalName = LCICloudPlaceholderLogicalName(rawName);
            BOOL isPlaceholder = (logicalName != nil);
            if (!isPlaceholder) {
                logicalName = rawName;
            }

            if (LCICloudShouldSkipEntry(rawName, isPlaceholder)) {
                NSNumber *isSubDir = nil;
                [entryURL getResourceValue:&isSubDir forKey:NSURLIsDirectoryKey error:nil];
                if ([isSubDir boolValue]) {
                    [enumerator skipDescendants];
                }
                continue;
            }

            NSString *entryNorm = LCICloudNormalizePath(entryURL.path);
            if (skipPrefix && entryNorm && ([entryNorm isEqualToString:skipPrefix] || [entryNorm hasPrefix:[skipPrefix stringByAppendingString:@"/"]])) {
                [enumerator skipDescendants];
                continue;
            }

            NSNumber *isSubDir = nil;
            [entryURL getResourceValue:&isSubDir forKey:NSURLIsDirectoryKey error:nil];
            if ([isSubDir boolValue] && !isPlaceholder && entryNorm) {
                [watchedDirs addObject:entryNorm];
            }

            NSURL *parentURL = entryURL.URLByDeletingLastPathComponent;
            NSURL *logicalURL = isPlaceholder ? [parentURL URLByAppendingPathComponent:logicalName isDirectory:NO] : entryURL;
            NSString *logicalPath = LCICloudNormalizePath(logicalURL.path) ?: logicalURL.path;
            if (!logicalPath || itemsByPath[logicalPath]) {
                continue;
            }

            NSDictionary *fileAttrs = [fm attributesOfItemAtPath:entryURL.path error:nil];
            unsigned long long fileSize = [fileAttrs[NSFileSize] unsignedLongLongValue];
            NSDate *creationDate = fileAttrs[NSFileCreationDate];
            NSDate *modDate = fileAttrs[NSFileModificationDate];

            UTType *utType = logicalName.pathExtension.length > 0 ? [UTType typeWithFilenameExtension:logicalName.pathExtension] : nil;
            if (!utType && [isSubDir boolValue] && !isPlaceholder) {
                utType = UTTypeFolder;
            }

            NSMutableDictionary<NSString *, id> *attrs = [NSMutableDictionary dictionaryWithCapacity:18];
            attrs[NSMetadataItemURLKey] = logicalURL;
            attrs[NSMetadataItemPathKey] = logicalURL.path ?: logicalPath;
            attrs[NSMetadataItemFSNameKey] = logicalName;
            attrs[NSMetadataItemDisplayNameKey] = logicalName;
            attrs[NSMetadataItemFSSizeKey] = @(fileSize);
            if (creationDate) attrs[NSMetadataItemFSCreationDateKey] = creationDate;
            if (modDate) attrs[NSMetadataItemFSContentChangeDateKey] = modDate;
            if (utType) {
                attrs[NSMetadataItemContentTypeKey] = utType.identifier;
                NSMutableArray<NSString *> *tree = [NSMutableArray array];
                [tree addObject:utType.identifier];
                for (UTType *superType in utType.supertypes) {
                    if (![tree containsObject:superType.identifier]) {
                        [tree addObject:superType.identifier];
                    }
                }
                attrs[NSMetadataItemContentTypeTreeKey] = tree;
            }
            attrs[NSMetadataItemIsUbiquitousKey] = @YES;
            attrs[NSMetadataUbiquitousItemDownloadingStatusKey] = isPlaceholder
                ? NSMetadataUbiquitousItemDownloadingStatusNotDownloaded
                : NSMetadataUbiquitousItemDownloadingStatusCurrent;
            attrs[NSMetadataUbiquitousItemIsDownloadedKey] = @(!isPlaceholder);
            attrs[NSMetadataUbiquitousItemIsDownloadingKey] = @NO;
            attrs[NSMetadataUbiquitousItemIsUploadedKey] = @YES;
            attrs[NSMetadataUbiquitousItemIsUploadingKey] = @NO;
            attrs[NSMetadataUbiquitousItemPercentDownloadedKey] = isPlaceholder ? @0 : @100;
            attrs[NSMetadataUbiquitousItemPercentUploadedKey] = @100;
            attrs[NSMetadataUbiquitousItemHasUnresolvedConflictsKey] = @NO;

            LCVirtualMetadataItem *item = [[LCVirtualMetadataItem alloc] initWithAttributes:attrs
                                                                                logicalPath:logicalPath
                                                                              isPlaceholder:isPlaceholder
                                                                           modificationDate:modDate
                                                                                   fileSize:fileSize];
            if (predicate) {
                BOOL matches = NO;
                @try {
                    matches = [predicate evaluateWithObject:item];
                } @catch (NSException *exception) {
                    LCDebugLog(@"iCloud", @"predicate eval skipped for %@: %@", logicalName, exception.reason);
                    matches = NO;
                }
                if (!matches) {
                    continue;
                }
            }
            itemsByPath[logicalPath] = item;
        }
    }
#pragma clang diagnostic pop

    NSArray<LCVirtualMetadataItem *> *sorted = itemsByPath.allValues;
    NSArray<NSSortDescriptor *> *sortDescriptors = query.sortDescriptors;
    if (sortDescriptors.count > 0 && sorted.count > 1) {
        @try {
            sorted = [sorted sortedArrayUsingDescriptors:sortDescriptors];
        } @catch (NSException *exception) {
            LCDebugLog(@"iCloud", @"sortDescriptor eval failed: %@", exception.reason);
        }
    }

    if (watchedDirsOut) {
        *watchedDirsOut = watchedDirs.array;
    }
    return sorted;
}

static NSArray *LCICloudApplyDelegateReplacement(NSMetadataQuery *query, NSArray<LCVirtualMetadataItem *> *rawItems) {
    id<NSMetadataQueryDelegate> delegate = query.delegate;
    if (!delegate || ![delegate respondsToSelector:@selector(metadataQuery:replacementObjectForResultObject:)]) {
        return rawItems;
    }
    NSMutableArray *replaced = [NSMutableArray arrayWithCapacity:rawItems.count];
    for (LCVirtualMetadataItem *item in rawItems) {
        id obj = [delegate metadataQuery:query replacementObjectForResultObject:item];
        if (obj) {
            [replaced addObject:obj];
        }
    }
    return [replaced copy];
}

static NSDictionary *LCICloudDiffItems(NSArray<LCVirtualMetadataItem *> *oldItems, NSArray<LCVirtualMetadataItem *> *newItems) {
    NSMutableDictionary<NSString *, LCVirtualMetadataItem *> *oldMap = [NSMutableDictionary dictionaryWithCapacity:oldItems.count];
    for (LCVirtualMetadataItem *item in oldItems) {
        oldMap[item.logicalPath] = item;
    }
    NSMutableDictionary<NSString *, LCVirtualMetadataItem *> *newMap = [NSMutableDictionary dictionaryWithCapacity:newItems.count];
    for (LCVirtualMetadataItem *item in newItems) {
        newMap[item.logicalPath] = item;
    }

    NSMutableArray<LCVirtualMetadataItem *> *added = [NSMutableArray array];
    NSMutableArray<LCVirtualMetadataItem *> *changed = [NSMutableArray array];
    NSMutableArray<LCVirtualMetadataItem *> *removed = [NSMutableArray array];

    for (LCVirtualMetadataItem *item in newItems) {
        LCVirtualMetadataItem *prev = oldMap[item.logicalPath];
        if (!prev) {
            [added addObject:item];
        } else {
            BOOL sameMTime = (prev.modificationDate == item.modificationDate) ||
                             (prev.modificationDate && item.modificationDate && [prev.modificationDate isEqualToDate:item.modificationDate]);
            if (!sameMTime || prev.fileSize != item.fileSize || prev.isPlaceholder != item.isPlaceholder) {
                [changed addObject:item];
            }
        }
    }
    for (LCVirtualMetadataItem *item in oldItems) {
        if (!newMap[item.logicalPath]) {
            [removed addObject:item];
        }
    }

    if (added.count == 0 && changed.count == 0 && removed.count == 0) {
        return nil;
    }
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithCapacity:3];
    if (added.count > 0) userInfo[NSMetadataQueryUpdateAddedItemsKey] = added;
    if (changed.count > 0) userInfo[NSMetadataQueryUpdateChangedItemsKey] = changed;
    if (removed.count > 0) userInfo[NSMetadataQueryUpdateRemovedItemsKey] = removed;
    return [userInfo copy];
}

static void LCICloudScheduleRescan(LCVirtualMetadataQueryState *state);

static void LCICloudInstallWatchers(LCVirtualMetadataQueryState *state, NSArray<NSString *> *dirs) {
    [state cancelWatchers];
    NSUInteger count = 0;
    for (NSString *dirPath in dirs) {
        if (count >= LCICloudMaxDirectoryWatchers) {
            break;
        }
        int fd = open(dirPath.fileSystemRepresentation, O_EVTONLY);
        if (fd < 0) {
            continue;
        }
        dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
                                                          DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_ATTRIB,
                                                          state.scanQueue);
        if (!source) {
            close(fd);
            continue;
        }
        __weak LCVirtualMetadataQueryState *weakState = state;
        dispatch_source_set_event_handler(source, ^{
            LCVirtualMetadataQueryState *strongState = weakState;
            if (strongState) {
                LCICloudScheduleRescan(strongState);
            }
        });
        dispatch_source_set_cancel_handler(source, ^{
            close(fd);
        });
        dispatch_resume(source);
        [state.watchers addObject:source];
        count++;
    }
}

static void LCICloudPerformLiveRescan(LCVirtualMetadataQueryState *state, NSUInteger expectedGen) {
    NSMetadataQuery *query = state.query;
    if (!query || !state.active || state.stopped || state.generation != expectedGen) {
        return;
    }
    NSArray<NSString *> *dirs = nil;
    NSArray<LCVirtualMetadataItem *> *newRaw = LCICloudScanItemsForQuery(query, &dirs);
    if (!state.active || state.stopped || state.generation != expectedGen) {
        return;
    }
    LCICloudInstallWatchers(state, dirs);

    NSDictionary *diff = nil;
    @synchronized(state) {
        NSArray<LCVirtualMetadataItem *> *baseline = state.hasPendingUpdate ? state.pendingRawItems : state.rawItems;
        diff = LCICloudDiffItems(baseline, newRaw);
        if (!diff) {
            return;
        }
        NSArray *newResults = LCICloudApplyDelegateReplacement(query, newRaw);
        if (state.disableUpdatesCount > 0) {
            state.pendingRawItems = newRaw;
            state.pendingResults = newResults;
            state.pendingUserInfo = diff;
            state.hasPendingUpdate = YES;
            return;
        }
        state.rawItems = newRaw;
        state.results = newResults;
    }
    LCICloudPostQueryNotification(query, NSMetadataQueryDidUpdateNotification, diff);
}

static void LCICloudScheduleRescan(LCVirtualMetadataQueryState *state) {
    if (!state.active || state.stopped) {
        return;
    }
    if (state.debouncedRescan) {
        dispatch_block_cancel(state.debouncedRescan);
    }
    NSUInteger gen = state.generation;
    __weak LCVirtualMetadataQueryState *weakState = state;
    dispatch_block_t work = dispatch_block_create(0, ^{
        LCVirtualMetadataQueryState *strongState = weakState;
        if (strongState) {
            strongState.debouncedRescan = nil;
            LCICloudPerformLiveRescan(strongState, gen);
        }
    });
    state.debouncedRescan = work;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), state.scanQueue, work);
}

static BOOL (*orig_NSMQ_startQuery)(id self, SEL _cmd) = NULL;
static void (*orig_NSMQ_stopQuery)(id self, SEL _cmd) = NULL;
static BOOL (*orig_NSMQ_isStarted)(id self, SEL _cmd) = NULL;
static BOOL (*orig_NSMQ_isGathering)(id self, SEL _cmd) = NULL;
static BOOL (*orig_NSMQ_isStopped)(id self, SEL _cmd) = NULL;
static void (*orig_NSMQ_disableUpdates)(id self, SEL _cmd) = NULL;
static void (*orig_NSMQ_enableUpdates)(id self, SEL _cmd) = NULL;
static NSArray *(*orig_NSMQ_results)(id self, SEL _cmd) = NULL;
static NSUInteger (*orig_NSMQ_resultCount)(id self, SEL _cmd) = NULL;
static id (*orig_NSMQ_resultAtIndex)(id self, SEL _cmd, NSUInteger idx) = NULL;
static NSUInteger (*orig_NSMQ_indexOfResult)(id self, SEL _cmd, id result) = NULL;
static void (*orig_NSMQ_enumerateResults)(id self, SEL _cmd, void (NS_NOESCAPE ^block)(id, NSUInteger, BOOL *)) = NULL;
static void (*orig_NSMQ_enumerateResultsWithOptions)(id self, SEL _cmd, NSEnumerationOptions opts, void (NS_NOESCAPE ^block)(id, NSUInteger, BOOL *)) = NULL;
static id (*orig_NSMQ_valueOfAttribute)(id self, SEL _cmd, NSString *attrName, NSUInteger idx) = NULL;

static BOOL hook_NSMQ_startQuery(id self, SEL _cmd) {
    NSMetadataQuery *query = (NSMetadataQuery *)self;
    if (!LCICloudQueryShouldBeIntercepted(query)) {
        return orig_NSMQ_startQuery ? orig_NSMQ_startQuery(self, _cmd) : NO;
    }
    LCVirtualMetadataQueryState *state = LCICloudQueryState(query, YES);
    NSUInteger gen = 0;
    @synchronized(state) {
        state.generation += 1;
        gen = state.generation;
        state.active = YES;
        state.started = YES;
        state.gathering = YES;
        state.stopped = NO;
        state.hasPendingUpdate = NO;
        state.pendingUserInfo = nil;
        state.pendingRawItems = nil;
        state.pendingResults = nil;
    }
    [state cleanupObserver];
    __weak LCVirtualMetadataQueryState *weakState = state;
    state.changeObserver = [NSNotificationCenter.defaultCenter addObserverForName:LCICloudVirtualFilesDidChangeNotification
                                                                           object:nil
                                                                            queue:nil
                                                                       usingBlock:^(__unused NSNotification *note) {
        LCVirtualMetadataQueryState *strongState = weakState;
        if (strongState) {
            dispatch_async(strongState.scanQueue, ^{
                LCICloudScheduleRescan(strongState);
            });
        }
    }];

    LCICloudPostQueryNotification(query, NSMetadataQueryDidStartGatheringNotification, nil);
    dispatch_async(state.scanQueue, ^{
        LCVirtualMetadataQueryState *strongState = weakState;
        NSMetadataQuery *strongQuery = strongState.query;
        if (!strongState || !strongQuery || strongState.stopped || strongState.generation != gen) {
            return;
        }
        NSArray<NSString *> *dirs = nil;
        NSArray<LCVirtualMetadataItem *> *rawItems = LCICloudScanItemsForQuery(strongQuery, &dirs);
        NSArray *results = LCICloudApplyDelegateReplacement(strongQuery, rawItems);
        @synchronized(strongState) {
            if (strongState.stopped || strongState.generation != gen) {
                return;
            }
            strongState.rawItems = rawItems;
            strongState.results = results;
            strongState.gathering = NO;
        }
        LCICloudInstallWatchers(strongState, dirs);
        LCICloudPostQueryNotification(strongQuery, NSMetadataQueryDidFinishGatheringNotification, nil);
    });
    return YES;
}

static void hook_NSMQ_stopQuery(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (!state || !state.active) {
        if (orig_NSMQ_stopQuery) orig_NSMQ_stopQuery(self, _cmd);
        return;
    }
    @synchronized(state) {
        state.generation += 1;
        state.stopped = YES;
        state.started = NO;
        state.gathering = NO;
    }
    [state cleanupObserver];
    dispatch_async(state.scanQueue, ^{
        [state cancelWatchers];
    });
}

static BOOL hook_NSMQ_isStarted(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        return state.started;
    }
    return orig_NSMQ_isStarted ? orig_NSMQ_isStarted(self, _cmd) : NO;
}

static BOOL hook_NSMQ_isGathering(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        return state.gathering;
    }
    return orig_NSMQ_isGathering ? orig_NSMQ_isGathering(self, _cmd) : NO;
}

static BOOL hook_NSMQ_isStopped(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        return state.stopped;
    }
    return orig_NSMQ_isStopped ? orig_NSMQ_isStopped(self, _cmd) : YES;
}

static void hook_NSMQ_disableUpdates(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        @synchronized(state) {
            state.disableUpdatesCount += 1;
        }
        return;
    }
    if (orig_NSMQ_disableUpdates) orig_NSMQ_disableUpdates(self, _cmd);
}

static void hook_NSMQ_enableUpdates(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        NSDictionary *pendingDiff = nil;
        @synchronized(state) {
            if (state.disableUpdatesCount > 0) {
                state.disableUpdatesCount -= 1;
            }
            if (state.disableUpdatesCount == 0 && state.hasPendingUpdate) {
                state.rawItems = state.pendingRawItems ?: @[];
                state.results = state.pendingResults ?: @[];
                pendingDiff = state.pendingUserInfo;
                state.pendingRawItems = nil;
                state.pendingResults = nil;
                state.pendingUserInfo = nil;
                state.hasPendingUpdate = NO;
            }
        }
        if (pendingDiff) {
            LCICloudPostQueryNotification((NSMetadataQuery *)self, NSMetadataQueryDidUpdateNotification, pendingDiff);
        }
        return;
    }
    if (orig_NSMQ_enableUpdates) orig_NSMQ_enableUpdates(self, _cmd);
}

static NSArray *hook_NSMQ_results(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        @synchronized(state) {
            return state.results ?: @[];
        }
    }
    return orig_NSMQ_results ? orig_NSMQ_results(self, _cmd) : @[];
}

static NSUInteger hook_NSMQ_resultCount(id self, SEL _cmd) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        @synchronized(state) {
            return state.results.count;
        }
    }
    return orig_NSMQ_resultCount ? orig_NSMQ_resultCount(self, _cmd) : 0;
}

static id hook_NSMQ_resultAtIndex(id self, SEL _cmd, NSUInteger idx) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        @synchronized(state) {
            return state.results[idx];
        }
    }
    return orig_NSMQ_resultAtIndex ? orig_NSMQ_resultAtIndex(self, _cmd, idx) : nil;
}

static NSUInteger hook_NSMQ_indexOfResult(id self, SEL _cmd, id result) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        @synchronized(state) {
            return [state.results indexOfObject:result];
        }
    }
    return orig_NSMQ_indexOfResult ? orig_NSMQ_indexOfResult(self, _cmd, result) : NSNotFound;
}

static void hook_NSMQ_enumerateResults(id self, SEL _cmd, void (NS_NOESCAPE ^block)(id, NSUInteger, BOOL *)) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        NSArray *snapshot = nil;
        @synchronized(state) {
            snapshot = state.results;
        }
        [snapshot enumerateObjectsUsingBlock:block];
        return;
    }
    if (orig_NSMQ_enumerateResults) orig_NSMQ_enumerateResults(self, _cmd, block);
}

static void hook_NSMQ_enumerateResultsWithOptions(id self, SEL _cmd, NSEnumerationOptions opts, void (NS_NOESCAPE ^block)(id, NSUInteger, BOOL *)) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        NSArray *snapshot = nil;
        @synchronized(state) {
            snapshot = state.results;
        }
        [snapshot enumerateObjectsWithOptions:opts usingBlock:block];
        return;
    }
    if (orig_NSMQ_enumerateResultsWithOptions) orig_NSMQ_enumerateResultsWithOptions(self, _cmd, opts, block);
}

static id hook_NSMQ_valueOfAttribute(id self, SEL _cmd, NSString *attrName, NSUInteger idx) {
    LCVirtualMetadataQueryState *state = LCICloudQueryState((NSMetadataQuery *)self, NO);
    if (state && state.active) {
        LCVirtualMetadataItem *item = nil;
        @synchronized(state) {
            if (idx < state.rawItems.count) {
                item = state.rawItems[idx];
            }
        }
        id value = [item valueForAttribute:attrName];
        id<NSMetadataQueryDelegate> delegate = ((NSMetadataQuery *)self).delegate;
        if (delegate && [delegate respondsToSelector:@selector(metadataQuery:replacementValueForAttribute:value:)]) {
            return [delegate metadataQuery:(NSMetadataQuery *)self replacementValueForAttribute:attrName value:value];
        }
        return value;
    }
    return orig_NSMQ_valueOfAttribute ? orig_NSMQ_valueOfAttribute(self, _cmd, attrName, idx) : nil;
}

// MARK: - NSUbiquitousKeyValueStore Hooks

static NSURL *LCICloudKVStoreURL(void) {
    NSURL *containerURL = LCICloudContainerURLForIdentifier(nil);
    return [containerURL URLByAppendingPathComponent:LCICloudKVStoreFilename isDirectory:NO];
}

static void LCICloudKVLoadIfNeededLocked(void) {
    if (g_kvLoaded) {
        return;
    }
    g_kvLoaded = YES;
    g_kvStoreDict = [NSMutableDictionary dictionary];
    NSURL *url = LCICloudKVStoreURL();
    if (!url) return;
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (data.length > 0) {
        id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers format:NULL error:nil];
        if ([plist isKindOfClass:NSMutableDictionary.class]) {
            g_kvStoreDict = plist;
        }
    }
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
    g_kvLastModDate = attrs[NSFileModificationDate];
}

static BOOL LCICloudKVPersistLocked(void) {
    NSURL *url = LCICloudKVStoreURL();
    if (!url) return NO;
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:g_kvStoreDict
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&error];
    if (!data) {
        LCDebugLog(@"iCloud", @"KV store serialize failed: %@", error.localizedDescription);
        return NO;
    }
    if (![data writeToURL:url options:NSDataWritingAtomic error:&error]) {
        LCDebugLog(@"iCloud", @"KV store write failed: %@", error.localizedDescription);
        return NO;
    }
    g_kvDirty = NO;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
    g_kvLastModDate = attrs[NSFileModificationDate];
    return YES;
}

static id LCICloudKVGetObject(NSString *key) {
    if (![key isKindOfClass:NSString.class]) return nil;
    @synchronized(g_kvLock) {
        LCICloudKVLoadIfNeededLocked();
        return g_kvStoreDict[key];
    }
}

static void LCICloudKVSetObject(id obj, NSString *key) {
    if (![key isKindOfClass:NSString.class]) return;
    if (obj && ![NSPropertyListSerialization propertyList:obj isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        LCDebugLog(@"iCloud", @"ignored non-plist value for KV key %@", key);
        return;
    }
    @synchronized(g_kvLock) {
        LCICloudKVLoadIfNeededLocked();
        if (obj) {
            g_kvStoreDict[key] = [obj copy];
        } else {
            [g_kvStoreDict removeObjectForKey:key];
        }
        g_kvDirty = YES;
        LCICloudKVPersistLocked();
    }
}

static id hook_UKVS_objectForKey(id self, SEL _cmd, NSString *key) { return LCICloudKVGetObject(key); }
static void hook_UKVS_setObject_forKey(id self, SEL _cmd, id obj, NSString *key) { LCICloudKVSetObject(obj, key); }
static void hook_UKVS_removeObjectForKey(id self, SEL _cmd, NSString *key) { LCICloudKVSetObject(nil, key); }

static NSString *hook_UKVS_stringForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSString.class] ? val : nil;
}
static NSArray *hook_UKVS_arrayForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSArray.class] ? val : nil;
}
static NSDictionary *hook_UKVS_dictionaryForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSDictionary.class] ? val : nil;
}
static NSData *hook_UKVS_dataForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSData.class] ? val : nil;
}
static long long hook_UKVS_longLongForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSNumber.class] ? [val longLongValue] : 0;
}
static double hook_UKVS_doubleForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSNumber.class] ? [val doubleValue] : 0.0;
}
static BOOL hook_UKVS_boolForKey(id self, SEL _cmd, NSString *key) {
    id val = LCICloudKVGetObject(key);
    return [val isKindOfClass:NSNumber.class] ? [val boolValue] : NO;
}

static void hook_UKVS_setString_forKey(id self, SEL _cmd, NSString *val, NSString *key) { LCICloudKVSetObject(val, key); }
static void hook_UKVS_setArray_forKey(id self, SEL _cmd, NSArray *val, NSString *key) { LCICloudKVSetObject(val, key); }
static void hook_UKVS_setDictionary_forKey(id self, SEL _cmd, NSDictionary *val, NSString *key) { LCICloudKVSetObject(val, key); }
static void hook_UKVS_setData_forKey(id self, SEL _cmd, NSData *val, NSString *key) { LCICloudKVSetObject(val, key); }
static void hook_UKVS_setLongLong_forKey(id self, SEL _cmd, long long val, NSString *key) { LCICloudKVSetObject(@(val), key); }
static void hook_UKVS_setDouble_forKey(id self, SEL _cmd, double val, NSString *key) { LCICloudKVSetObject(@(val), key); }
static void hook_UKVS_setBool_forKey(id self, SEL _cmd, BOOL val, NSString *key) { LCICloudKVSetObject(@(val), key); }

static NSDictionary<NSString *, id> *hook_UKVS_dictionaryRepresentation(id self, SEL _cmd) {
    @synchronized(g_kvLock) {
        LCICloudKVLoadIfNeededLocked();
        return [g_kvStoreDict copy];
    }
}

static BOOL hook_UKVS_synchronize(id self, SEL _cmd) {
    NSArray<NSString *> *changedKeys = nil;
    @synchronized(g_kvLock) {
        LCICloudKVLoadIfNeededLocked();
        NSURL *url = LCICloudKVStoreURL();
        NSDictionary *attrs = url ? [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil] : nil;
        NSDate *diskModDate = attrs[NSFileModificationDate];
        if (!g_kvDirty && diskModDate && (!g_kvLastModDate || [diskModDate compare:g_kvLastModDate] == NSOrderedDescending)) {
            NSData *data = [NSData dataWithContentsOfURL:url];
            id plist = data.length > 0
                ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers format:NULL error:nil]
                : nil;
            if ([plist isKindOfClass:NSMutableDictionary.class]) {
                NSMutableDictionary *newDict = (NSMutableDictionary *)plist;
                NSMutableSet<NSString *> *allKeys = [NSMutableSet setWithArray:g_kvStoreDict.allKeys];
                [allKeys addObjectsFromArray:newDict.allKeys];
                NSMutableArray<NSString *> *diff = [NSMutableArray array];
                for (NSString *key in allKeys) {
                    id oldVal = g_kvStoreDict[key];
                    id newVal = newDict[key];
                    if (oldVal == newVal) continue;
                    if (!oldVal || !newVal || ![oldVal isEqual:newVal]) {
                        [diff addObject:key];
                    }
                }
                g_kvStoreDict = newDict;
                g_kvLastModDate = diskModDate;
                if (diff.count > 0) {
                    changedKeys = [diff copy];
                }
            }
        } else if (g_kvDirty) {
            LCICloudKVPersistLocked();
        }
    }
    if (changedKeys.count > 0) {
        NSDictionary *userInfo = @{
            NSUbiquitousKeyValueStoreChangeReasonKey: @(NSUbiquitousKeyValueStoreServerChange),
            NSUbiquitousKeyValueStoreChangedKeysKey: changedKeys,
        };
        dispatch_block_t postBlock = ^{
            [NSNotificationCenter.defaultCenter postNotificationName:NSUbiquitousKeyValueStoreDidChangeExternallyNotification
                                                              object:self
                                                            userInfo:userInfo];
        };
        if (NSThread.isMainThread) {
            postBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), postBlock);
        }
    }
    return YES;
}

// MARK: - Initialization

void LCICloudStorageHooksInit(NSString *guestBundleId, NSDictionary *guestAppInfo, NSString *guestHome, NSString *dataUUID, NSURL *externalRootURL, BOOL isExternalBacking) {
    if (!g_iCloudStateLock) {
        g_iCloudStateLock = [[NSObject alloc] init];
        g_kvLock = [[NSObject alloc] init];
        g_knownContainerIDs = [NSMutableOrderedSet orderedSet];
        g_containerURLCache = [NSMutableDictionary dictionary];
    }

    NSURL *rootURL = nil;
    if (isExternalBacking && [externalRootURL isKindOfClass:NSURL.class] && externalRootURL.isFileURL) {
        g_retainedExternalRootURL = externalRootURL;
        rootURL = externalRootURL;
        g_isExternalBacking = YES;
    } else {
        g_retainedExternalRootURL = nil;
        NSString *localRoot = [guestHome stringByAppendingPathComponent:@"Library/LCUbiquity"];
        rootURL = [NSURL fileURLWithPath:localRoot isDirectory:YES];
        g_isExternalBacking = NO;
    }

    struct stat rootStat;
    if (stat(rootURL.fileSystemRepresentation, &rootStat) != 0 || !S_ISDIR(rootStat.st_mode)) {
        NSError *dirError = nil;
        if (![NSFileManager.defaultManager createDirectoryAtURL:rootURL withIntermediateDirectories:YES attributes:nil error:&dirError]) {
            LCDebugLog(@"iCloud", @"failed to create root dir %@: %@", rootURL.path, dirError.localizedDescription);
        }
    }

    g_ubiquityBaseRootURL = rootURL;
    NSMutableOrderedSet<NSString *> *prefixes = [NSMutableOrderedSet orderedSet];
    NSString *normRaw = LCICloudNormalizePath(rootURL.path);
    if (normRaw.length > 0) [prefixes addObject:normRaw];
    NSString *normResolved = LCICloudNormalizePath(rootURL.path.stringByResolvingSymlinksInPath);
    if (normResolved.length > 0) [prefixes addObject:normResolved];
    g_managedRootPrefixes = prefixes.array;

    NSDictionary *origEnts = [guestAppInfo[@"LCOriginalEntitlements"] isKindOfClass:NSDictionary.class]
        ? guestAppInfo[@"LCOriginalEntitlements"] : nil;
    NSArray *declaredIDs = [origEnts[@"com.apple.developer.icloud-container-identifiers"] isKindOfClass:NSArray.class]
        ? origEnts[@"com.apple.developer.icloud-container-identifiers"] : nil;

    @synchronized(g_iCloudStateLock) {
        [g_knownContainerIDs removeAllObjects];
        [g_containerURLCache removeAllObjects];
        NSString *firstDeclared = nil;
        for (id entry in declaredIDs) {
            if ([entry isKindOfClass:NSString.class] && [(NSString *)entry length] > 0) {
                if (!firstDeclared) firstDeclared = (NSString *)entry;
                [g_knownContainerIDs addObject:LCICloudSanitizeContainerIdentifier((NSString *)entry)];
            }
        }
        g_defaultContainerID = firstDeclared.length > 0
            ? firstDeclared
            : (guestBundleId.length > 0 ? [@"iCloud." stringByAppendingString:guestBundleId] : @"default");
        [g_knownContainerIDs insertObject:LCICloudSanitizeContainerIdentifier(g_defaultContainerID) atIndex:0];
    }

    @synchronized(g_kvLock) {
        g_kvLoaded = NO;
        g_kvDirty = NO;
        g_kvStoreDict = nil;
        g_kvLastModDate = nil;
    }

    NSString *tokenSeed = g_isExternalBacking
        ? [@"LCUbiquityIdentityToken:external:" stringByAppendingString:(normRaw ?: rootURL.path)]
        : [@"LCUbiquityIdentityToken:local:" stringByAppendingString:(dataUUID.length > 0 ? dataUUID : (guestHome ?: @""))];
    g_ubiquityIdentityToken = LCICloudMakeIdentityToken(tokenSeed);
    g_iCloudHooksActive = YES;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class fmClass = NSFileManager.class;
        LCICloudInstallHook(fmClass, @selector(ubiquityIdentityToken), (IMP)hook_NSFM_ubiquityIdentityToken, (IMP *)&orig_NSFM_ubiquityIdentityToken);
        LCICloudInstallHook(fmClass, @selector(URLForUbiquityContainerIdentifier:), (IMP)hook_NSFM_URLForUbiquityContainerIdentifier, (IMP *)&orig_NSFM_URLForUbiquityContainerIdentifier);
        LCICloudInstallHook(fmClass, @selector(isUbiquitousItemAtURL:), (IMP)hook_NSFM_isUbiquitousItemAtURL, (IMP *)&orig_NSFM_isUbiquitousItemAtURL);
        LCICloudInstallHook(fmClass, @selector(setUbiquitous:itemAtURL:destinationURL:error:), (IMP)hook_NSFM_setUbiquitous, (IMP *)&orig_NSFM_setUbiquitous);
        LCICloudInstallHook(fmClass, @selector(startDownloadingUbiquitousItemAtURL:error:), (IMP)hook_NSFM_startDownloading, (IMP *)&orig_NSFM_startDownloading);
        LCICloudInstallHook(fmClass, @selector(evictUbiquitousItemAtURL:error:), (IMP)hook_NSFM_evictUbiquitousItem, (IMP *)&orig_NSFM_evictUbiquitousItem);
        LCICloudInstallHook(fmClass, @selector(URLForPublishingUbiquitousItemAtURL:expirationDate:error:), (IMP)hook_NSFM_URLForPublishing, (IMP *)&orig_NSFM_URLForPublishing);

        Class urlClass = NSURL.class;
        LCICloudInstallHook(urlClass, @selector(getResourceValue:forKey:error:), (IMP)hook_NSURL_getResourceValue, (IMP *)&orig_NSURL_getResourceValue);
        LCICloudInstallHook(urlClass, @selector(resourceValuesForKeys:error:), (IMP)hook_NSURL_resourceValuesForKeys, (IMP *)&orig_NSURL_resourceValuesForKeys);

        Class mqClass = NSMetadataQuery.class;
        LCICloudInstallHook(mqClass, @selector(startQuery), (IMP)hook_NSMQ_startQuery, (IMP *)&orig_NSMQ_startQuery);
        LCICloudInstallHook(mqClass, @selector(stopQuery), (IMP)hook_NSMQ_stopQuery, (IMP *)&orig_NSMQ_stopQuery);
        LCICloudInstallHook(mqClass, @selector(isStarted), (IMP)hook_NSMQ_isStarted, (IMP *)&orig_NSMQ_isStarted);
        LCICloudInstallHook(mqClass, @selector(isGathering), (IMP)hook_NSMQ_isGathering, (IMP *)&orig_NSMQ_isGathering);
        LCICloudInstallHook(mqClass, @selector(isStopped), (IMP)hook_NSMQ_isStopped, (IMP *)&orig_NSMQ_isStopped);
        LCICloudInstallHook(mqClass, @selector(disableUpdates), (IMP)hook_NSMQ_disableUpdates, (IMP *)&orig_NSMQ_disableUpdates);
        LCICloudInstallHook(mqClass, @selector(enableUpdates), (IMP)hook_NSMQ_enableUpdates, (IMP *)&orig_NSMQ_enableUpdates);
        LCICloudInstallHook(mqClass, @selector(results), (IMP)hook_NSMQ_results, (IMP *)&orig_NSMQ_results);
        LCICloudInstallHook(mqClass, @selector(resultCount), (IMP)hook_NSMQ_resultCount, (IMP *)&orig_NSMQ_resultCount);
        LCICloudInstallHook(mqClass, @selector(resultAtIndex:), (IMP)hook_NSMQ_resultAtIndex, (IMP *)&orig_NSMQ_resultAtIndex);
        LCICloudInstallHook(mqClass, @selector(indexOfResult:), (IMP)hook_NSMQ_indexOfResult, (IMP *)&orig_NSMQ_indexOfResult);
        LCICloudInstallHook(mqClass, @selector(enumerateResultsUsingBlock:), (IMP)hook_NSMQ_enumerateResults, (IMP *)&orig_NSMQ_enumerateResults);
        LCICloudInstallHook(mqClass, @selector(enumerateResultsWithOptions:usingBlock:), (IMP)hook_NSMQ_enumerateResultsWithOptions, (IMP *)&orig_NSMQ_enumerateResultsWithOptions);
        LCICloudInstallHook(mqClass, @selector(valueOfAttribute:forResultAtIndex:), (IMP)hook_NSMQ_valueOfAttribute, (IMP *)&orig_NSMQ_valueOfAttribute);

        Class ukvsClass = NSUbiquitousKeyValueStore.class;
        LCICloudInstallHook(ukvsClass, @selector(objectForKey:), (IMP)hook_UKVS_objectForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setObject:forKey:), (IMP)hook_UKVS_setObject_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(removeObjectForKey:), (IMP)hook_UKVS_removeObjectForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(stringForKey:), (IMP)hook_UKVS_stringForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(arrayForKey:), (IMP)hook_UKVS_arrayForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(dictionaryForKey:), (IMP)hook_UKVS_dictionaryForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(dataForKey:), (IMP)hook_UKVS_dataForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(longLongForKey:), (IMP)hook_UKVS_longLongForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(doubleForKey:), (IMP)hook_UKVS_doubleForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(boolForKey:), (IMP)hook_UKVS_boolForKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setString:forKey:), (IMP)hook_UKVS_setString_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setArray:forKey:), (IMP)hook_UKVS_setArray_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setDictionary:forKey:), (IMP)hook_UKVS_setDictionary_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setData:forKey:), (IMP)hook_UKVS_setData_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setLongLong:forKey:), (IMP)hook_UKVS_setLongLong_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setDouble:forKey:), (IMP)hook_UKVS_setDouble_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(setBool:forKey:), (IMP)hook_UKVS_setBool_forKey, NULL);
        LCICloudInstallHook(ukvsClass, @selector(dictionaryRepresentation), (IMP)hook_UKVS_dictionaryRepresentation, NULL);
        LCICloudInstallHook(ukvsClass, @selector(synchronize), (IMP)hook_UKVS_synchronize, NULL);
    });

    LCLaunchLog(@"iCloud", @"init external=%d root=%@ defaultContainer=%@", g_isExternalBacking, g_ubiquityBaseRootURL.path, g_defaultContainerID);
}
