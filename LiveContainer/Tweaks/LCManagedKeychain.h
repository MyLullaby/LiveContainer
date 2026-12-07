#import <Foundation/Foundation.h>
#import <Security/Security.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, LCKeychainOperation) {
    LCKeychainAdd, LCKeychainCopy, LCKeychainUpdate, LCKeychainDelete,
};

/// Entitlements-derived access group context for a guest process (main app or app extension).
@interface LCKeychainContext : NSObject <NSCopying>
/// Default access group assigned when kSecAttrAccessGroup is omitted on SecItemAdd.
@property(nonatomic, copy, nullable) NSString *defaultAccessGroup;
/// All access groups authorized by the guest's entitlements (keychain-access-groups + application-identifier).
@property(nonatomic, copy, nullable) NSSet<NSString *> *allowedAccessGroups;
/// When YES, queries/writes for groups outside allowedAccessGroups fail with errSecMissingEntitlement.
@property(nonatomic) BOOL enforceAccessGroups;
/// Whether legacy migrated records with empty access_group ("") belong to this caller's default group.
@property(nonatomic) BOOL ownsLegacyEmptyGroup;
/// Guest team identifier prefix (used to normalize TeamID prefixes across ZSign re-signing).
@property(nonatomic, copy, nullable) NSString *teamIdentifier;
/// Optional legacy extension keychain directory to auto-migrate into the shared parent SQLite store.
@property(nonatomic, copy, nullable) NSURL *legacyExtensionDirectory;
/// Peer private bundle IDs to exclude when querying without kSecAttrAccessGroup in permissive mode.
@property(nonatomic, copy, nullable) NSSet<NSString *> *excludedPeerPrivateGroups;
@end

OSStatus LCManagedKeychainPerform(NSURL *directory, LCKeychainOperation operation,
                                  CFDictionaryRef input, CFDictionaryRef _Nullable updates, CFTypeRef _Nullable * _Nullable result);

typedef NSMutableDictionary * _Nullable (^LCKeychainLegacyRead)(NSDictionary *attributes);
OSStatus LCManagedKeychainPerformWithLegacyRead(NSURL *directory, LCKeychainOperation operation,
    CFDictionaryRef input, CFDictionaryRef _Nullable updates, CFTypeRef _Nullable * _Nullable result, LCKeychainLegacyRead _Nullable legacyRead);

// The system adapter returns only records whose ownership it has verified.
typedef OSStatus (^LCKeychainSystemFind)(NSDictionary *selector, BOOL includeData, NSArray<NSDictionary *> * _Nullable * _Nonnull records);
typedef OSStatus (^LCKeychainSystemRemove)(NSString *itemClass, NSData *reference);

@interface LCKeychainMigration : NSObject
@property(nonatomic, copy, nullable) NSURL *oldDirectory;
@property(nonatomic, copy, nullable) LCKeychainSystemFind systemFind;
@property(nonatomic, copy, nullable) LCKeychainSystemRemove systemRemove;
@end

OSStatus LCManagedKeychainPerformMigrating(NSURL *directory, LCKeychainMigration * _Nullable migration,
    LCKeychainOperation operation, CFDictionaryRef input, CFDictionaryRef _Nullable updates, CFTypeRef _Nullable * _Nullable result);

/// Full-featured entry point accepting an entitlements-derived LCKeychainContext.
OSStatus LCManagedKeychainPerformWithContext(NSURL *directory,
                                             LCKeychainContext * _Nullable context,
                                             LCKeychainMigration * _Nullable migration,
                                             LCKeychainOperation operation,
                                             CFDictionaryRef input,
                                             CFDictionaryRef _Nullable updates,
                                             CFTypeRef _Nullable * _Nullable result);

SecKeyRef _Nullable LCManagedCreateRandomKey(NSURL *directory, CFDictionaryRef parameters, CFErrorRef _Nullable * _Nullable error) CF_RETURNS_RETAINED;
SecKeyRef _Nullable LCManagedCreateRandomKeyWithContext(NSURL *directory, LCKeychainContext * _Nullable context, CFDictionaryRef parameters, CFErrorRef _Nullable * _Nullable error) CF_RETURNS_RETAINED;
SecKeyRef _Nullable LCManagedCreateKeyWithData(CFDataRef data, CFDictionaryRef parameters, CFErrorRef _Nullable * _Nullable error) CF_RETURNS_RETAINED;
OSStatus LCManagedGenerateKeyPair(NSURL *directory, CFDictionaryRef parameters, SecKeyRef _Nullable * _Nullable publicKey, SecKeyRef _Nullable * _Nullable privateKey);
OSStatus LCManagedGenerateKeyPairWithContext(NSURL *directory, LCKeychainContext * _Nullable context, CFDictionaryRef parameters, SecKeyRef _Nullable * _Nullable publicKey, SecKeyRef _Nullable * _Nullable privateKey);

/// Managed SecKey metadata & ACL enforcement helpers for SecItem.m hooks.
CFDictionaryRef _Nullable LCManagedCopyKeyAttributes(SecKeyRef key, CFDictionaryRef _Nullable nativeAttributes) CF_RETURNS_RETAINED;
BOOL LCManagedKeyIsExportAllowed(SecKeyRef key, CFErrorRef _Nullable * _Nullable error);
BOOL LCManagedAuthorizePrivateKeyUse(SecKeyRef key, CFErrorRef _Nullable * _Nullable error);

/// Backup / restore helpers: flush SQLite WAL before export, and adapt BiometryCurrentSet to target device after restore.
void LCManagedKeychainCheckpoint(NSURL *directory);
void LCManagedKeychainAdaptAfterRestore(NSURL *directory);

NS_ASSUME_NONNULL_END
