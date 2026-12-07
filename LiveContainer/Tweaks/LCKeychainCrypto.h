#import <Foundation/Foundation.h>
#import <Security/Security.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LCKeychainProtectionBucket) {
    LCKeychainProtectionBucketUnlocked = 0,
    LCKeychainProtectionBucketAfterFirstUnlock = 1,
};

/// Pure-software keybag and authenticated encryption (AES-256-CTR + HMAC-SHA256 via HKDF-SHA256).
/// Zero hardware dependency: keybag files live inside the managed keychain directory so full backups
/// migrate cleanly across devices while still honoring protection buckets and software lock states.
@interface LCKeychainKeybag : NSObject

+ (nullable instancetype)keybagForDirectory:(NSURL *)directory errorStatus:(OSStatus *_Nullable)status reason:(NSString *_Nullable *_Nullable)reason;

/// Manually toggle software lock state (primarily for testing and foreground/background lock emulation).
/// When locked, the in-memory WhenUnlocked class key is zeroed out and operations requiring it return errSecInteractionNotAllowed.
+ (void)setSoftwareLocked:(BOOL)locked forDirectory:(NSURL *)directory;
+ (BOOL)isSoftwareLockedForDirectory:(NSURL *)directory;

/// Encrypt plaintext with the bucket's class key (and optional application password) bound to AAD.
- (nullable NSData *)encryptData:(NSData *)plaintext
                          bucket:(LCKeychainProtectionBucket)bucket
                             aad:(NSData *)aad
             applicationPassword:(nullable NSData *)applicationPassword
                     errorStatus:(OSStatus *_Nullable)status
                          reason:(NSString *_Nullable *_Nullable)reason;

/// Decrypt ciphertext with the bucket's class key (and optional application password) verifying AAD & MAC.
- (nullable NSData *)decryptData:(NSData *)ciphertext
                          bucket:(LCKeychainProtectionBucket)bucket
                             aad:(NSData *)aad
             applicationPassword:(nullable NSData *)applicationPassword
                     errorStatus:(OSStatus *_Nullable)status
                          reason:(NSString *_Nullable *_Nullable)reason;

/// Check whether an encrypted blob requires an application password.
+ (BOOL)ciphertextRequiresApplicationPassword:(NSData *)ciphertext;

/// Compute SHA-256 digest helper.
+ (NSData *)sha256:(NSData *)input;

@end

NS_ASSUME_NONNULL_END
