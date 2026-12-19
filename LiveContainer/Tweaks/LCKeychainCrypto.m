#import "LCKeychainCrypto.h"
#import "LCDebugLog.h"
#import <CommonCrypto/CommonCrypto.h>
#import <CommonCrypto/CommonKeyDerivation.h>
#import <CommonCrypto/CommonRandom.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

static const uint8_t LCKeychainCipherMagic[4] = {'L', 'C', 'K', '1'};
static const uint8_t LCKeychainCipherFlagAppPassword = 1 << 0;
enum {
    LCKeychainKeyLength = 32,
    LCKeychainSaltLength = 16,
    LCKeychainIVLength = 16,
    LCKeychainMACLength = CC_SHA256_DIGEST_LENGTH,
    LCKeychainHeaderLength = 4 + 1 + 16 + 16, // magic + flags + salt + iv
};
static const uint32_t LCKeychainPBKDF2Rounds = 100000;

static void LCKeychainZeroMemory(void *ptr, size_t len) {
    if (!ptr || !len) return;
    memset_s(ptr, len, 0, len);
}

static BOOL LCKeychainConstantTimeEqual(const void *a, const void *b, size_t len) {
    if (!a || !b) return NO;
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    uint8_t diff = 0;
    for (size_t i = 0; i < len; i++) {
        diff |= (uint8_t)(pa[i] ^ pb[i]);
    }
    return diff == 0;
}

static BOOL LCKeychainHKDFDerive(const uint8_t *ikm, size_t ikmLen,
                                 const uint8_t *salt, size_t saltLen,
                                 const uint8_t *info, size_t infoLen,
                                 uint8_t *outKey, size_t outLen) {
    if (!ikm || !ikmLen || !outKey || !outLen || outLen > 255 * CC_SHA256_DIGEST_LENGTH) return NO;
    uint8_t prk[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, salt, saltLen, ikm, ikmLen, prk);

    uint8_t previous[CC_SHA256_DIGEST_LENGTH];
    size_t previousLen = 0;
    size_t generated = 0;
    uint8_t counter = 1;
    while (generated < outLen) {
        CCHmacContext ctx;
        CCHmacInit(&ctx, kCCHmacAlgSHA256, prk, sizeof(prk));
        if (previousLen > 0) CCHmacUpdate(&ctx, previous, previousLen);
        if (info && infoLen > 0) CCHmacUpdate(&ctx, info, infoLen);
        CCHmacUpdate(&ctx, &counter, 1);
        CCHmacFinal(&ctx, previous);
        previousLen = sizeof(previous);
        size_t copyLen = MIN(sizeof(previous), outLen - generated);
        memcpy(outKey + generated, previous, copyLen);
        generated += copyLen;
        counter++;
    }
    LCKeychainZeroMemory(prk, sizeof(prk));
    LCKeychainZeroMemory(previous, sizeof(previous));
    return YES;
}

static NSData *LCKeychainReadProtectedFile(NSURL *url, BOOL *accessDenied, OSStatus *status) {
    if (accessDenied) *accessDenied = NO;
    int fd = open(url.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        if (errno == EACCES || errno == EPERM) {
            if (accessDenied) *accessDenied = YES;
            if (status) *status = errSecInteractionNotAllowed;
        } else if (errno != ENOENT && status) {
            *status = errSecNotAvailable;
        }
        return nil;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 65536) {
        close(fd);
        if (status) *status = errSecDecode;
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    uint8_t *buf = data.mutableBytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t n = read(fd, buf + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EACCES || errno == EPERM)) {
            if (accessDenied) *accessDenied = YES;
            if (status) *status = errSecInteractionNotAllowed;
            close(fd);
            return nil;
        }
        if (n <= 0) break;
        offset += (NSUInteger)n;
    }
    close(fd);
    if (offset != data.length) {
        if (status) *status = errSecNotAvailable;
        return nil;
    }
    return data;
}

static BOOL LCKeychainWriteProtectedFile(NSURL *url, NSData *data, BOOL unlockedOnly) {
    NSDataWritingOptions opts = NSDataWritingAtomic;
#if TARGET_OS_IPHONE
    opts |= unlockedOnly ? NSDataWritingFileProtectionComplete
                         : NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication;
#endif
    return [data writeToURL:url options:opts error:nil];
}

static NSMutableDictionary<NSString *, NSNumber *> *LCKeychainSoftwareLockStates(void) {
    static NSMutableDictionary<NSString *, NSNumber *> *states;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        states = [NSMutableDictionary dictionary];
    });
    return states;
}

static NSMutableDictionary<NSString *, LCKeychainKeybag *> *LCKeychainKeybagCache(void) {
    static NSMutableDictionary<NSString *, LCKeychainKeybag *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
    });
    return cache;
}

static NSString *LCKeychainDirectoryKey(NSURL *directory) {
    return directory.URLByStandardizingPath.path ?: directory.path ?: @"";
}

@interface LCKeychainKeybag () {
    uint8_t _afuKey[32];
    BOOL _hasAFUKey;
    ino_t _afuInode;
    time_t _afuMtimeSec;
    long _afuMtimeNsec;
    uint8_t _unlockedKey[32];
    BOOL _hasUnlockedKey;
    ino_t _unlockedInode;
    time_t _unlockedMtimeSec;
    long _unlockedMtimeNsec;
}
@property(nonatomic, copy) NSURL *directory;
@property(nonatomic, strong) NSLock *keyLock;
@end

@implementation LCKeychainKeybag

+ (void)installLockNotificationsIfNeeded {
#if TARGET_OS_IPHONE
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:UIApplicationProtectedDataWillBecomeUnavailable
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            NSMutableDictionary<NSString *, LCKeychainKeybag *> *cache = LCKeychainKeybagCache();
            @synchronized(cache) {
                for (LCKeychainKeybag *bag in cache.allValues) {
                    [bag evictUnlockedKey];
                }
            }
        }];
        [nc addObserverForName:UIApplicationProtectedDataDidBecomeAvailable
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            NSMutableDictionary<NSString *, LCKeychainKeybag *> *cache = LCKeychainKeybagCache();
            @synchronized(cache) {
                for (LCKeychainKeybag *bag in cache.allValues) {
                    [bag reloadUnlockedKeyIfPossible];
                }
            }
        }];
    });
#endif
}

+ (nullable instancetype)keybagForDirectory:(NSURL *)directory errorStatus:(OSStatus *)status reason:(NSString **)reason {
    [self installLockNotificationsIfNeeded];
    if (!directory) {
        if (status) *status = errSecNotAvailable;
        if (reason) *reason = @"keybag-directory-missing";
        return nil;
    }
    NSString *key = LCKeychainDirectoryKey(directory);
    NSMutableDictionary<NSString *, LCKeychainKeybag *> *cache = LCKeychainKeybagCache();
    LCKeychainKeybag *bag = nil;
    @synchronized(cache) {
        bag = cache[key];
        if (!bag) {
            bag = [[LCKeychainKeybag alloc] initWithDirectory:directory];
            cache[key] = bag;
        }
    }
    OSStatus loadStatus = [bag ensureLoadedWithReason:reason];
    if (loadStatus != errSecSuccess) {
        if (status) *status = loadStatus;
        return nil;
    }
    if (status) *status = errSecSuccess;
    return bag;
}

+ (void)setSoftwareLocked:(BOOL)locked forDirectory:(NSURL *)directory {
    if (!directory) return;
    NSString *key = LCKeychainDirectoryKey(directory);
    NSMutableDictionary<NSString *, NSNumber *> *states = LCKeychainSoftwareLockStates();
    @synchronized(states) {
        states[key] = @(locked);
    }
    NSMutableDictionary<NSString *, LCKeychainKeybag *> *cache = LCKeychainKeybagCache();
    LCKeychainKeybag *bag = nil;
    @synchronized(cache) {
        bag = cache[key];
    }
    if (locked) {
        [bag evictUnlockedKey];
    } else {
        [bag reloadUnlockedKeyIfPossible];
    }
}

+ (BOOL)isSoftwareLockedForDirectory:(NSURL *)directory {
    if (!directory) return NO;
    NSString *key = LCKeychainDirectoryKey(directory);
    NSMutableDictionary<NSString *, NSNumber *> *states = LCKeychainSoftwareLockStates();
    @synchronized(states) {
        return [states[key] boolValue];
    }
}

- (instancetype)initWithDirectory:(NSURL *)directory {
    self = [super init];
    if (self) {
        _directory = directory.copy;
        _keyLock = [NSLock new];
    }
    return self;
}

- (void)dealloc {
    LCKeychainZeroMemory(_afuKey, sizeof(_afuKey));
    LCKeychainZeroMemory(_unlockedKey, sizeof(_unlockedKey));
}

- (void)evictUnlockedKey {
    [self.keyLock lock];
    LCKeychainZeroMemory(_unlockedKey, sizeof(_unlockedKey));
    _hasUnlockedKey = NO;
    [self.keyLock unlock];
}

- (void)reloadUnlockedKeyIfPossible {
    if ([LCKeychainKeybag isSoftwareLockedForDirectory:self.directory]) return;
    [self.keyLock lock];
    if (!_hasUnlockedKey) {
        NSURL *url = [self.directory URLByAppendingPathComponent:@"keybag-unlocked.plist"];
        BOOL denied = NO;
        OSStatus st = errSecSuccess;
        NSData *raw = LCKeychainReadProtectedFile(url, &denied, &st);
        if (raw) {
            NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:raw options:0 format:nil error:nil];
            NSData *keyData = [plist isKindOfClass:NSDictionary.class] ? plist[@"class-key"] : nil;
            if ([keyData isKindOfClass:NSData.class] && keyData.length == LCKeychainKeyLength) {
                memcpy(_unlockedKey, keyData.bytes, LCKeychainKeyLength);
                _hasUnlockedKey = YES;
            }
        }
    }
    [self.keyLock unlock];
}

- (OSStatus)loadOrCreateKeyFile:(NSString *)filename
                   unlockedOnly:(BOOL)unlockedOnly
                      outBuffer:(uint8_t *)outBuffer
                       hasKeyIn:(BOOL *)hasKeyFlag
                        inodeIn:(ino_t *)inodeRef
                     mtimeSecIn:(time_t *)mtimeSecRef
                    mtimeNsecIn:(long *)mtimeNsecRef
                         reason:(NSString **)reason {
    NSURL *url = [self.directory URLByAppendingPathComponent:filename];
    if (unlockedOnly && [LCKeychainKeybag isSoftwareLockedForDirectory:self.directory]) {
        LCKeychainZeroMemory(outBuffer, LCKeychainKeyLength);
        *hasKeyFlag = NO;
        return errSecSuccess; // Unlocked class remains evicted while locked; AFU still works.
    }
    if (*hasKeyFlag) {
        // Verify file wasn't externally replaced/deleted (e.g. backup restore or directory reset).
        struct stat st;
        if (lstat(url.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) &&
            st.st_ino == *inodeRef &&
            st.st_mtimespec.tv_sec == *mtimeSecRef &&
            st.st_mtimespec.tv_nsec == *mtimeNsecRef) {
            return errSecSuccess;
        }
        LCKeychainZeroMemory(outBuffer, LCKeychainKeyLength);
        *hasKeyFlag = NO;
    }

    BOOL denied = NO;
    OSStatus readStatus = errSecSuccess;
    NSData *raw = LCKeychainReadProtectedFile(url, &denied, &readStatus);
    if (denied && unlockedOnly) {
        *hasKeyFlag = NO;
        return errSecSuccess;
    }
    if (readStatus != errSecSuccess) {
        if (reason) *reason = unlockedOnly ? @"keybag-unlocked-read" : @"keybag-afu-read";
        return readStatus;
    }
    if (raw) {
        NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:raw options:0 format:nil error:nil];
        NSData *keyData = [plist isKindOfClass:NSDictionary.class] ? plist[@"class-key"] : nil;
        if (![keyData isKindOfClass:NSData.class] || keyData.length != LCKeychainKeyLength) {
            if (reason) *reason = @"keybag-corrupt";
            return errSecDecode;
        }
        memcpy(outBuffer, keyData.bytes, LCKeychainKeyLength);
        struct stat st;
        if (lstat(url.fileSystemRepresentation, &st) == 0) {
            *inodeRef = st.st_ino;
            *mtimeSecRef = st.st_mtimespec.tv_sec;
            *mtimeNsecRef = st.st_mtimespec.tv_nsec;
        }
        *hasKeyFlag = YES;
        return errSecSuccess;
    }

    // Create fresh software class key under file lock to prevent multi-process race.
    NSURL *lockURL = [self.directory URLByAppendingPathComponent:@"keybag.lock"];
    int lockFd = open(lockURL.fileSystemRepresentation, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lockFd < 0) {
        if (reason) *reason = @"keybag-lock";
        return errSecNotAvailable;
    }
    OSStatus finalStatus = errSecSuccess;
    do {
        // Re-check inside lock in case sibling process created it first.
        raw = LCKeychainReadProtectedFile(url, &denied, &readStatus);
        if (denied && unlockedOnly) {
            *hasKeyFlag = NO;
            break;
        }
        if (readStatus != errSecSuccess) {
            finalStatus = readStatus;
            if (reason) *reason = @"keybag-reread";
            break;
        }
        if (raw) {
            NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:raw options:0 format:nil error:nil];
            NSData *keyData = [plist isKindOfClass:NSDictionary.class] ? plist[@"class-key"] : nil;
            if (![keyData isKindOfClass:NSData.class] || keyData.length != LCKeychainKeyLength) {
                finalStatus = errSecDecode;
                if (reason) *reason = @"keybag-corrupt";
                break;
            }
            memcpy(outBuffer, keyData.bytes, LCKeychainKeyLength);
            struct stat st;
            if (lstat(url.fileSystemRepresentation, &st) == 0) {
                *inodeRef = st.st_ino;
                *mtimeSecRef = st.st_mtimespec.tv_sec;
                *mtimeNsecRef = st.st_mtimespec.tv_nsec;
            }
            *hasKeyFlag = YES;
            break;
        }

        uint8_t generated[LCKeychainKeyLength];
        if (CCRandomGenerateBytes(generated, sizeof(generated)) != kCCSuccess) {
            finalStatus = errSecInternalComponent;
            if (reason) *reason = @"keybag-random-failed";
            break;
        }
        NSDictionary *doc = @{
            @"version": @1,
            @"class": unlockedOnly ? @"unlocked" : @"after-first-unlock",
            @"class-key": [NSData dataWithBytes:generated length:sizeof(generated)],
            @"created": NSDate.date,
        };
        NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:doc
                                                                     format:NSPropertyListBinaryFormat_v1_0
                                                                    options:0
                                                                      error:nil];
        if (!encoded || !LCKeychainWriteProtectedFile(url, encoded, unlockedOnly)) {
            LCKeychainZeroMemory(generated, sizeof(generated));
            finalStatus = errSecNotAvailable;
            if (reason) *reason = @"keybag-write-failed";
            break;
        }
        memcpy(outBuffer, generated, LCKeychainKeyLength);
        LCKeychainZeroMemory(generated, sizeof(generated));
        struct stat st;
        if (lstat(url.fileSystemRepresentation, &st) == 0) {
            *inodeRef = st.st_ino;
            *mtimeSecRef = st.st_mtimespec.tv_sec;
            *mtimeNsecRef = st.st_mtimespec.tv_nsec;
        }
        *hasKeyFlag = YES;
    } while (0);
    close(lockFd);
    return finalStatus;
}

- (OSStatus)ensureLoadedWithReason:(NSString **)reason {
    [self.keyLock lock];
    OSStatus st = [self loadOrCreateKeyFile:@"keybag-afu.plist"
                               unlockedOnly:NO
                                  outBuffer:_afuKey
                                   hasKeyIn:&_hasAFUKey
                                    inodeIn:&_afuInode
                                 mtimeSecIn:&_afuMtimeSec
                                mtimeNsecIn:&_afuMtimeNsec
                                     reason:reason];
    if (st == errSecSuccess) {
        st = [self loadOrCreateKeyFile:@"keybag-unlocked.plist"
                          unlockedOnly:YES
                             outBuffer:_unlockedKey
                              hasKeyIn:&_hasUnlockedKey
                               inodeIn:&_unlockedInode
                            mtimeSecIn:&_unlockedMtimeSec
                           mtimeNsecIn:&_unlockedMtimeNsec
                                reason:reason];
    }
    [self.keyLock unlock];
    return st;
}

- (BOOL)copyClassKeyForBucket:(LCKeychainProtectionBucket)bucket
                    outBuffer:(uint8_t *)outBuffer
                  errorStatus:(OSStatus *)status
                       reason:(NSString **)reason {
    if (bucket == LCKeychainProtectionBucketUnlocked && [LCKeychainKeybag isSoftwareLockedForDirectory:self.directory]) {
        if (status) *status = errSecInteractionNotAllowed;
        if (reason) *reason = @"keybag-locked";
        LCDebugLog(@"Keychain", @"key material unavailable bucket=unlocked state=software-locked directory=%@", self.directory.path);
        return NO;
    }
    [self.keyLock lock];
    if (bucket == LCKeychainProtectionBucketUnlocked && !_hasUnlockedKey) {
        [self loadOrCreateKeyFile:@"keybag-unlocked.plist"
                     unlockedOnly:YES
                        outBuffer:_unlockedKey
                         hasKeyIn:&_hasUnlockedKey
                          inodeIn:&_unlockedInode
                       mtimeSecIn:&_unlockedMtimeSec
                      mtimeNsecIn:&_unlockedMtimeNsec
                           reason:nil];
    }
    BOOL available = (bucket == LCKeychainProtectionBucketAfterFirstUnlock) ? _hasAFUKey : _hasUnlockedKey;
    if (available) {
        memcpy(outBuffer, bucket == LCKeychainProtectionBucketAfterFirstUnlock ? _afuKey : _unlockedKey, LCKeychainKeyLength);
    }
    [self.keyLock unlock];
    if (!available) {
        if (status) *status = errSecInteractionNotAllowed;
        if (reason) *reason = @"keybag-locked";
        LCDebugLog(@"Keychain", @"key material unavailable bucket=%ld state=missing-key directory=%@", (long)bucket, self.directory.path);
        return NO;
    }
    return YES;
}

- (BOOL)deriveItemKeysWithClassKey:(const uint8_t *)classKey
                              salt:(const uint8_t *)salt
                               aad:(NSData *)aad
               applicationPassword:(nullable NSData *)appPassword
                            encKey:(uint8_t *)encKey
                            macKey:(uint8_t *)macKey {
    uint8_t ikm[LCKeychainKeyLength * 2];
    size_t ikmLen = LCKeychainKeyLength;
    memcpy(ikm, classKey, LCKeychainKeyLength);
    if (appPassword) {
        uint8_t pwdKey[LCKeychainKeyLength];
        int kdfRes = CCKeyDerivationPBKDF(kCCPBKDF2,
                                          (const char *)appPassword.bytes ?: "",
                                          appPassword.length,
                                          salt,
                                          LCKeychainSaltLength,
                                          kCCPRFHmacAlgSHA256,
                                          LCKeychainPBKDF2Rounds,
                                          pwdKey,
                                          sizeof(pwdKey));
        if (kdfRes != kCCSuccess) {
            LCKeychainZeroMemory(ikm, sizeof(ikm));
            return NO;
        }
        memcpy(ikm + LCKeychainKeyLength, pwdKey, LCKeychainKeyLength);
        ikmLen = LCKeychainKeyLength * 2;
        LCKeychainZeroMemory(pwdKey, sizeof(pwdKey));
    }

    NSMutableData *encInfo = [NSMutableData dataWithBytes:"LCK1-ENC" length:8];
    if (aad.length) [encInfo appendData:aad];
    NSMutableData *macInfo = [NSMutableData dataWithBytes:"LCK1-MAC" length:8];
    if (aad.length) [macInfo appendData:aad];

    BOOL ok = LCKeychainHKDFDerive(ikm, ikmLen, salt, LCKeychainSaltLength, encInfo.bytes, encInfo.length, encKey, LCKeychainKeyLength) &&
              LCKeychainHKDFDerive(ikm, ikmLen, salt, LCKeychainSaltLength, macInfo.bytes, macInfo.length, macKey, LCKeychainKeyLength);
    LCKeychainZeroMemory(ikm, sizeof(ikm));
    return ok;
}

- (nullable NSData *)encryptData:(NSData *)plaintext
                          bucket:(LCKeychainProtectionBucket)bucket
                             aad:(NSData *)aad
             applicationPassword:(nullable NSData *)applicationPassword
                     errorStatus:(OSStatus *)status
                          reason:(NSString **)reason {
    uint8_t classKey[LCKeychainKeyLength];
    if (![self copyClassKeyForBucket:bucket outBuffer:classKey errorStatus:status reason:reason]) {
        return nil;
    }

    uint8_t salt[LCKeychainSaltLength];
    uint8_t iv[LCKeychainIVLength];
    if (CCRandomGenerateBytes(salt, sizeof(salt)) != kCCSuccess ||
        CCRandomGenerateBytes(iv, sizeof(iv)) != kCCSuccess) {
        LCKeychainZeroMemory(classKey, sizeof(classKey));
        if (status) *status = errSecInternalComponent;
        if (reason) *reason = @"crypto-random-failed";
        return nil;
    }

    uint8_t encKey[LCKeychainKeyLength];
    uint8_t macKey[LCKeychainKeyLength];
    if (![self deriveItemKeysWithClassKey:classKey salt:salt aad:aad applicationPassword:applicationPassword encKey:encKey macKey:macKey]) {
        LCKeychainZeroMemory(classKey, sizeof(classKey));
        if (status) *status = errSecInternalComponent;
        if (reason) *reason = @"crypto-kdf-failed";
        return nil;
    }
    LCKeychainZeroMemory(classKey, sizeof(classKey));

    uint8_t flags = applicationPassword ? LCKeychainCipherFlagAppPassword : 0;
    NSMutableData *output = [NSMutableData dataWithCapacity:LCKeychainHeaderLength + plaintext.length + LCKeychainMACLength];
    [output appendBytes:LCKeychainCipherMagic length:sizeof(LCKeychainCipherMagic)];
    [output appendBytes:&flags length:1];
    [output appendBytes:salt length:sizeof(salt)];
    [output appendBytes:iv length:sizeof(iv)];

    if (plaintext.length > 0) {
        NSMutableData *cipher = [NSMutableData dataWithLength:plaintext.length];
        CCCryptorRef cryptor = NULL;
        CCCryptorStatus cs = CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES,
                                                     ccNoPadding, iv, encKey, sizeof(encKey),
                                                     NULL, 0, 0, kCCModeOptionCTR_BE, &cryptor);
        size_t moved = 0;
        if (cs == kCCSuccess) {
            cs = CCCryptorUpdate(cryptor, plaintext.bytes, plaintext.length, cipher.mutableBytes, cipher.length, &moved);
        }
        if (cryptor) CCCryptorRelease(cryptor);
        if (cs != kCCSuccess || moved != plaintext.length) {
            LCKeychainZeroMemory(encKey, sizeof(encKey));
            LCKeychainZeroMemory(macKey, sizeof(macKey));
            if (status) *status = errSecInternalComponent;
            if (reason) *reason = @"crypto-encrypt-failed";
            return nil;
        }
        [output appendData:cipher];
    }

    uint8_t mac[LCKeychainMACLength];
    CCHmacContext hmacCtx;
    CCHmacInit(&hmacCtx, kCCHmacAlgSHA256, macKey, sizeof(macKey));
    CCHmacUpdate(&hmacCtx, output.bytes, output.length);
    if (aad.length) CCHmacUpdate(&hmacCtx, aad.bytes, aad.length);
    uint64_t aadLenLE = OSSwapHostToLittleInt64((uint64_t)aad.length);
    CCHmacUpdate(&hmacCtx, &aadLenLE, sizeof(aadLenLE));
    CCHmacFinal(&hmacCtx, mac);
    [output appendBytes:mac length:sizeof(mac)];

    LCKeychainZeroMemory(encKey, sizeof(encKey));
    LCKeychainZeroMemory(macKey, sizeof(macKey));
    if (status) *status = errSecSuccess;
    return output.copy;
}

+ (BOOL)ciphertextRequiresApplicationPassword:(NSData *)ciphertext {
    if (![ciphertext isKindOfClass:NSData.class] || ciphertext.length < LCKeychainHeaderLength + LCKeychainMACLength) {
        return NO;
    }
    const uint8_t *bytes = ciphertext.bytes;
    if (memcmp(bytes, LCKeychainCipherMagic, sizeof(LCKeychainCipherMagic)) != 0) return NO;
    return (bytes[4] & LCKeychainCipherFlagAppPassword) != 0;
}

- (nullable NSData *)decryptData:(NSData *)ciphertext
                          bucket:(LCKeychainProtectionBucket)bucket
                             aad:(NSData *)aad
             applicationPassword:(nullable NSData *)applicationPassword
                     errorStatus:(OSStatus *)status
                          reason:(NSString **)reason {
    if (![ciphertext isKindOfClass:NSData.class] || ciphertext.length < LCKeychainHeaderLength + LCKeychainMACLength) {
        if (status) *status = errSecDecode;
        if (reason) *reason = @"crypto-ciphertext-truncated";
        return nil;
    }
    const uint8_t *bytes = ciphertext.bytes;
    if (memcmp(bytes, LCKeychainCipherMagic, sizeof(LCKeychainCipherMagic)) != 0) {
        if (status) *status = errSecDecode;
        if (reason) *reason = @"crypto-magic-mismatch";
        return nil;
    }
    uint8_t flags = bytes[4];
    BOOL needsAppPwd = (flags & LCKeychainCipherFlagAppPassword) != 0;
    if (needsAppPwd && !applicationPassword) {
        if (status) *status = errSecAuthFailed;
        if (reason) *reason = @"application-password-required";
        return nil;
    }

    uint8_t classKey[LCKeychainKeyLength];
    if (![self copyClassKeyForBucket:bucket outBuffer:classKey errorStatus:status reason:reason]) {
        return nil;
    }

    const uint8_t *salt = bytes + 5;
    const uint8_t *iv = bytes + 5 + LCKeychainSaltLength;
    NSUInteger bodyLen = ciphertext.length - LCKeychainMACLength;
    NSUInteger payloadLen = bodyLen - LCKeychainHeaderLength;
    const uint8_t *payload = bytes + LCKeychainHeaderLength;
    const uint8_t *expectedMAC = bytes + bodyLen;

    uint8_t encKey[LCKeychainKeyLength];
    uint8_t macKey[LCKeychainKeyLength];
    if (![self deriveItemKeysWithClassKey:classKey
                                     salt:salt
                                      aad:aad
                      applicationPassword:(needsAppPwd ? applicationPassword : nil)
                                   encKey:encKey
                                   macKey:macKey]) {
        LCKeychainZeroMemory(classKey, sizeof(classKey));
        if (status) *status = errSecInternalComponent;
        if (reason) *reason = @"crypto-kdf-failed";
        return nil;
    }
    LCKeychainZeroMemory(classKey, sizeof(classKey));

    uint8_t actualMAC[LCKeychainMACLength];
    CCHmacContext hmacCtx;
    CCHmacInit(&hmacCtx, kCCHmacAlgSHA256, macKey, sizeof(macKey));
    CCHmacUpdate(&hmacCtx, bytes, bodyLen);
    if (aad.length) CCHmacUpdate(&hmacCtx, aad.bytes, aad.length);
    uint64_t aadLenLE = OSSwapHostToLittleInt64((uint64_t)aad.length);
    CCHmacUpdate(&hmacCtx, &aadLenLE, sizeof(aadLenLE));
    CCHmacFinal(&hmacCtx, actualMAC);

    BOOL macValid = LCKeychainConstantTimeEqual(actualMAC, expectedMAC, LCKeychainMACLength);
    LCKeychainZeroMemory(macKey, sizeof(macKey));
    if (!macValid) {
        LCKeychainZeroMemory(encKey, sizeof(encKey));
        if (status) *status = needsAppPwd ? errSecAuthFailed : errSecDecode;
        if (reason) *reason = needsAppPwd ? @"application-password-mismatch" : @"crypto-mac-mismatch";
        return nil;
    }

    if (payloadLen == 0) {
        LCKeychainZeroMemory(encKey, sizeof(encKey));
        if (status) *status = errSecSuccess;
        return NSData.data;
    }

    NSMutableData *plaintext = [NSMutableData dataWithLength:payloadLen];
    CCCryptorRef cryptor = NULL;
    CCCryptorStatus cs = CCCryptorCreateWithMode(kCCDecrypt, kCCModeCTR, kCCAlgorithmAES,
                                                 ccNoPadding, iv, encKey, sizeof(encKey),
                                                 NULL, 0, 0, kCCModeOptionCTR_BE, &cryptor);
    size_t moved = 0;
    if (cs == kCCSuccess) {
        cs = CCCryptorUpdate(cryptor, payload, payloadLen, plaintext.mutableBytes, plaintext.length, &moved);
    }
    if (cryptor) CCCryptorRelease(cryptor);
    LCKeychainZeroMemory(encKey, sizeof(encKey));
    if (cs != kCCSuccess || moved != payloadLen) {
        if (status) *status = errSecDecode;
        if (reason) *reason = @"crypto-decrypt-failed";
        return nil;
    }
    if (status) *status = errSecSuccess;
    return plaintext.copy;
}

+ (NSData *)sha256:(NSData *)input {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(input.bytes ?: "", (CC_LONG)input.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

@end
