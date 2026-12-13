#import "LCKeychainSQLiteStore.h"
@import SQLite3;
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#define KC(key) ((__bridge NSString *)key)
static NSString *const LCKeychainLegacyRefKey = @"lc-ref";
static const NSUInteger LCKeychainLegacyMaxBytes = 8 * 1024 * 1024;

static NSData *LCKeychainMakeRecordRef(NSString *itemClass) {
    unsigned char bytes[24] = "LCKC";
    const char *cls = itemClass.UTF8String;
    if (cls && strlen(cls) >= 4) memcpy(bytes + 4, cls, 4);
    [NSUUID.UUID getUUIDBytes:bytes + 8];
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static void LCKeychainApplyAFUProtection(NSURL *url) {
#if TARGET_OS_IPHONE
    if (!url) return;
    [NSFileManager.defaultManager setAttributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication}
                                   ofItemAtPath:url.path
                                          error:nil];
#else
    (void)url;
#endif
}

@implementation LCKeychainStoredRow

- (NSData *)encryptionAAD {
    return [LCKeychainSQLiteStore encryptionAADForItemClass:self.itemClass
                                                  recordRef:self.recordRef
                                                     bucket:self.protectionBucket
                                                    aclData:self.acl.serializedACL];
}

- (nullable NSData *)decryptValueWithKeybag:(LCKeychainKeybag *)keybag
                        applicationPassword:(nullable NSData *)appPassword
                                errorStatus:(OSStatus *)status
                                     reason:(NSString **)reason {
    return [keybag decryptData:self.encryptedValue
                        bucket:self.protectionBucket
                           aad:[self encryptionAAD]
           applicationPassword:appPassword
                   errorStatus:status
                        reason:reason];
}

@end

@interface LCKeychainSQLiteStore () {
    sqlite3 *_db;
}
@property(nonatomic, copy) NSURL *directory;
@property(nonatomic, copy) NSURL *dbURL;
@property(nonatomic, strong) LCKeychainKeybag *keybag;
@end

@implementation LCKeychainSQLiteStore

+ (NSData *)encryptionAADForItemClass:(NSString *)itemClass
                            recordRef:(NSData *)recordRef
                               bucket:(LCKeychainProtectionBucket)bucket
                              aclData:(nullable NSData *)aclData {
    NSMutableData *aad = [NSMutableData data];
    NSData *clsBytes = [itemClass dataUsingEncoding:NSUTF8StringEncoding] ?: NSData.data;
    [aad appendData:clsBytes];
    uint8_t sep = 0x1F;
    [aad appendBytes:&sep length:1];
    if (recordRef) [aad appendData:recordRef];
    [aad appendBytes:&sep length:1];
    uint8_t b = (uint8_t)bucket;
    [aad appendBytes:&b length:1];
    [aad appendBytes:&sep length:1];
    if (aclData.length) {
        [aad appendData:[LCKeychainKeybag sha256:aclData]];
    }
    return aad.copy;
}

+ (nullable instancetype)openStoreAtDirectory:(NSURL *)directory
                                  errorStatus:(OSStatus *)status
                                       reason:(NSString **)reason {
    if (!directory) {
        if (status) *status = errSecNotAvailable;
        if (reason) *reason = @"store-unavailable";
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSNumber *isDir = nil, *isSym = nil;
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0700} error:nil] ||
        ![directory getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] || !isDir.boolValue ||
        ![directory getResourceValue:&isSym forKey:NSURLIsSymbolicLinkKey error:nil] || isSym.boolValue) {
        if (status) *status = errSecNotAvailable;
        if (reason) *reason = @"store-directory";
        return nil;
    }
    [directory setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];

    OSStatus bagStatus = errSecSuccess;
    LCKeychainKeybag *keybag = [LCKeychainKeybag keybagForDirectory:directory errorStatus:&bagStatus reason:reason];
    if (!keybag) {
        if (status) *status = bagStatus;
        return nil;
    }

    LCKeychainSQLiteStore *store = [[LCKeychainSQLiteStore alloc] initWithDirectory:directory keybag:keybag];
    OSStatus openStatus = [store openDatabaseWithReason:reason];
    if (openStatus != errSecSuccess) {
        if (status) *status = openStatus;
        return nil;
    }
    if (status) *status = errSecSuccess;
    return store;
}

- (instancetype)initWithDirectory:(NSURL *)directory keybag:(LCKeychainKeybag *)keybag {
    self = [super init];
    if (self) {
        _directory = directory.copy;
        _dbURL = [directory URLByAppendingPathComponent:@"keychain-v3.sqlite3"];
        _keybag = keybag;
    }
    return self;
}

- (void)dealloc {
    [self close];
}

- (void)close {
    if (_db) {
        sqlite3_wal_checkpoint_v2(_db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
        sqlite3_close_v2(_db);
        _db = NULL;
    }
}

- (BOOL)execSQL:(const char *)sql reason:(NSString **)reason {
    char *errMsg = NULL;
    int rc = sqlite3_exec(_db, sql, NULL, NULL, &errMsg);
    if (rc != SQLITE_OK) {
        if (errMsg) sqlite3_free(errMsg);
        if (reason && !*reason) *reason = @"sqlite-exec-failed";
        return NO;
    }
    return YES;
}

- (OSStatus)openDatabaseWithReason:(NSString **)reason {
    int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX;
    int rc = sqlite3_open_v2(self.dbURL.fileSystemRepresentation, &_db, flags, NULL);
    if (rc != SQLITE_OK || !_db) {
        if (_db) {
            sqlite3_close_v2(_db);
            _db = NULL;
        }
        if (reason) *reason = @"sqlite-open-failed";
        return errSecNotAvailable;
    }

    sqlite3_busy_timeout(_db, 5000);
    if (![self execSQL:"PRAGMA journal_mode=WAL;" reason:reason] ||
        ![self execSQL:"PRAGMA synchronous=FULL;" reason:reason] ||
        ![self execSQL:"PRAGMA temp_store=MEMORY;" reason:reason]) {
        [self close];
        return errSecNotAvailable;
    }

    static const char *schemaSQL =
        "CREATE TABLE IF NOT EXISTS meta ("
        "  key TEXT PRIMARY KEY,"
        "  value BLOB"
        ");"
        "CREATE TABLE IF NOT EXISTS items ("
        "  ref BLOB PRIMARY KEY,"
        "  item_class TEXT NOT NULL,"
        "  access_group TEXT NOT NULL DEFAULT '',"
        "  synchronizable INTEGER NOT NULL DEFAULT 0,"
        "  identity_hash BLOB NOT NULL UNIQUE,"
        "  accessible TEXT NOT NULL,"
        "  protection_bucket INTEGER NOT NULL,"
        "  token_id TEXT,"
        "  creation_date REAL NOT NULL,"
        "  modification_date REAL NOT NULL,"
        "  account_str TEXT,"
        "  account_bin BLOB,"
        "  service TEXT,"
        "  server TEXT,"
        "  label TEXT,"
        "  application_label BLOB,"
        "  application_tag BLOB,"
        "  key_class TEXT,"
        "  key_type TEXT,"
        "  public_key_hash BLOB,"
        "  issuer BLOB,"
        "  serial_number BLOB,"
        "  attributes_plist BLOB NOT NULL,"
        "  acl_data BLOB,"
        "  acl_policy_plist BLOB,"
        "  encrypted_value BLOB NOT NULL"
        ");"
        "CREATE INDEX IF NOT EXISTS idx_items_class_group ON items(item_class, access_group);"
        "CREATE INDEX IF NOT EXISTS idx_items_service_account ON items(item_class, service, account_str);"
        "CREATE INDEX IF NOT EXISTS idx_items_server_account ON items(item_class, server, account_str);"
        "CREATE INDEX IF NOT EXISTS idx_items_key_lookup ON items(item_class, key_class, key_type, application_label);"
        "CREATE INDEX IF NOT EXISTS idx_items_cert_pubkey ON items(item_class, public_key_hash);"
        "CREATE INDEX IF NOT EXISTS idx_items_token ON items(token_id);";

    if (![self execSQL:schemaSQL reason:reason]) {
        [self close];
        return errSecNotAvailable;
    }

    LCKeychainApplyAFUProtection(self.dbURL);
    LCKeychainApplyAFUProtection([NSURL fileURLWithPath:[self.dbURL.path stringByAppendingString:@"-wal"]]);
    LCKeychainApplyAFUProtection([NSURL fileURLWithPath:[self.dbURL.path stringByAppendingString:@"-shm"]]);

    return errSecSuccess;
}

- (OSStatus)inTransaction:(OSStatus (^)(NSString **reason))block reason:(NSString **)reason {
    if (!_db) {
        if (reason) *reason = @"sqlite-closed";
        return errSecNotAvailable;
    }
    if (![self execSQL:"BEGIN IMMEDIATE;" reason:reason]) {
        return errSecNotAvailable;
    }
    NSString *innerReason = nil;
    OSStatus st = block(&innerReason);
    if (st == errSecSuccess) {
        if (![self execSQL:"COMMIT;" reason:reason]) {
            [self execSQL:"ROLLBACK;" reason:nil];
            return errSecNotAvailable;
        }
        return errSecSuccess;
    }
    [self execSQL:"ROLLBACK;" reason:nil];
    if (reason && innerReason) *reason = innerReason;
    return st;
}

static void LCBindNullableText(sqlite3_stmt *stmt, int idx, id value) {
    if ([value isKindOfClass:NSString.class]) {
        const char *utf8 = [(NSString *)value UTF8String];
        sqlite3_bind_text(stmt, idx, utf8 ?: "", -1, SQLITE_TRANSIENT);
    } else {
        sqlite3_bind_null(stmt, idx);
    }
}

static void LCBindNullableBlob(sqlite3_stmt *stmt, int idx, id value) {
    if ([value isKindOfClass:NSData.class]) {
        NSData *d = (NSData *)value;
        sqlite3_bind_blob(stmt, idx, d.bytes ?: "", (int)d.length, SQLITE_TRANSIENT);
    } else {
        sqlite3_bind_null(stmt, idx);
    }
}

static NSString *LCColumnText(sqlite3_stmt *stmt, int idx) {
    if (sqlite3_column_type(stmt, idx) == SQLITE_NULL) return nil;
    const unsigned char *txt = sqlite3_column_text(stmt, idx);
    int len = sqlite3_column_bytes(stmt, idx);
    if (!txt) return nil;
    return [[NSString alloc] initWithBytes:txt length:(NSUInteger)len encoding:NSUTF8StringEncoding];
}

static NSData *LCColumnBlob(sqlite3_stmt *stmt, int idx) {
    if (sqlite3_column_type(stmt, idx) == SQLITE_NULL) return nil;
    const void *ptr = sqlite3_column_blob(stmt, idx);
    int len = sqlite3_column_bytes(stmt, idx);
    if (len <= 0) return NSData.data;
    return [NSData dataWithBytes:ptr length:(NSUInteger)len];
}

- (nullable NSArray<LCKeychainStoredRow *> *)fetchRowsForClass:(nullable NSString *)itemClass
                                                    recordRefs:(nullable NSSet<NSData *> *)recordRefs
                                                  accessGroups:(nullable NSSet<NSString *> *)accessGroups
                                               exactAttributes:(nullable NSDictionary *)exactAttributes
                                                   errorStatus:(OSStatus *)status
                                                        reason:(NSString **)reason {
    if (!_db) {
        if (status) *status = errSecNotAvailable;
        if (reason) *reason = @"sqlite-closed";
        return nil;
    }

    NSMutableString *sql = [@"SELECT ref, item_class, access_group, synchronizable, identity_hash, "
                            @"accessible, protection_bucket, token_id, creation_date, modification_date, "
                            @"attributes_plist, acl_data, acl_policy_plist, encrypted_value FROM items" mutableCopy];
    NSMutableArray<NSString *> *clauses = [NSMutableArray array];
    NSMutableArray *bindings = [NSMutableArray array];
    if (itemClass.length) {
        [clauses addObject:@"item_class = ?"];
        [bindings addObject:itemClass];
    }
    if (recordRefs.count == 1) {
        [clauses addObject:@"ref = ?"];
        [bindings addObject:recordRefs.anyObject];
    }
    // Empty password fields can match omitted attributes. Leave those and
    // non-text accounts to the full matcher, which also handles defaults.
    BOOL generic = [itemClass isEqual:KC(kSecClassGenericPassword)];
    if (exactAttributes && (generic || [itemClass isEqual:KC(kSecClassInternetPassword)])) {
        NSString *scope = exactAttributes[generic ? KC(kSecAttrService) : KC(kSecAttrServer)];
        if (scope.length) {
            [clauses addObject:generic ? @"service = ?" : @"server = ?"];
            [bindings addObject:scope];
            id account = exactAttributes[KC(kSecAttrAccount)];
            if ([account isKindOfClass:NSString.class] && [account length]) {
                [clauses addObject:@"account_str = ?"];
                [bindings addObject:account];
            }
        }
    }
    if (clauses.count) {
        [sql appendFormat:@" WHERE %@", [clauses componentsJoinedByString:@" AND "]];
    }
    [sql appendString:@" ORDER BY rowid ASC;"];

    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) {
        if (status) *status = errSecNotAvailable;
        if (reason) *reason = @"sqlite-prepare-select";
        return nil;
    }
    int index = 1;
    for (id value in bindings) {
        if ([value isKindOfClass:NSData.class]) LCBindNullableBlob(stmt, index++, value);
        else LCBindNullableText(stmt, index++, value);
    }

    NSMutableArray<LCKeychainStoredRow *> *rows = [NSMutableArray array];
    int rc = SQLITE_OK;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        NSData *ref = LCColumnBlob(stmt, 0);
        if (recordRefs && (!ref || ![recordRefs containsObject:ref])) continue;
        NSString *group = LCColumnText(stmt, 2) ?: @"";
        if (accessGroups && ![accessGroups containsObject:group]) continue;

        NSData *attrData = LCColumnBlob(stmt, 10);
        id decodedAttrs = attrData ? [NSPropertyListSerialization propertyListWithData:attrData options:0 format:nil error:nil] : nil;
        if (![decodedAttrs isKindOfClass:NSDictionary.class]) {
            sqlite3_finalize(stmt);
            if (status) *status = errSecDecode;
            if (reason) *reason = @"sqlite-corrupt-attributes";
            return nil;
        }

        NSData *aclData = LCColumnBlob(stmt, 11);
        NSData *aclPolicyData = LCColumnBlob(stmt, 12);
        NSDictionary *aclPolicy = nil;
        if (aclPolicyData.length) {
            id p = [NSPropertyListSerialization propertyListWithData:aclPolicyData options:0 format:nil error:nil];
            if ([p isKindOfClass:NSDictionary.class]) aclPolicy = p;
        }

        LCKeychainStoredRow *row = [LCKeychainStoredRow new];
        row.recordRef = ref;
        row.itemClass = LCColumnText(stmt, 1) ?: @"";
        row.accessGroup = group;
        row.synchronizable = sqlite3_column_int(stmt, 3) != 0;
        row.identityHash = LCColumnBlob(stmt, 4) ?: NSData.data;
        row.accessible = LCColumnText(stmt, 5) ?: KC(kSecAttrAccessibleWhenUnlocked);
        row.protectionBucket = (LCKeychainProtectionBucket)sqlite3_column_int(stmt, 6);
        row.tokenID = LCColumnText(stmt, 7);
        row.creationDate = [NSDate dateWithTimeIntervalSinceReferenceDate:sqlite3_column_double(stmt, 8)];
        row.modificationDate = [NSDate dateWithTimeIntervalSinceReferenceDate:sqlite3_column_double(stmt, 9)];
        row.attributes = decodedAttrs;
        row.acl = [LCKeychainACLRecord fromSerializedACL:aclData policyDictionary:aclPolicy];
        row.encryptedValue = LCColumnBlob(stmt, 13) ?: NSData.data;
        [rows addObject:row];
    }
    sqlite3_finalize(stmt);
    if (rc != SQLITE_DONE) {
        if (status) *status = errSecNotAvailable;
        if (reason) *reason = @"sqlite-step-select";
        return nil;
    }
    if (status) *status = errSecSuccess;
    return rows.copy;
}

- (OSStatus)insertRow:(LCKeychainStoredRow *)row
            plaintext:(NSData *)plaintext
  applicationPassword:(nullable NSData *)appPassword
               reason:(NSString **)reason {
    if (!_db) {
        if (reason) *reason = @"sqlite-closed";
        return errSecNotAvailable;
    }

    OSStatus cryptoStatus = errSecSuccess;
    NSData *encrypted = [self.keybag encryptData:(plaintext ?: NSData.data)
                                          bucket:row.protectionBucket
                                             aad:[row encryptionAAD]
                             applicationPassword:appPassword
                                     errorStatus:&cryptoStatus
                                          reason:reason];
    if (!encrypted) return cryptoStatus;
    row.encryptedValue = encrypted;

    NSData *attrPlist = [NSPropertyListSerialization dataWithPropertyList:row.attributes
                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    if (!attrPlist) {
        if (reason) *reason = @"store-encode-attributes";
        return errSecAllocate;
    }
    NSData *aclPolicyPlist = nil;
    if (row.acl) {
        aclPolicyPlist = [NSPropertyListSerialization dataWithPropertyList:[row.acl toPolicyDictionary]
                                                                    format:NSPropertyListBinaryFormat_v1_0
                                                                   options:0
                                                                     error:nil];
    }

    static const char *sql =
        "INSERT INTO items ("
        "  ref, item_class, access_group, synchronizable, identity_hash, accessible, protection_bucket, token_id,"
        "  creation_date, modification_date, account_str, account_bin, service, server, label,"
        "  application_label, application_tag, key_class, key_type, public_key_hash, issuer, serial_number,"
        "  attributes_plist, acl_data, acl_policy_plist, encrypted_value"
        ") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);";

    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, sql, -1, &stmt, NULL) != SQLITE_OK) {
        if (reason) *reason = @"sqlite-prepare-insert";
        return errSecNotAvailable;
    }

    NSDictionary *attrs = row.attributes;
    id account = attrs[KC(kSecAttrAccount)];

    LCBindNullableBlob(stmt, 1, row.recordRef);
    LCBindNullableText(stmt, 2, row.itemClass);
    LCBindNullableText(stmt, 3, row.accessGroup ?: @"");
    sqlite3_bind_int(stmt, 4, row.synchronizable ? 1 : 0);
    LCBindNullableBlob(stmt, 5, row.identityHash);
    LCBindNullableText(stmt, 6, row.accessible);
    sqlite3_bind_int(stmt, 7, (int)row.protectionBucket);
    LCBindNullableText(stmt, 8, row.tokenID);
    sqlite3_bind_double(stmt, 9, row.creationDate.timeIntervalSinceReferenceDate);
    sqlite3_bind_double(stmt, 10, row.modificationDate.timeIntervalSinceReferenceDate);
    LCBindNullableText(stmt, 11, [account isKindOfClass:NSString.class] ? account : nil);
    LCBindNullableBlob(stmt, 12, [account isKindOfClass:NSData.class] ? account : nil);
    LCBindNullableText(stmt, 13, attrs[KC(kSecAttrService)]);
    LCBindNullableText(stmt, 14, attrs[KC(kSecAttrServer)]);
    LCBindNullableText(stmt, 15, attrs[KC(kSecAttrLabel)]);
    LCBindNullableBlob(stmt, 16, attrs[KC(kSecAttrApplicationLabel)]);
    LCBindNullableBlob(stmt, 17, attrs[KC(kSecAttrApplicationTag)]);
    LCBindNullableText(stmt, 18, attrs[KC(kSecAttrKeyClass)]);
    LCBindNullableText(stmt, 19, attrs[KC(kSecAttrKeyType)]);
    LCBindNullableBlob(stmt, 20, attrs[KC(kSecAttrPublicKeyHash)]);
    LCBindNullableBlob(stmt, 21, attrs[KC(kSecAttrIssuer)]);
    LCBindNullableBlob(stmt, 22, attrs[KC(kSecAttrSerialNumber)]);
    LCBindNullableBlob(stmt, 23, attrPlist);
    LCBindNullableBlob(stmt, 24, row.acl.serializedACL);
    LCBindNullableBlob(stmt, 25, aclPolicyPlist);
    LCBindNullableBlob(stmt, 26, row.encryptedValue);

    int rc = sqlite3_step(stmt);
    sqlite3_finalize(stmt);
    if (rc == SQLITE_CONSTRAINT || rc == SQLITE_CONSTRAINT_UNIQUE || rc == SQLITE_CONSTRAINT_PRIMARYKEY) {
        if (reason) *reason = @"duplicate-item";
        return errSecDuplicateItem;
    }
    if (rc != SQLITE_DONE) {
        if (reason) *reason = @"sqlite-step-insert";
        return errSecNotAvailable;
    }
    return errSecSuccess;
}

- (OSStatus)updateRow:(LCKeychainStoredRow *)row
         newPlaintext:(nullable NSData *)newPlaintext
  applicationPassword:(nullable NSData *)appPassword
               reason:(NSString **)reason {
    if (!_db) {
        if (reason) *reason = @"sqlite-closed";
        return errSecNotAvailable;
    }

    if (newPlaintext) {
        OSStatus cryptoStatus = errSecSuccess;
        NSData *encrypted = [self.keybag encryptData:newPlaintext
                                              bucket:row.protectionBucket
                                                 aad:[row encryptionAAD]
                                 applicationPassword:appPassword
                                         errorStatus:&cryptoStatus
                                              reason:reason];
        if (!encrypted) return cryptoStatus;
        row.encryptedValue = encrypted;
    }

    NSData *attrPlist = [NSPropertyListSerialization dataWithPropertyList:row.attributes
                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    if (!attrPlist) {
        if (reason) *reason = @"store-encode-attributes";
        return errSecAllocate;
    }
    NSData *aclPolicyPlist = nil;
    if (row.acl) {
        aclPolicyPlist = [NSPropertyListSerialization dataWithPropertyList:[row.acl toPolicyDictionary]
                                                                    format:NSPropertyListBinaryFormat_v1_0
                                                                   options:0
                                                                     error:nil];
    }

    static const char *sql =
        "UPDATE items SET "
        "  access_group=?, synchronizable=?, identity_hash=?, accessible=?, protection_bucket=?, token_id=?,"
        "  modification_date=?, account_str=?, account_bin=?, service=?, server=?, label=?,"
        "  application_label=?, application_tag=?, key_class=?, key_type=?, public_key_hash=?, issuer=?, serial_number=?,"
        "  attributes_plist=?, acl_data=?, acl_policy_plist=?, encrypted_value=? "
        "WHERE ref=?;";

    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, sql, -1, &stmt, NULL) != SQLITE_OK) {
        if (reason) *reason = @"sqlite-prepare-update";
        return errSecNotAvailable;
    }

    NSDictionary *attrs = row.attributes;
    id account = attrs[KC(kSecAttrAccount)];

    LCBindNullableText(stmt, 1, row.accessGroup ?: @"");
    sqlite3_bind_int(stmt, 2, row.synchronizable ? 1 : 0);
    LCBindNullableBlob(stmt, 3, row.identityHash);
    LCBindNullableText(stmt, 4, row.accessible);
    sqlite3_bind_int(stmt, 5, (int)row.protectionBucket);
    LCBindNullableText(stmt, 6, row.tokenID);
    sqlite3_bind_double(stmt, 7, row.modificationDate.timeIntervalSinceReferenceDate);
    LCBindNullableText(stmt, 8, [account isKindOfClass:NSString.class] ? account : nil);
    LCBindNullableBlob(stmt, 9, [account isKindOfClass:NSData.class] ? account : nil);
    LCBindNullableText(stmt, 10, attrs[KC(kSecAttrService)]);
    LCBindNullableText(stmt, 11, attrs[KC(kSecAttrServer)]);
    LCBindNullableText(stmt, 12, attrs[KC(kSecAttrLabel)]);
    LCBindNullableBlob(stmt, 13, attrs[KC(kSecAttrApplicationLabel)]);
    LCBindNullableBlob(stmt, 14, attrs[KC(kSecAttrApplicationTag)]);
    LCBindNullableText(stmt, 15, attrs[KC(kSecAttrKeyClass)]);
    LCBindNullableText(stmt, 16, attrs[KC(kSecAttrKeyType)]);
    LCBindNullableBlob(stmt, 17, attrs[KC(kSecAttrPublicKeyHash)]);
    LCBindNullableBlob(stmt, 18, attrs[KC(kSecAttrIssuer)]);
    LCBindNullableBlob(stmt, 19, attrs[KC(kSecAttrSerialNumber)]);
    LCBindNullableBlob(stmt, 20, attrPlist);
    LCBindNullableBlob(stmt, 21, row.acl.serializedACL);
    LCBindNullableBlob(stmt, 22, aclPolicyPlist);
    LCBindNullableBlob(stmt, 23, row.encryptedValue);
    LCBindNullableBlob(stmt, 24, row.recordRef);

    int rc = sqlite3_step(stmt);
    sqlite3_finalize(stmt);
    if (rc == SQLITE_CONSTRAINT || rc == SQLITE_CONSTRAINT_UNIQUE) {
        if (reason) *reason = @"duplicate-item";
        return errSecDuplicateItem;
    }
    if (rc != SQLITE_DONE) {
        if (reason) *reason = @"sqlite-step-update";
        return errSecNotAvailable;
    }
    return errSecSuccess;
}

- (OSStatus)deleteRowsWithRefs:(NSArray<NSData *> *)refs reason:(NSString **)reason {
    if (!_db) {
        if (reason) *reason = @"sqlite-closed";
        return errSecNotAvailable;
    }
    if (!refs.count) return errSecSuccess;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, "DELETE FROM items WHERE ref = ?;", -1, &stmt, NULL) != SQLITE_OK) {
        if (reason) *reason = @"sqlite-prepare-delete";
        return errSecNotAvailable;
    }
    for (NSData *ref in refs) {
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        LCBindNullableBlob(stmt, 1, ref);
        int rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE) {
            sqlite3_finalize(stmt);
            if (reason) *reason = @"sqlite-step-delete";
            return errSecNotAvailable;
        }
    }
    sqlite3_finalize(stmt);
    return errSecSuccess;
}

- (nullable id)metaValueForKey:(NSString *)key {
    if (!_db || !key.length) return nil;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, "SELECT value FROM meta WHERE key = ?;", -1, &stmt, NULL) != SQLITE_OK) return nil;
    LCBindNullableText(stmt, 1, key);
    id result = nil;
    if (sqlite3_step(stmt) == SQLITE_ROW) {
        NSData *blob = LCColumnBlob(stmt, 0);
        if (blob.length) {
            result = [NSPropertyListSerialization propertyListWithData:blob options:0 format:nil error:nil];
        }
    }
    sqlite3_finalize(stmt);
    return result;
}

- (OSStatus)setMetaValue:(nullable id)value forKey:(NSString *)key reason:(NSString **)reason {
    if (!_db || !key.length) return errSecParam;
    if (!value) {
        sqlite3_stmt *stmt = NULL;
        if (sqlite3_prepare_v2(_db, "DELETE FROM meta WHERE key = ?;", -1, &stmt, NULL) != SQLITE_OK) {
            if (reason) *reason = @"sqlite-meta-delete";
            return errSecNotAvailable;
        }
        LCBindNullableText(stmt, 1, key);
        int rc = sqlite3_step(stmt);
        sqlite3_finalize(stmt);
        return rc == SQLITE_DONE ? errSecSuccess : errSecNotAvailable;
    }
    NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:value
                                                                 format:NSPropertyListBinaryFormat_v1_0
                                                                options:0
                                                                  error:nil];
    if (!encoded) {
        if (reason) *reason = @"sqlite-meta-encode";
        return errSecAllocate;
    }
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?);", -1, &stmt, NULL) != SQLITE_OK) {
        if (reason) *reason = @"sqlite-meta-prepare";
        return errSecNotAvailable;
    }
    LCBindNullableText(stmt, 1, key);
    LCBindNullableBlob(stmt, 2, encoded);
    int rc = sqlite3_step(stmt);
    sqlite3_finalize(stmt);
    if (rc != SQLITE_DONE) {
        if (reason) *reason = @"sqlite-meta-step";
        return errSecNotAvailable;
    }
    return errSecSuccess;
}

#pragma mark - Automatic Legacy Plist (v1 / v2) Migration

static NSData *LCReadLegacyPlistFile(NSURL *url, OSStatus *status, NSString **reason, BOOL *denied) {
    if (denied) *denied = NO;
    int fd = open(url.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        if (errno == EACCES || errno == EPERM) {
            if (denied) *denied = YES;
            if (status) *status = errSecInteractionNotAllowed;
        } else if (errno != ENOENT && status) {
            *status = errSecNotAvailable;
            if (reason) *reason = @"legacy-store-open";
        }
        return nil;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > (off_t)LCKeychainLegacyMaxBytes) {
        close(fd);
        if (status) *status = errSecDecode;
        if (reason) *reason = @"legacy-store-invalid-file";
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    uint8_t *buf = data.mutableBytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t n = read(fd, buf + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EACCES || errno == EPERM)) {
            if (denied) *denied = YES;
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
        if (reason) *reason = @"legacy-store-read";
        return nil;
    }
    return data;
}

- (OSStatus)migrateLegacyPlistStoreAtDirectory:(NSURL *)sourceDirectory
                            defaultAccessGroup:(nullable NSString *)defaultAccessGroup
                                    metaMarker:(NSString *)metaMarker
                            retireSourceOnDone:(BOOL)retireSource
                                 validateBlock:(nullable BOOL (^)(NSDictionary *item))validateBlock
                                 identityBlock:(NSData *(^)(NSDictionary *item))identityHashBlock
                                   bucketBlock:(LCKeychainProtectionBucket (^)(NSDictionary *item))bucketBlock
                                        reason:(NSString **)reason {
    if (!sourceDirectory || !metaMarker.length) return errSecSuccess;
    if ([[self metaValueForKey:metaMarker] isEqual:@YES]) return errSecSuccess;

    NSURL *v2Dir = [sourceDirectory URLByAppendingPathComponent:@"items-v2" isDirectory:YES];
    NSURL *v1File = [sourceDirectory URLByAppendingPathComponent:@"items-v1.plist"];
    struct stat st;
    BOOL hasV2 = lstat(v2Dir.fileSystemRepresentation, &st) == 0;
    if (!hasV2 && errno != ENOENT) {
        if (reason) *reason = @"legacy-v2-stat";
        return (errno == EACCES || errno == EPERM) ? errSecInteractionNotAllowed : errSecNotAvailable;
    }
    if (hasV2 && !S_ISDIR(st.st_mode)) return errSecDecode;
    BOOL hasV1 = !hasV2 && lstat(v1File.fileSystemRepresentation, &st) == 0;
    if (!hasV2 && !hasV1 && errno != ENOENT) {
        if (reason) *reason = @"legacy-v1-stat";
        return (errno == EACCES || errno == EPERM) ? errSecInteractionNotAllowed : errSecNotAvailable;
    }
    if (hasV1 && !S_ISREG(st.st_mode)) return errSecDecode;
    if (!hasV2 && !hasV1) {
        return [self inTransaction:^OSStatus(NSString **txReason) {
            return [self setMetaValue:@YES forKey:metaMarker reason:txReason];
        } reason:reason];
    }

    // Cannot migrate unlocked.plist while device/keybag is locked.
    if ([LCKeychainKeybag isSoftwareLockedForDirectory:self.directory]) {
        return errSecSuccess;
    }

    NSMutableArray<NSDictionary *> *legacyItems = [NSMutableArray array];
    NSArray *legacyBlocked = nil;
    NSDictionary *legacyMigration = nil;
    OSStatus readStatus = errSecSuccess;
    BOOL denied = NO;

    if (hasV2) {
        NSData *unlockedData = LCReadLegacyPlistFile([v2Dir URLByAppendingPathComponent:@"unlocked.plist"], &readStatus, reason, &denied);
        if (denied) return errSecSuccess; // Retry when unlocked.
        if (readStatus != errSecSuccess) return readStatus;
        if (unlockedData) {
            id decoded = [NSPropertyListSerialization propertyListWithData:unlockedData options:0 format:nil error:nil];
            if ([decoded isKindOfClass:NSDictionary.class]) {
                NSArray *items = decoded[@"items"];
                if (![items isKindOfClass:NSArray.class]) {
                    if (reason) *reason = @"store-invalid-records";
                    return errSecDecode;
                }
                [legacyItems addObjectsFromArray:items];
                if ([decoded[@"legacy-blocked"] isKindOfClass:NSArray.class]) legacyBlocked = decoded[@"legacy-blocked"];
                if ([decoded[@"migration"] isKindOfClass:NSDictionary.class]) legacyMigration = decoded[@"migration"];
            } else if ([decoded isKindOfClass:NSArray.class]) {
                [legacyItems addObjectsFromArray:decoded];
            } else {
                if (reason) *reason = @"store-invalid-records";
                return errSecDecode;
            }
        }
        NSData *afuData = LCReadLegacyPlistFile([v2Dir URLByAppendingPathComponent:@"after-first-unlock.plist"], &readStatus, reason, &denied);
        if (readStatus != errSecSuccess) return readStatus;
        if (afuData) {
            id afuItems = [NSPropertyListSerialization propertyListWithData:afuData options:0 format:nil error:nil];
            if (![afuItems isKindOfClass:NSArray.class]) {
                if (reason) *reason = @"store-invalid-after-first-unlock";
                return errSecDecode;
            }
            [legacyItems addObjectsFromArray:afuItems];
        }
    } else if (hasV1) {
        NSData *v1Data = LCReadLegacyPlistFile(v1File, &readStatus, reason, &denied);
        if (denied) return errSecSuccess;
        if (readStatus != errSecSuccess) return readStatus;
        if (v1Data) {
            id decoded = [NSPropertyListSerialization propertyListWithData:v1Data options:0 format:nil error:nil];
            if ([decoded isKindOfClass:NSDictionary.class]) {
                NSArray *items = decoded[@"items"];
                if (![items isKindOfClass:NSArray.class]) {
                    if (reason) *reason = @"store-invalid-records";
                    return errSecDecode;
                }
                [legacyItems addObjectsFromArray:items];
                if ([decoded[@"legacy-blocked"] isKindOfClass:NSArray.class]) legacyBlocked = decoded[@"legacy-blocked"];
                if ([decoded[@"migration"] isKindOfClass:NSDictionary.class]) legacyMigration = decoded[@"migration"];
            } else if ([decoded isKindOfClass:NSArray.class]) {
                [legacyItems addObjectsFromArray:decoded];
            } else {
                if (reason) *reason = @"store-invalid-records";
                return errSecDecode;
            }
        }
    }

    // Validate minimum legacy record structure before mutating SQLite.
    for (id entry in legacyItems) {
        if (![entry isKindOfClass:NSDictionary.class] ||
            ![entry[KC(kSecClass)] isKindOfClass:NSString.class] ||
            ![entry[KC(kSecValueData)] isKindOfClass:NSData.class] ||
            ![entry[KC(kSecAttrCreationDate)] isKindOfClass:NSDate.class] ||
            ![entry[KC(kSecAttrModificationDate)] isKindOfClass:NSDate.class] ||
            ![entry[KC(kSecAttrAccessible)] isKindOfClass:NSString.class] ||
            (validateBlock && !validateBlock(entry))) {
            if (reason) *reason = @"store-invalid-records";
            return errSecDecode;
        }
    }

    __block BOOL canRetire = NO;
    OSStatus txStatus = [self inTransaction:^OSStatus(NSString **txReason) {
        if ([[self metaValueForKey:metaMarker] isEqual:@YES]) return errSecSuccess;
        BOOL conflict = NO;

        for (NSDictionary *rawItem in legacyItems) {
            NSMutableDictionary *item = rawItem.mutableCopy;
            NSString *itemClass = item[KC(kSecClass)];
            NSData *valueData = item[KC(kSecValueData)] ?: NSData.data;
            NSData *ref = [item[LCKeychainLegacyRefKey] isKindOfClass:NSData.class] ? item[LCKeychainLegacyRefKey] : LCKeychainMakeRecordRef(itemClass);
            if (!item[KC(kSecAttrAccessGroup)] && defaultAccessGroup.length) {
                item[KC(kSecAttrAccessGroup)] = defaultAccessGroup;
            }
            NSString *group = [item[KC(kSecAttrAccessGroup)] isKindOfClass:NSString.class] ? item[KC(kSecAttrAccessGroup)] : @"";
            NSString *accessible = item[KC(kSecAttrAccessible)];
            LCKeychainProtectionBucket bucket = bucketBlock(item);

            NSMutableDictionary *cleanAttrs = item.mutableCopy;
            [cleanAttrs removeObjectForKey:KC(kSecValueData)];
            [cleanAttrs removeObjectForKey:LCKeychainLegacyRefKey];
            [cleanAttrs removeObjectForKey:KC(kSecAttrAccessControl)];

            LCKeychainStoredRow *row = [LCKeychainStoredRow new];
            row.recordRef = ref;
            row.itemClass = itemClass;
            row.accessGroup = group;
            row.synchronizable = [item[KC(kSecAttrSynchronizable)] boolValue];
            row.identityHash = identityHashBlock(item);
            row.accessible = accessible;
            row.protectionBucket = bucket;
            row.tokenID = [item[KC(kSecAttrTokenID)] isKindOfClass:NSString.class] ? item[KC(kSecAttrTokenID)] : nil;
            row.creationDate = item[KC(kSecAttrCreationDate)];
            row.modificationDate = item[KC(kSecAttrModificationDate)];
            row.attributes = cleanAttrs.copy;
            row.acl = nil;

            OSStatus ins = [self insertRow:row plaintext:valueData applicationPassword:nil reason:txReason];
            if (ins == errSecDuplicateItem) {
                // A duplicate identity alone does not prove the old value was imported.
                OSStatus check = errSecSuccess;
                LCKeychainStoredRow *existing = [self fetchRowsForClass:itemClass
                                                           recordRefs:[NSSet setWithObject:ref]
                                                         accessGroups:nil exactAttributes:nil
                                                          errorStatus:&check reason:nil].firstObject;
                if (!existing || existing.acl || ![existing.attributes isEqual:row.attributes] ||
                    ![existing.identityHash isEqual:row.identityHash] ||
                    ![[existing decryptValueWithKeybag:self.keybag applicationPassword:nil
                                           errorStatus:&check reason:nil] isEqual:valueData]) {
                    conflict = YES;
                }
                continue;
            }
            if (ins != errSecSuccess) return ins;
        }

        if (legacyBlocked.count) {
            NSArray *existingBlocked = [self metaValueForKey:@"legacy-blocked"] ?: @[];
            NSMutableOrderedSet *merged = [NSMutableOrderedSet orderedSetWithArray:existingBlocked];
            [merged addObjectsFromArray:legacyBlocked];
            OSStatus st = [self setMetaValue:merged.array forKey:@"legacy-blocked" reason:txReason];
            if (st != errSecSuccess) return st;
        }
        if (legacyMigration.count) {
            NSMutableDictionary *merged = [[self metaValueForKey:@"migration"] mutableCopy] ?: [NSMutableDictionary dictionary];
            [merged addEntriesFromDictionary:legacyMigration];
            OSStatus st = [self setMetaValue:merged.copy forKey:@"migration" reason:txReason];
            if (st != errSecSuccess) return st;
        }
        // Commit non-conflicting rows once. A second process seeing the marker
        // must not retire the source retained by the transaction owner.
        canRetire = !conflict;
        return [self setMetaValue:@YES forKey:metaMarker reason:txReason];
    } reason:reason];

    if (txStatus != errSecSuccess) return txStatus;

    if (retireSource && canRetire) {
        NSFileManager *fm = NSFileManager.defaultManager;
        if (hasV1) unlink(v1File.fileSystemRepresentation);
        if (hasV2) {
            NSURL *retired = [sourceDirectory URLByAppendingPathComponent:@"items-v2.retired" isDirectory:YES];
            [fm removeItemAtURL:retired error:nil];
            if (rename(v2Dir.fileSystemRepresentation, retired.fileSystemRepresentation) == 0) {
                [fm removeItemAtURL:retired error:nil];
            } else {
                [fm removeItemAtURL:v2Dir error:nil];
            }
        }
    }
    return errSecSuccess;
}

#pragma mark - Backup Checkpoint & Cross-Device Biometry Adaptation

+ (void)checkpointStoreAtDirectory:(NSURL *)directory {
    if (!directory) return;
    NSURL *dbURL = [directory URLByAppendingPathComponent:@"keychain-v3.sqlite3"];
    struct stat st;
    if (lstat(dbURL.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbURL.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL) == SQLITE_OK && db) {
        sqlite3_busy_timeout(db, 3000);
        sqlite3_wal_checkpoint_v2(db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
        sqlite3_close_v2(db);
    }
}

+ (void)adaptBiometryDomainStateForRestoredDirectory:(NSURL *)directory {
    if (!directory) return;
    NSURL *dbURL = [directory URLByAppendingPathComponent:@"keychain-v3.sqlite3"];
    struct stat st;
    if (lstat(dbURL.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbURL.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL) != SQLITE_OK || !db) {
        if (db) sqlite3_close_v2(db);
        return;
    }
    sqlite3_busy_timeout(db, 3000);
    NSData *currentDomainState = [LCKeychainACL currentBiometryDomainState];

    if (sqlite3_exec(db, "BEGIN IMMEDIATE;", NULL, NULL, NULL) == SQLITE_OK) {
        sqlite3_stmt *selStmt = NULL;
        NSMutableArray<NSArray *> *updates = [NSMutableArray array];
        if (sqlite3_prepare_v2(db, "SELECT ref, acl_policy_plist FROM items WHERE acl_policy_plist IS NOT NULL;", -1, &selStmt, NULL) == SQLITE_OK) {
            while (sqlite3_step(selStmt) == SQLITE_ROW) {
                NSData *ref = LCColumnBlob(selStmt, 0);
                NSData *policyBlob = LCColumnBlob(selStmt, 1);
                if (!ref.length || !policyBlob.length) continue;
                id parsed = [NSPropertyListSerialization propertyListWithData:policyBlob options:0 format:nil error:nil];
                if (![parsed isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *policy = parsed;
                if (![policy[@"biometryCurrentSet"] boolValue]) continue;
                NSMutableDictionary *updated = policy.mutableCopy;
                if (currentDomainState.length) {
                    updated[@"biometryDomainState"] = currentDomainState;
                } else {
                    [updated removeObjectForKey:@"biometryDomainState"];
                }
                NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:updated
                                                                             format:NSPropertyListBinaryFormat_v1_0
                                                                            options:0
                                                                              error:nil];
                if (encoded) [updates addObject:@[ref, encoded]];
            }
            sqlite3_finalize(selStmt);
        }

        if (updates.count) {
            sqlite3_stmt *updStmt = NULL;
            if (sqlite3_prepare_v2(db, "UPDATE items SET acl_policy_plist = ? WHERE ref = ?;", -1, &updStmt, NULL) == SQLITE_OK) {
                for (NSArray *pair in updates) {
                    sqlite3_reset(updStmt);
                    sqlite3_clear_bindings(updStmt);
                    LCBindNullableBlob(updStmt, 1, pair[1]);
                    LCBindNullableBlob(updStmt, 2, pair[0]);
                    sqlite3_step(updStmt);
                }
                sqlite3_finalize(updStmt);
            }
        }
        sqlite3_exec(db, "COMMIT;", NULL, NULL, NULL);
    }

    sqlite3_wal_checkpoint_v2(db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
    sqlite3_close_v2(db);
}

@end
