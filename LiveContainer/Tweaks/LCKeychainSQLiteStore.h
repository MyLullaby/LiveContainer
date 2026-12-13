#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import "LCKeychainCrypto.h"
#import "LCKeychainACL.h"

NS_ASSUME_NONNULL_BEGIN

/// Represents a stored row in keychain-v3.sqlite3.
/// Secret value stays encrypted until explicitly decrypted via keybag + ACL check.
@interface LCKeychainStoredRow : NSObject
@property(nonatomic, copy) NSData *recordRef;
@property(nonatomic, copy) NSString *itemClass;
@property(nonatomic, copy) NSString *accessGroup;
@property(nonatomic) BOOL synchronizable;
@property(nonatomic, copy) NSData *identityHash;
@property(nonatomic, copy) NSString *accessible;
@property(nonatomic) LCKeychainProtectionBucket protectionBucket;
@property(nonatomic, copy, nullable) NSString *tokenID;
@property(nonatomic, strong) NSDate *creationDate;
@property(nonatomic, strong) NSDate *modificationDate;
@property(nonatomic, copy) NSDictionary *attributes; // non-secret attributes (without kSecValueData / kSecAttrAccessControl)
@property(nonatomic, strong, nullable) LCKeychainACLRecord *acl;
@property(nonatomic, copy) NSData *encryptedValue;

/// Builds canonical AAD binding ciphertext to row identity, class, bucket, and ACL.
- (NSData *)encryptionAAD;

/// Decrypts the row's secret kSecValueData using the provided keybag and optional app password.
- (nullable NSData *)decryptValueWithKeybag:(LCKeychainKeybag *)keybag
                        applicationPassword:(nullable NSData *)appPassword
                                errorStatus:(OSStatus *_Nullable)status
                                     reason:(NSString *_Nullable *_Nullable)reason;
@end

/// SQLite WAL storage engine for LCManagedKeychain (v3) with automatic lossless migration from v1/v2 plist stores.
@interface LCKeychainSQLiteStore : NSObject

@property(nonatomic, copy, readonly) NSURL *directory;
@property(nonatomic, strong, readonly) LCKeychainKeybag *keybag;

+ (nullable instancetype)openStoreAtDirectory:(NSURL *)directory
                                  errorStatus:(OSStatus *_Nullable)status
                                       reason:(NSString *_Nullable *_Nullable)reason;

/// Close database handle cleanly (checkpoints WAL).
- (void)close;

/// Execute a block inside an exclusive SQLite transaction (BEGIN IMMEDIATE ... COMMIT / ROLLBACK).
- (OSStatus)inTransaction:(OSStatus (^)(NSString *_Nullable *_Nullable reason))block
                   reason:(NSString *_Nullable *_Nullable)reason;

/// Fetch all rows for an optional itemClass (nil = all classes), optionally restricted to recordRefs or accessGroups.
- (nullable NSArray<LCKeychainStoredRow *> *)fetchRowsForClass:(nullable NSString *)itemClass
                                                    recordRefs:(nullable NSSet<NSData *> *)recordRefs
                                                  accessGroups:(nullable NSSet<NSString *> *)accessGroups
                                               exactAttributes:(nullable NSDictionary *)exactAttributes
                                                   errorStatus:(OSStatus *_Nullable)status
                                                        reason:(NSString *_Nullable *_Nullable)reason;

/// Insert a new row (returns errSecDuplicateItem on identity_hash unique conflict).
- (OSStatus)insertRow:(LCKeychainStoredRow *)row
            plaintext:(NSData *)plaintext
  applicationPassword:(nullable NSData *)appPassword
               reason:(NSString *_Nullable *_Nullable)reason;

/// Update an existing row by recordRef (re-encrypting if newPlaintext != nil or bucket/ACL changed).
- (OSStatus)updateRow:(LCKeychainStoredRow *)row
         newPlaintext:(nullable NSData *)newPlaintext
  applicationPassword:(nullable NSData *)appPassword
               reason:(NSString *_Nullable *_Nullable)reason;

/// Delete rows matching the provided recordRefs.
- (OSStatus)deleteRowsWithRefs:(NSArray<NSData *> *)refs
                        reason:(NSString *_Nullable *_Nullable)reason;

/// Read / write metadata blobs in the `meta` table (plist-encoded).
- (nullable id)metaValueForKey:(NSString *)key;
- (OSStatus)setMetaValue:(nullable id)value forKey:(NSString *)key reason:(NSString *_Nullable *_Nullable)reason;

/// Automatically migrate any legacy items-v2 / items-v1 plist store in `sourceDirectory` into this SQLite store.
/// If `defaultAccessGroup` is non-empty, legacy rows with empty accessGroup inherit it.
- (OSStatus)migrateLegacyPlistStoreAtDirectory:(NSURL *)sourceDirectory
                            defaultAccessGroup:(nullable NSString *)defaultAccessGroup
                                    metaMarker:(NSString *)metaMarker
                            retireSourceOnDone:(BOOL)retireSource
                                 validateBlock:(nullable BOOL (^)(NSDictionary *item))validateBlock
                                 identityBlock:(NSData *(^)(NSDictionary *item))identityHashBlock
                                   bucketBlock:(LCKeychainProtectionBucket (^)(NSDictionary *item))bucketBlock
                                        reason:(NSString *_Nullable *_Nullable)reason;

/// Helper to build encryption AAD from components.
+ (NSData *)encryptionAADForItemClass:(NSString *)itemClass
                            recordRef:(NSData *)recordRef
                               bucket:(LCKeychainProtectionBucket)bucket
                              aclData:(nullable NSData *)aclData;

/// Flush and truncate SQLite WAL into keychain-v3.sqlite3 before backup/export.
+ (void)checkpointStoreAtDirectory:(NSURL *)directory;

/// Rebind BiometryCurrentSet domain state snapshots to the current device after restoring a cross-device backup.
+ (void)adaptBiometryDomainStateForRestoredDirectory:(NSURL *)directory;

@end

NS_ASSUME_NONNULL_END
