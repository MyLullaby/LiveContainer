#import "LCManagedKeychain.h"
#import "LCKeychainCrypto.h"
#import "LCKeychainACL.h"
#import "LCKeychainSQLiteStore.h"
#import "LCDebugLog.h"
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
@import LocalAuthentication;

#define KC(key) ((__bridge NSString *)key)
static NSString *const LCKeychainRecordRef = @"lc-ref";
static char LCKeychainOwnedSoftwareKeyMarker;
static char LCKeychainManagedKeyMetaKey;

@interface LCKeychainManagedKeyMetadata : NSObject
@property(nonatomic, copy) NSDictionary *storedAttributes;
@property(nonatomic, strong, nullable) LCKeychainACLRecord *acl;
@property(nonatomic, strong, nullable) LAContext *authContext;
@property(nonatomic, copy, nullable) NSString *operationPrompt;
@property(nonatomic) BOOL nonExtractable;
@end

@implementation LCKeychainManagedKeyMetadata
@end

@implementation LCKeychainContext

- (id)copyWithZone:(NSZone *)zone {
    LCKeychainContext *copy = [[LCKeychainContext allocWithZone:zone] init];
    copy.defaultAccessGroup = self.defaultAccessGroup;
    copy.allowedAccessGroups = self.allowedAccessGroups;
    copy.enforceAccessGroups = self.enforceAccessGroups;
    copy.ownsLegacyEmptyGroup = self.ownsLegacyEmptyGroup;
    copy.teamIdentifier = self.teamIdentifier;
    copy.legacyExtensionDirectory = self.legacyExtensionDirectory;
    copy.excludedPeerPrivateGroups = self.excludedPeerPrivateGroups;
    return copy;
}

@end

@implementation LCKeychainMigration
@end

#pragma mark - Attribute Definitions & Helpers

static NSArray *LCKeychainKeyUsageAttributes(void) {
    static NSArray *attributes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        attributes = @[KC(kSecAttrCanEncrypt), KC(kSecAttrCanDecrypt), KC(kSecAttrCanDerive), KC(kSecAttrCanSign),
            KC(kSecAttrCanVerify), KC(kSecAttrCanWrap), KC(kSecAttrCanUnwrap)];
    });
    return attributes;
}

static NSDictionary *LCKeychainAttributeTypes(NSString *itemClass) {
    static NSDictionary *generic, *internet, *keys, *certificates, *identities;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *common = @{
            KC(kSecAttrAccount): NSString.class, KC(kSecAttrAccessGroup): NSString.class,
            KC(kSecAttrLabel): NSString.class, KC(kSecAttrDescription): NSString.class,
            KC(kSecAttrComment): NSString.class, KC(kSecAttrCreator): NSNumber.class,
            KC(kSecAttrType): NSNumber.class, KC(kSecAttrIsInvisible): NSNumber.class,
            KC(kSecAttrIsNegative): NSNumber.class, KC(kSecAttrAccessible): NSString.class,
            KC(kSecAttrSynchronizable): NSObject.class,
            KC(kSecAttrSyncViewHint): NSString.class,
        };
        NSMutableDictionary *attributes = common.mutableCopy;
        [attributes addEntriesFromDictionary:@{KC(kSecAttrService): NSString.class, KC(kSecAttrGeneric): NSData.class}];
        generic = attributes.copy;

        attributes = common.mutableCopy;
        for (NSString *key in @[KC(kSecAttrServer), KC(kSecAttrSecurityDomain), KC(kSecAttrPath),
                                KC(kSecAttrProtocol), KC(kSecAttrAuthenticationType)]) attributes[key] = NSString.class;
        attributes[KC(kSecAttrPort)] = NSNumber.class;
        internet = attributes.copy;

        attributes = [@{
            KC(kSecAttrKeyType): NSString.class,
            KC(kSecAttrKeyClass): NSString.class,
            KC(kSecAttrLabel): NSString.class,
            KC(kSecAttrApplicationTag): NSData.class,
            KC(kSecAttrApplicationLabel): NSData.class,
            KC(kSecAttrKeySizeInBits): NSNumber.class,
            KC(kSecAttrEffectiveKeySize): NSNumber.class,
            KC(kSecAttrIsPermanent): NSNumber.class,
            KC(kSecAttrIsExtractable): NSNumber.class,
            KC(kSecAttrIsSensitive): NSNumber.class,
            KC(kSecAttrTokenID): NSString.class,
            KC(kSecAttrAccessGroup): NSString.class,
            KC(kSecAttrAccessible): NSString.class,
            KC(kSecAttrSynchronizable): NSObject.class,
            KC(kSecAttrSyncViewHint): NSString.class,
        } mutableCopy];
        for (NSString *key in LCKeychainKeyUsageAttributes()) attributes[key] = NSNumber.class;
        keys = attributes.copy;

        certificates = @{
            KC(kSecAttrLabel): NSString.class,
            KC(kSecAttrAccessGroup): NSString.class,
            KC(kSecAttrAccessible): NSString.class,
            KC(kSecAttrSynchronizable): NSObject.class,
            KC(kSecAttrSyncViewHint): NSString.class,
            KC(kSecAttrSubject): NSData.class,
            KC(kSecAttrIssuer): NSData.class,
            KC(kSecAttrSerialNumber): NSData.class,
            KC(kSecAttrPublicKeyHash): NSData.class,
            KC(kSecAttrSubjectKeyID): NSData.class,
            KC(kSecAttrCertificateEncoding): NSNumber.class,
            KC(kSecAttrCertificateType): NSNumber.class,
        };
        attributes = keys.mutableCopy;
        [attributes addEntriesFromDictionary:certificates];
        identities = attributes.copy;
    });
    if ([itemClass isEqualToString:KC(kSecClassGenericPassword)]) return generic;
    if ([itemClass isEqualToString:KC(kSecClassInternetPassword)]) return internet;
    if ([itemClass isEqualToString:KC(kSecClassKey)]) return keys;
    if ([itemClass isEqualToString:KC(kSecClassCertificate)]) return certificates;
    if ([itemClass isEqualToString:KC(kSecClassIdentity)]) return identities;
    return nil;
}

static BOOL LCKeychainIsBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static id LCKeychainByteAttribute(id value) {
    return [value isKindOfClass:NSString.class] ? [value dataUsingEncoding:NSUTF8StringEncoding] : value;
}

static OSStatus LCKeyCreationErrorStatus(CFErrorRef error) {
    return error && CFEqual(CFErrorGetDomain(error), kCFErrorDomainOSStatus) ?
        (OSStatus)CFErrorGetCode(error) : errSecInternalComponent;
}

static NSDictionary<NSString *, NSNumber *> *LCKeychainAccessibilityBuckets(void) {
    static NSDictionary<NSString *, NSNumber *> *buckets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        buckets = @{
            KC(kSecAttrAccessibleWhenUnlocked): @(LCKeychainProtectionBucketUnlocked),
            KC(kSecAttrAccessibleWhenUnlockedThisDeviceOnly): @(LCKeychainProtectionBucketUnlocked),
            KC(kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly): @(LCKeychainProtectionBucketUnlocked),
            KC(kSecAttrAccessibleAfterFirstUnlock): @(LCKeychainProtectionBucketAfterFirstUnlock),
            KC(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly): @(LCKeychainProtectionBucketAfterFirstUnlock),
            KC(kSecAttrAccessibleAlways): @(LCKeychainProtectionBucketAfterFirstUnlock),
            KC(kSecAttrAccessibleAlwaysThisDeviceOnly): @(LCKeychainProtectionBucketAfterFirstUnlock),
        };
#pragma clang diagnostic pop
    });
    return buckets;
}

static LCKeychainProtectionBucket LCKeychainBucketForAccessible(NSString *accessible) {
    NSNumber *b = LCKeychainAccessibilityBuckets()[accessible ?: @""];
    return b ? (LCKeychainProtectionBucket)b.integerValue : LCKeychainProtectionBucketUnlocked;
}

static BOOL LCKeychainValidAttribute(NSString *key, id value, NSDictionary *types, BOOL query) {
    Class expected = types[key];
    // Some guests pass accounts as opaque bytes. Do not normalize them to text.
    if (expected && [key isEqual:KC(kSecAttrAccount)] && [value isKindOfClass:NSData.class]) return YES;
    // KeyType / KeyClass can be passed as NSNumber by some legacy callers (e.g. CSSM / symmetric keys).
    if (expected && ([key isEqual:KC(kSecAttrKeyType)] || [key isEqual:KC(kSecAttrKeyClass)]) &&
        [value isKindOfClass:NSNumber.class] && !LCKeychainIsBoolean(value)) return YES;
    if (!expected || ![value isKindOfClass:expected]) return NO;
    if ([key isEqualToString:KC(kSecAttrSynchronizable)]) {
        return LCKeychainIsBoolean(value) || (query && [value isEqual:KC(kSecAttrSynchronizableAny)]);
    }
    if ([key isEqualToString:KC(kSecAttrAccessible)]) {
        return LCKeychainAccessibilityBuckets()[value] != nil;
    }
    if ([key isEqualToString:KC(kSecAttrIsInvisible)] || [key isEqualToString:KC(kSecAttrIsNegative)] ||
        [key isEqualToString:KC(kSecAttrIsExtractable)] || [key isEqualToString:KC(kSecAttrIsSensitive)]) {
        return LCKeychainIsBoolean(value);
    }
    if ([key isEqualToString:KC(kSecAttrIsPermanent)] || (expected == NSNumber.class && [LCKeychainKeyUsageAttributes() containsObject:key])) {
        return LCKeychainIsBoolean(value);
    }
    if ([key isEqualToString:KC(kSecAttrKeySizeInBits)] || [key isEqualToString:KC(kSecAttrEffectiveKeySize)]) {
        return !LCKeychainIsBoolean(value) && [value longLongValue] > 0 && [value isEqual:@([value longLongValue])];
    }
    if ([key isEqualToString:KC(kSecAttrPort)]) {
        NSInteger port = [value integerValue];
        return !LCKeychainIsBoolean(value) && port >= 0 && port <= 65535 && [value isEqual:@(port)];
    }
    if ([key isEqualToString:KC(kSecAttrTokenID)]) {
        return [(NSString *)value length] > 0;
    }
    return YES;
}

static NSString *LCKeychainOptionValueType(id value) {
    if ([value isKindOfClass:NSString.class]) return @"string";
    if (LCKeychainIsBoolean(value)) return @"boolean";
    if ([value isKindOfClass:NSNumber.class]) return @"number";
    if ([value isKindOfClass:NSData.class]) return @"data";
    if ([value isKindOfClass:NSDate.class]) return @"date";
    if ([value isKindOfClass:NSArray.class]) return @"array";
    if ([value isKindOfClass:NSDictionary.class]) return @"dictionary";
    if (value == NSNull.null) return @"null";
    return @"other";
}

static NSString *LCKeychainSafeOption(id key, id value, NSDictionary *types) {
    static NSArray<NSString *> *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        known = @[KC(kSecAttrAccessControl), KC(kSecAttrAccessible), KC(kSecAttrSynchronizable),
                  KC(kSecReturnRef), KC(kSecReturnPersistentRef), KC(kSecValueRef), KC(kSecValuePersistentRef),
                  KC(kSecUseAuthenticationContext), KC(kSecUseOperationPrompt), KC(kSecUseAuthenticationUI),
                  KC(kSecUseNoAuthenticationUI), KC(kSecUseDataProtectionKeychain),
                  KC(kSecMatchItemList), KC(kSecUseItemList), KC(kSecMatchLimit),
                  KC(kSecReturnData), KC(kSecReturnAttributes), KC(kSecValueData),
                  KC(kSecAttrTokenID), KC(kSecAttrCreationDate), KC(kSecAttrModificationDate),
                  KC(kSecMatchPolicy), KC(kSecMatchIssuers), KC(kSecMatchEmailAddressIfPresent),
                  KC(kSecMatchSubjectContains), KC(kSecMatchCaseInsensitive), KC(kSecMatchTrustedOnly),
                  KC(kSecMatchValidOnDate)];
#pragma clang diagnostic pop
    });
    NSString *name = nil;
    if ([key isKindOfClass:NSString.class]) {
        NSUInteger index = [known indexOfObject:key];
        if (index != NSNotFound) name = known[index];
        else for (NSString *attribute in types) {
            if ([attribute isEqual:key]) { name = attribute; break; }
        }
    }
    NSString *valueType = LCKeychainOptionValueType(value);
    return name ? [NSString stringWithFormat:@"unsupported-option:%@ value-type=%@", name, valueType] :
        [NSString stringWithFormat:@"unsupported-or-invalid-option field=unknown value-type=%@", valueType];
}

#pragma mark - Access Group Resolution (Entitlements-Driven)

static NSString *LCStripTeamPrefix(NSString *group) {
    if (group.length <= 11) return nil;
    if ([group characterAtIndex:10] != '.') return nil;
    for (NSUInteger i = 0; i < 10; i++) {
        unichar c = [group characterAtIndex:i];
        BOOL ok = (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
        if (!ok) return nil;
    }
    return [group substringFromIndex:11];
}

static BOOL LCKeychainIsPeerGroup(LCKeychainContext *context, NSString *group) {
    if (!context || context.enforceAccessGroups) return NO;
    if (!group.length) return !context.ownsLegacyEmptyGroup;
    NSSet *peers = context.excludedPeerPrivateGroups;
    if (!peers.count) return NO;
    if ([peers containsObject:group]) return YES;
    NSString *suffix = LCStripTeamPrefix(group);
    return suffix && [peers containsObject:suffix];
}

static OSStatus LCKeychainResolveAccessGroup(NSString *requestedGroup,
                                             LCKeychainContext *context,
                                             BOOL isAdd,
                                             NSString *__strong *resolvedGroup,
                                             NSString **reason) {
    if (!context) {
        *resolvedGroup = requestedGroup;
        return errSecSuccess;
    }
    NSString *effectiveGroup = requestedGroup.length ? requestedGroup : (isAdd ? context.defaultAccessGroup : nil);
    if (effectiveGroup && LCKeychainIsPeerGroup(context, effectiveGroup)) {
        if (reason) *reason = [NSString stringWithFormat:@"access-group-not-entitled requested=%@ allowed=%@ default=%@ enforce=%d peer-group=1",
                               requestedGroup,
                               [context.allowedAccessGroups.allObjects componentsJoinedByString:@","],
                               context.defaultAccessGroup ?: @"",
                               context.enforceAccessGroups];
        return errSecMissingEntitlement;
    }
    if (!requestedGroup.length) {
        if (isAdd) {
            *resolvedGroup = context.defaultAccessGroup ?: @"";
        } else {
            *resolvedGroup = nil; // Unspecified in query => search all allowed groups.
        }
        return errSecSuccess;
    }
    if (context.allowedAccessGroups.count > 0) {
        if ([context.allowedAccessGroups containsObject:requestedGroup]) {
            *resolvedGroup = requestedGroup;
            return errSecSuccess;
        }
        // Handle ZSign TeamID rewrite: match suffix after 10-char TeamID prefix if present.
        NSString *reqSuffix = LCStripTeamPrefix(requestedGroup);
        if (reqSuffix.length) {
            for (NSString *allowed in context.allowedAccessGroups) {
                NSString *allowedSuffix = LCStripTeamPrefix(allowed);
                if (allowedSuffix && [allowedSuffix isEqualToString:reqSuffix]) {
                    *resolvedGroup = allowed;
                    return errSecSuccess;
                }
            }
        }
        if (context.enforceAccessGroups) {
            if (reason) *reason = [NSString stringWithFormat:@"access-group-not-entitled requested=%@ allowed=%@ default=%@ enforce=%d",
                                   requestedGroup,
                                   [context.allowedAccessGroups.allObjects componentsJoinedByString:@","],
                                   context.defaultAccessGroup ?: @"",
                                   context.enforceAccessGroups];
            LCDebugLog(@"Keychain", @"access-group denied requested=%@ allowed=%@ default=%@ enforce=%d",
                       requestedGroup,
                       [context.allowedAccessGroups.allObjects componentsJoinedByString:@","],
                       context.defaultAccessGroup ?: @"",
                       context.enforceAccessGroups);
            return errSecMissingEntitlement;
        }
    }
    *resolvedGroup = requestedGroup;
    return errSecSuccess;
}

#pragma mark - Identity / Primary Key Computation

static NSArray *LCKeychainIdentityTuple(NSDictionary *item) {
    NSString *itemClass = item[KC(kSecClass)] ?: @"";
    NSString *group = item[KC(kSecAttrAccessGroup)] ?: @"";
    NSNumber *sync = item[KC(kSecAttrSynchronizable)] ?: @NO;
    NSArray *common = @[itemClass, group, sync];
    if ([itemClass isEqual:KC(kSecClassKey)]) {
        return [common arrayByAddingObjectsFromArray:@[
            item[KC(kSecAttrKeyClass)] ?: @"",
            item[KC(kSecAttrKeyType)] ?: @"",
            item[KC(kSecAttrApplicationLabel)] ?: NSData.data,
            item[KC(kSecAttrApplicationTag)] ?: NSData.data,
        ]];
    }
    if ([itemClass isEqual:KC(kSecClassCertificate)]) {
        return [common arrayByAddingObjectsFromArray:@[
            item[KC(kSecAttrIssuer)] ?: NSData.data,
            item[KC(kSecAttrSerialNumber)] ?: NSData.data,
        ]];
    }
    common = [common arrayByAddingObject:item[KC(kSecAttrAccount)] ?: @""];
    if ([itemClass isEqual:KC(kSecClassGenericPassword)]) {
        return [common arrayByAddingObject:item[KC(kSecAttrService)] ?: @""];
    }
    return [common arrayByAddingObjectsFromArray:@[
        item[KC(kSecAttrServer)] ?: @"",
        item[KC(kSecAttrSecurityDomain)] ?: @"",
        item[KC(kSecAttrProtocol)] ?: @"",
        item[KC(kSecAttrAuthenticationType)] ?: KC(kSecAttrAuthenticationTypeDefault),
        item[KC(kSecAttrPort)] ?: @0,
        item[KC(kSecAttrPath)] ?: @"",
    ]];
}

static NSData *LCKeychainIdentityHash(NSDictionary *item) {
    NSArray *tuple = LCKeychainIdentityTuple(item);
    NSMutableData *buf = [NSMutableData data];
    for (id part in tuple) {
        if ([part isKindOfClass:NSString.class]) {
            uint8_t tag = 'S';
            NSData *d = [(NSString *)part dataUsingEncoding:NSUTF8StringEncoding] ?: NSData.data;
            uint32_t len = OSSwapHostToLittleInt32((uint32_t)d.length);
            [buf appendBytes:&tag length:1];
            [buf appendBytes:&len length:4];
            [buf appendData:d];
        } else if ([part isKindOfClass:NSData.class]) {
            uint8_t tag = 'D';
            NSData *d = (NSData *)part;
            uint32_t len = OSSwapHostToLittleInt32((uint32_t)d.length);
            [buf appendBytes:&tag length:1];
            [buf appendBytes:&len length:4];
            [buf appendData:d];
        } else if ([part isKindOfClass:NSNumber.class]) {
            uint8_t tag = LCKeychainIsBoolean(part) ? 'B' : 'N';
            int64_t val = OSSwapHostToLittleInt64([(NSNumber *)part longLongValue]);
            [buf appendBytes:&tag length:1];
            [buf appendBytes:&val length:8];
        }
    }
    return [LCKeychainKeybag sha256:buf];
}

static NSData *LCKeychainNewRef(NSString *itemClass) {
    unsigned char bytes[24] = "LCKC";
    const char *cls = itemClass.UTF8String;
    if (cls && strlen(cls) >= 4) memcpy(bytes + 4, cls, 4);
    [NSUUID.UUID getUUIDBytes:bytes + 8];
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static NSString *LCKeychainRefClass(id reference) {
    if (![reference isKindOfClass:NSData.class] || [reference length] != 24) return nil;
    const unsigned char *bytes = [reference bytes];
    if (memcmp(bytes, "LCKC", 4)) return nil;
    return [[NSString alloc] initWithBytes:bytes + 4 length:4 encoding:NSASCIIStringEncoding];
}

static NSData *LCKeychainRefWithClass(NSData *reference, NSString *itemClass) {
    if (reference.length != 24) return nil;
    NSMutableData *result = reference.mutableCopy;
    [result replaceBytesInRange:NSMakeRange(4, 4) withBytes:itemClass.UTF8String];
    return result.copy;
}

#pragma mark - Software Keys, Symmetric Keys & Managed SecKey Metadata

static BOOL LCKeychainIsSymmetricKey(NSDictionary *attributes) {
    id keyClass = attributes[KC(kSecAttrKeyClass)];
    return [keyClass isEqual:KC(kSecAttrKeyClassSymmetric)] ||
           ([keyClass isKindOfClass:NSNumber.class] && [keyClass integerValue] == 2);
}

static BOOL LCKeychainSoftwareAsymmetricKey(NSDictionary *attributes) {
    id type = attributes[KC(kSecAttrKeyType)], keyClass = attributes[KC(kSecAttrKeyClass)];
    return ([type isEqual:KC(kSecAttrKeyTypeRSA)] || [type isEqual:KC(kSecAttrKeyTypeECSECPrimeRandom)]) &&
        ([keyClass isEqual:KC(kSecAttrKeyClassPrivate)] || [keyClass isEqual:KC(kSecAttrKeyClassPublic)]);
}

static void LCKeychainAttachKeyMetadata(SecKeyRef key,
                                        NSDictionary *storedAttributes,
                                        LCKeychainACLRecord *acl,
                                        LAContext *authContext,
                                        NSString *prompt) {
    if (!key) return;
    objc_setAssociatedObject((__bridge id)key, &LCKeychainOwnedSoftwareKeyMarker, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LCKeychainManagedKeyMetadata *meta = [LCKeychainManagedKeyMetadata new];
    NSMutableDictionary *copy = storedAttributes ? storedAttributes.mutableCopy : [NSMutableDictionary dictionary];
    [copy removeObjectForKey:KC(kSecValueData)];
    [copy removeObjectForKey:LCKeychainRecordRef];
    meta.storedAttributes = copy.copy;
    meta.acl = acl;
    meta.authContext = authContext;
    meta.operationPrompt = prompt;
    BOOL tokenBacked = [storedAttributes[KC(kSecAttrTokenID)] isEqual:KC(kSecAttrTokenIDSecureEnclave)];
    BOOL explicitNonExtractable = [storedAttributes[KC(kSecAttrIsExtractable)] isEqual:@NO];
    meta.nonExtractable = tokenBacked || explicitNonExtractable;
    objc_setAssociatedObject((__bridge id)key, &LCKeychainManagedKeyMetaKey, meta, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

CFDictionaryRef LCManagedCopyKeyAttributes(SecKeyRef key, CFDictionaryRef nativeAttributes) {
    if (!key) return nativeAttributes ? CFRetain(nativeAttributes) : NULL;
    LCKeychainManagedKeyMetadata *meta = objc_getAssociatedObject((__bridge id)key, &LCKeychainManagedKeyMetaKey);
    if (!meta) {
        return nativeAttributes ? CFRetain(nativeAttributes) : SecKeyCopyAttributes(key);
    }
    NSDictionary *base = nativeAttributes ? (__bridge NSDictionary *)nativeAttributes : CFBridgingRelease(SecKeyCopyAttributes(key));
    NSMutableDictionary *merged = base ? base.mutableCopy : [NSMutableDictionary dictionary];
    for (NSString *attr in @[
        KC(kSecAttrApplicationTag), KC(kSecAttrApplicationLabel), KC(kSecAttrLabel),
        KC(kSecAttrTokenID), KC(kSecAttrIsPermanent), KC(kSecAttrIsExtractable),
        KC(kSecAttrIsSensitive), KC(kSecAttrAccessible), KC(kSecAttrAccessGroup),
        KC(kSecAttrSynchronizable), KC(kSecAttrCanEncrypt), KC(kSecAttrCanDecrypt),
        KC(kSecAttrCanDerive), KC(kSecAttrCanSign), KC(kSecAttrCanVerify),
        KC(kSecAttrCanWrap), KC(kSecAttrCanUnwrap)
    ]) {
        if (meta.storedAttributes[attr] != nil) {
            merged[attr] = meta.storedAttributes[attr];
        }
    }
    if (meta.nonExtractable) {
        merged[KC(kSecAttrIsExtractable)] = @NO;
    }
    if (meta.acl) {
        SecAccessControlRef aclRef = [meta.acl createAccessControlRef];
        if (aclRef) {
            merged[KC(kSecAttrAccessControl)] = CFBridgingRelease(aclRef);
        }
    }
    return CFBridgingRetain(merged.copy);
}

BOOL LCManagedKeyIsExportAllowed(SecKeyRef key, CFErrorRef *error) {
    if (!key) return YES;
    LCKeychainManagedKeyMetadata *meta = objc_getAssociatedObject((__bridge id)key, &LCKeychainManagedKeyMetaKey);
    if (meta && meta.nonExtractable) {
        if (error) {
            *error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainOSStatus, errSecUnimplemented, NULL);
        }
        return NO;
    }
    return YES;
}

BOOL LCManagedAuthorizePrivateKeyUse(SecKeyRef key, CFErrorRef *error) {
    if (!key) return YES;
    LCKeychainManagedKeyMetadata *meta = objc_getAssociatedObject((__bridge id)key, &LCKeychainManagedKeyMetaKey);
    if (!meta || !meta.acl) return YES;
    NSData *unusedAppPwd = nil;
    NSString *reason = nil;
    OSStatus st = [LCKeychainACL evaluateACL:meta.acl
                                   operation:LCKeychainACLOperationPrivateKeyUse
                                     context:meta.authContext
                                      uiMode:LCKeychainAuthUIModeAllow
                                      prompt:meta.operationPrompt
                             outAppPassword:&unusedAppPwd
                                      reason:&reason];
    if (st != errSecSuccess) {
        LCKeychainLogMessage(@"key-use", @"key", st, reason ?: @"private-key-auth-failed");
        if (error) {
            *error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainOSStatus, st, NULL);
        }
        return NO;
    }
    return YES;
}

static SecKeyRef LCKeychainRestoreKey(NSDictionary *item,
                                      NSData *keyBytes,
                                      LCKeychainACLRecord *acl,
                                      LAContext *authContext,
                                      NSString *prompt) CF_RETURNS_RETAINED {
    if (!LCKeychainSoftwareAsymmetricKey(item) || !keyBytes.length) return NULL;
    NSDictionary *parameters = @{
        KC(kSecAttrKeyType): item[KC(kSecAttrKeyType)],
        KC(kSecAttrKeyClass): item[KC(kSecAttrKeyClass)],
        KC(kSecAttrIsPermanent): @NO,
    };
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)keyBytes, (__bridge CFDictionaryRef)parameters, NULL);
    if (key) {
        LCKeychainAttachKeyMetadata(key, item, acl, authContext, prompt);
    }
    return key;
}

static OSStatus LCKeychainPrepareKey(NSMutableDictionary *record,
                                     id reference,
                                     BOOL identityImport,
                                     NSData *__strong *outPlaintext,
                                     NSString **reason) {
    // Symmetric keys are stored directly as raw key bytes without creating an asymmetric SecKeyRef.
    if (!reference && LCKeychainIsSymmetricKey(record)) {
        NSData *keyBytes = record[KC(kSecValueData)];
        if (![keyBytes isKindOfClass:NSData.class] || !keyBytes.length) {
            *reason = @"invalid-symmetric-key-data";
            return errSecParam;
        }
        record[KC(kSecAttrKeyClass)] = KC(kSecAttrKeyClassSymmetric);
        if (!record[KC(kSecAttrKeyType)]) {
            record[KC(kSecAttrKeyType)] = @"symmetric";
        } else if ([record[KC(kSecAttrKeyType)] isKindOfClass:NSNumber.class]) {
            record[KC(kSecAttrKeyType)] = [record[KC(kSecAttrKeyType)] stringValue];
        }
        NSNumber *bits = @(keyBytes.length * 8);
        if (!record[KC(kSecAttrKeySizeInBits)]) record[KC(kSecAttrKeySizeInBits)] = bits;
        if (!record[KC(kSecAttrEffectiveKeySize)]) record[KC(kSecAttrEffectiveKeySize)] = bits;
        if (!record[KC(kSecAttrApplicationLabel)]) {
            uint8_t sha1[CC_SHA1_DIGEST_LENGTH];
            CC_SHA1(keyBytes.bytes, (CC_LONG)keyBytes.length, sha1);
            record[KC(kSecAttrApplicationLabel)] = [NSData dataWithBytes:sha1 length:sizeof(sha1)];
        }
        record[KC(kSecAttrIsPermanent)] = @YES;
        if (outPlaintext) *outPlaintext = keyBytes;
        return errSecSuccess;
    }

    if (reference && CFGetTypeID((__bridge CFTypeRef)reference) != SecKeyGetTypeID()) {
        *reason = @"invalid-key-reference";
        return errSecParam;
    }
    SecKeyRef key = reference ? (__bridge SecKeyRef)reference :
        LCKeychainRestoreKey(record, record[KC(kSecValueData)], nil, nil, nil);
    if (!key) {
        *reason = @"invalid-software-key-data";
        return errSecParam;
    }
    NSDictionary *actual = CFBridgingRelease(SecKeyCopyAttributes(key));
    NSData *data = nil;
    NSString *rejection = nil;
    BOOL ownedSoftwareKey = reference && [objc_getAssociatedObject(reference, &LCKeychainOwnedSoftwareKeyMarker) boolValue];
    if (!actual) rejection = @"key-attributes-unavailable";
    else if (actual[KC(kSecAttrTokenID)] && !ownedSoftwareKey) rejection = @"key-token-backed";
    else if (actual[KC(kSecAttrAccessControl)] && !ownedSoftwareKey) rejection = @"key-access-controlled";
    else if ([actual[KC(kSecAttrIsExtractable)] isEqual:@NO] && !ownedSoftwareKey) rejection = @"key-not-extractable";
    else if (!LCKeychainSoftwareAsymmetricKey(actual)) rejection = @"unsupported-key-type-or-class";
    else if (reference && !identityImport && [actual[KC(kSecAttrIsPermanent)] boolValue] && !ownedSoftwareKey) {
        rejection = @"untracked-permanent-key-reference";
    } else {
        data = CFBridgingRelease(SecKeyCopyExternalRepresentation(key, NULL));
        if (!data.length) rejection = @"key-export-failed";
    }
    if (!reference) CFRelease(key);
    if (rejection) {
        *reason = rejection;
        return errSecUnimplemented;
    }

    NSArray *intrinsic = @[
        KC(kSecAttrKeyType), KC(kSecAttrKeyClass), KC(kSecAttrApplicationLabel),
        KC(kSecAttrKeySizeInBits), KC(kSecAttrEffectiveKeySize),
    ];
    if (reference) {
        SecKeyRef restored = LCKeychainRestoreKey(@{
            KC(kSecAttrKeyType): actual[KC(kSecAttrKeyType)],
            KC(kSecAttrKeyClass): actual[KC(kSecAttrKeyClass)],
        }, data, nil, nil, nil);
        if (!restored) {
            *reason = @"key-restore-failed";
            return errSecDecode;
        }
        NSDictionary *restoredAttributes = CFBridgingRelease(SecKeyCopyAttributes(restored));
        CFRelease(restored);
        actual = restoredAttributes;
    }
    for (NSString *name in intrinsic) {
        if (record[name] && ![record[name] isEqual:actual[name]]) {
            *reason = [@"key-attribute-mismatch:" stringByAppendingString:name];
            return errSecUnimplemented;
        }
        if (actual[name]) record[name] = actual[name];
    }
    // Preserve caller-requested usage attributes; fill omitted defaults from native attributes.
    for (NSString *usage in LCKeychainKeyUsageAttributes()) {
        if (!record[usage] && actual[usage]) {
            record[usage] = actual[usage];
        }
    }
    if (![record[KC(kSecAttrApplicationLabel)] isKindOfClass:NSData.class]) {
        *reason = @"key-application-label-unavailable";
        return errSecUnimplemented;
    }
    record[KC(kSecAttrIsPermanent)] = @YES;
    if (outPlaintext) *outPlaintext = data;
    return errSecSuccess;
}

static OSStatus LCKeychainPrepareCertificate(NSMutableDictionary *record, id reference, NSData *__strong *outDER) {
    if (reference && CFGetTypeID((__bridge CFTypeRef)reference) != SecCertificateGetTypeID()) return errSecParam;
    NSData *input = record[KC(kSecValueData)];
    if (!reference && !input.length) return errSecParam;
    SecCertificateRef cert = reference ? (__bridge SecCertificateRef)reference :
        SecCertificateCreateWithData(NULL, (__bridge CFDataRef)input);
    if (!cert) return errSecDecode;
    NSData *der = CFBridgingRelease(SecCertificateCopyData(cert));
    NSData *subject = CFBridgingRelease(SecCertificateCopyNormalizedSubjectSequence(cert));
    NSData *issuer = CFBridgingRelease(SecCertificateCopyNormalizedIssuerSequence(cert));
    NSData *serial = CFBridgingRelease(SecCertificateCopySerialNumberData(cert, NULL));
    SecKeyRef key = SecCertificateCopyKey(cert);
    NSDictionary *keyAttributes = key ? CFBridgingRelease(SecKeyCopyAttributes(key)) : nil;
    if (key) CFRelease(key);
    NSString *label = CFBridgingRelease(SecCertificateCopySubjectSummary(cert));
    if (!reference) CFRelease(cert);
    if (!der.length || !subject || !issuer || !serial.length) return errSecDecode;
    NSMutableDictionary *intrinsic = [@{
        KC(kSecAttrSubject): subject,
        KC(kSecAttrIssuer): issuer,
        KC(kSecAttrSerialNumber): serial,
        KC(kSecAttrCertificateEncoding): @3,
        KC(kSecAttrCertificateType): @1,
    } mutableCopy];
    NSData *keyHash = keyAttributes[KC(kSecAttrApplicationLabel)];
    if ([keyHash isKindOfClass:NSData.class] && keyHash.length) intrinsic[KC(kSecAttrPublicKeyHash)] = keyHash;
    for (NSString *name in LCKeychainAttributeTypes(KC(kSecClassCertificate))) {
        if ([name isEqual:KC(kSecAttrLabel)] || [name isEqual:KC(kSecAttrAccessGroup)] ||
            [name isEqual:KC(kSecAttrAccessible)] || [name isEqual:KC(kSecAttrSynchronizable)] ||
            [name isEqual:KC(kSecAttrSyncViewHint)] || [name isEqual:KC(kSecAttrSubjectKeyID)]) continue;
        if (record[name] && ![record[name] isEqual:intrinsic[name]]) return errSecParam;
    }
    [record addEntriesFromDictionary:intrinsic];
    if (!record[KC(kSecAttrLabel)] && label) record[KC(kSecAttrLabel)] = label;
    if (outDER) *outDER = der;
    return errSecSuccess;
}

static NSDictionary *LCKeychainPasswordDefaults(NSString *itemClass) {
    static NSDictionary *generic, *internet;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *common = @{KC(kSecAttrAccount): @"", KC(kSecAttrSynchronizable): @NO};
        NSMutableDictionary *values = common.mutableCopy;
        values[KC(kSecAttrService)] = @"";
        generic = values.copy;
        values = common.mutableCopy;
        [values addEntriesFromDictionary:@{
            KC(kSecAttrServer): @"",
            KC(kSecAttrSecurityDomain): @"",
            KC(kSecAttrPath): @"",
            KC(kSecAttrProtocol): @"",
            KC(kSecAttrPort): @0,
            KC(kSecAttrAuthenticationType): KC(kSecAttrAuthenticationTypeDefault),
        }];
        internet = values.copy;
    });
    return [itemClass isEqual:KC(kSecClassGenericPassword)] ? generic : internet;
}

static BOOL LCKeychainValidateLegacyRecord(NSDictionary *item) {
    NSString *itemClass = item[KC(kSecClass)];
    NSDictionary *types = [itemClass isKindOfClass:NSString.class] ? LCKeychainAttributeTypes(itemClass) : nil;
    if (!types || [itemClass isEqual:KC(kSecClassIdentity)]) return NO;
    for (NSString *key in item) {
        if ([key isEqual:KC(kSecClass)] || [key isEqual:KC(kSecValueData)] ||
            [key isEqual:KC(kSecAttrCreationDate)] || [key isEqual:KC(kSecAttrModificationDate)]) continue;
        if ([key isEqual:LCKeychainRecordRef] && [item[key] isKindOfClass:NSData.class]) continue;
        if (!LCKeychainValidAttribute(key, item[key], types, NO)) return NO;
    }
    return YES;
}

#pragma mark - Matching & Result Assembly

static NSArray *LCKeychainIdentityPair(NSDictionary *item, NSString *hashAttribute) {
    NSData *hash = item[hashAttribute];
    return hash.length ? @[item[KC(kSecAttrAccessGroup)] ?: @"", hash] : nil;
}

static BOOL LCKeychainValueEquals(id queryVal, id recordVal, BOOL caseInsensitive) {
    if (caseInsensitive && [queryVal isKindOfClass:NSString.class] && [recordVal isKindOfClass:NSString.class]) {
        return [(NSString *)queryVal caseInsensitiveCompare:(NSString *)recordVal] == NSOrderedSame;
    }
    return [queryVal isEqual:recordVal];
}

static BOOL LCKeychainMatches(NSDictionary *item,
                              NSDictionary *key,
                              NSDictionary *query,
                              NSDictionary *defaults,
                              BOOL caseInsensitive,
                              LCKeychainContext *context) {
    for (NSString *attribute in query) {
        if (key && [attribute isEqual:KC(kSecClass)]) continue;
        if ([attribute isEqual:KC(kSecAttrAccessGroup)]) {
            NSString *wantedGroup = query[attribute];
            NSString *rowGroup = item[attribute] ?: @"";
            if ([wantedGroup isEqualToString:rowGroup]) continue;
            if (context && context.ownsLegacyEmptyGroup &&
                [wantedGroup isEqualToString:context.defaultAccessGroup] && rowGroup.length == 0) {
                continue;
            }
            return NO;
        }
        id value = key && [attribute isEqual:KC(kSecAttrSynchronizable)] ? key[attribute] : (item[attribute] ?: key[attribute]);
        id effective = value ?: defaults[attribute];
        if (!LCKeychainValueEquals(query[attribute], effective, caseInsensitive)) return NO;
    }
    return YES;
}

static BOOL LCKeychainCertificateMatches(NSData *data, NSString *email, NSDate *date, NSString *subject,
                                          BOOL ignoreCase, SecPolicyRef policy, BOOL trustedOnly) {
    SecCertificateRef certificate = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)data);
    if (!certificate) return NO;
    BOOL matches = YES;
    if (email) {
        CFArrayRef addresses = NULL;
        OSStatus status = SecCertificateCopyEmailAddresses(certificate, &addresses);
        NSArray<NSString *> *emails = CFBridgingRelease(addresses);
        matches = NO;
        if (status == errSecSuccess) {
            for (NSString *address in emails) {
                if ([address caseInsensitiveCompare:email] == NSOrderedSame) { matches = YES; break; }
            }
        }
    }
    if (matches && date) {
        matches = [LCKeychainACL certificateDER:data isValidOnDate:date];
    }
    if (matches && subject) {
        NSString *summary = CFBridgingRelease(SecCertificateCopySubjectSummary(certificate));
        matches = summary && [summary rangeOfString:subject options:ignoreCase ? NSCaseInsensitiveSearch : 0].location != NSNotFound;
    }
    if (matches && (policy || trustedOnly)) {
        SecPolicyRef basic = trustedOnly ? SecPolicyCreateBasicX509() : NULL;
        SecPolicyRef policies[] = {policy ?: basic, policy ? basic : NULL};
        for (NSUInteger i = 0; matches && i < 2 && policies[i]; i++) {
            SecTrustRef trust = NULL;
            matches = SecTrustCreateWithCertificates(certificate, policies[i], &trust) == errSecSuccess &&
                SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess &&
                (!(policy && i == 0 && date) || SecTrustSetVerifyDate(trust, (__bridge CFDateRef)date) == errSecSuccess) &&
                SecTrustEvaluateWithError(trust, NULL);
            if (trust) CFRelease(trust);
        }
        if (trustedOnly && !basic) matches = NO;
        if (basic) CFRelease(basic);
    }
    CFRelease(certificate);
    return matches;
}

static id LCKeychainBuildResult(LCKeychainStoredRow *row,
                                NSData *decryptedData,
                                LCKeychainStoredRow *privateKeyRow,
                                NSData *privateKeyData,
                                NSDictionary *defaults,
                                BOOL returnData,
                                BOOL returnAttributes,
                                BOOL returnRef,
                                BOOL returnPersistentRef,
                                LAContext *authContext,
                                NSString *prompt) {
    id reference = nil;
    if (returnRef) {
        if ([row.itemClass isEqual:KC(kSecClassKey)]) {
            reference = CFBridgingRelease(LCKeychainRestoreKey(row.attributes, decryptedData, row.acl, authContext, prompt));
        } else {
            SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)decryptedData);
            if (!cert) return nil;
            if (privateKeyRow && privateKeyData) {
                SecKeyRef publicKey = SecCertificateCopyKey(cert);
                SecKeyRef key = LCKeychainRestoreKey(privateKeyRow.attributes, privateKeyData, privateKeyRow.acl, authContext, prompt);
                if (publicKey && key) {
                    reference = CFBridgingRelease(SecIdentityCreate(NULL, cert, key));
                }
                if (publicKey) CFRelease(publicKey);
                if (key) CFRelease(key);
                CFRelease(cert);
            } else {
                reference = CFBridgingRelease(cert);
            }
        }
    }
    if (returnRef && !reference) return nil;
    NSData *persistentRef = returnPersistentRef ? row.recordRef : nil;
    if (persistentRef && privateKeyRow) {
        persistentRef = LCKeychainRefWithClass(persistentRef, KC(kSecClassIdentity));
    }
    if (returnPersistentRef && !persistentRef) return nil;

    if (!returnAttributes && (returnRef + returnData + returnPersistentRef) <= 1) {
        return reference ?: (returnData ? decryptedData : persistentRef);
    }

    NSMutableDictionary *result = returnAttributes ? (defaults ? defaults.mutableCopy : [NSMutableDictionary dictionary])
                                                   : [NSMutableDictionary dictionary];
    if (returnAttributes && privateKeyRow) {
        [result addEntriesFromDictionary:privateKeyRow.attributes];
    }
    if (returnAttributes) {
        [result addEntriesFromDictionary:row.attributes];
        if (row.acl) {
            SecAccessControlRef aclRef = [row.acl createAccessControlRef];
            if (aclRef) {
                result[KC(kSecAttrAccessControl)] = CFBridgingRelease(aclRef);
            }
        }
        if (row.tokenID.length) {
            result[KC(kSecAttrTokenID)] = row.tokenID;
        }
        if (privateKeyRow) {
            result[KC(kSecClass)] = KC(kSecClassIdentity);
            result[KC(kSecAttrSynchronizable)] = @(privateKeyRow.synchronizable);
        }
    }
    [result removeObjectForKey:LCKeychainRecordRef];
    if (returnData) result[KC(kSecValueData)] = decryptedData;
    else [result removeObjectForKey:KC(kSecValueData)];
    if (returnRef) result[KC(kSecValueRef)] = reference;
    if (returnPersistentRef) result[KC(kSecValuePersistentRef)] = persistentRef;
    return result.copy;
}

#pragma mark - Prepared Row Construction

static LCKeychainStoredRow *LCKeychainRowFromAttributes(NSDictionary *attributes,
                                                        LCKeychainACLRecord *acl,
                                                        NSData *existingRef,
                                                        NSDate *creationDate,
                                                        NSDate *modificationDate) {
    NSString *itemClass = attributes[KC(kSecClass)];
    NSMutableDictionary *stored = attributes.mutableCopy;
    [stored removeObjectForKey:KC(kSecValueData)];
    [stored removeObjectForKey:KC(kSecAttrAccessControl)];
    [stored removeObjectForKey:LCKeychainRecordRef];
    stored[KC(kSecAttrCreationDate)] = creationDate;
    stored[KC(kSecAttrModificationDate)] = modificationDate;
    if (!stored[KC(kSecAttrAccessible)]) {
        stored[KC(kSecAttrAccessible)] = acl.protection.length ? acl.protection : KC(kSecAttrAccessibleWhenUnlocked);
    }
    if (!stored[KC(kSecAttrSynchronizable)]) {
        stored[KC(kSecAttrSynchronizable)] = @NO;
    }

    LCKeychainStoredRow *row = [LCKeychainStoredRow new];
    row.recordRef = existingRef ?: LCKeychainNewRef(itemClass);
    row.itemClass = itemClass;
    row.accessGroup = [stored[KC(kSecAttrAccessGroup)] isKindOfClass:NSString.class] ? stored[KC(kSecAttrAccessGroup)] : @"";
    row.synchronizable = [stored[KC(kSecAttrSynchronizable)] boolValue];
    row.identityHash = LCKeychainIdentityHash(stored);
    row.accessible = stored[KC(kSecAttrAccessible)];
    row.protectionBucket = LCKeychainBucketForAccessible(row.accessible);
    row.tokenID = [stored[KC(kSecAttrTokenID)] isKindOfClass:NSString.class] ? stored[KC(kSecAttrTokenID)] : nil;
    row.creationDate = creationDate;
    row.modificationDate = modificationDate;
    row.attributes = stored.copy;
    row.acl = acl;
    return row;
}

#pragma mark - Core Perform Implementation

static OSStatus LCKeychainPerform(NSURL *directory,
                                  LCKeychainContext *context,
                                  LCKeychainOperation operation,
                                  CFDictionaryRef input,
                                  CFDictionaryRef updates,
                                  CFTypeRef *result,
                                  NSArray<NSMutableDictionary *> *preparedKeyAttrs,
                                  NSArray<NSData *> *preparedKeyPlaintexts,
                                  NSArray<id> *preparedKeyACLs,
                                  LAContext *preparedAuthContext,
                                  LCKeychainLegacyRead legacyRead,
                                  LCKeychainMigration *migration,
                                  NSString *__strong *failureReason) {
    if (result) *result = NULL;
    NSString *op = @[@"add", @"copy", @"update", @"delete"][operation];
    NSDictionary *options = (__bridge NSDictionary *)input;
    if (![options isKindOfClass:NSDictionary.class]) return errSecParam;

    NSString *itemClass = options[KC(kSecClass)];
    if (!itemClass) {
        id reference = options[KC(kSecValueRef)];
        CFTypeID type = reference ? CFGetTypeID((__bridge CFTypeRef)reference) : 0;
        if (type == SecKeyGetTypeID()) itemClass = KC(kSecClassKey);
        else if (type == SecCertificateGetTypeID()) itemClass = KC(kSecClassCertificate);
        else if (type == SecIdentityGetTypeID()) itemClass = KC(kSecClassIdentity);
    }

    id persistentInput = options[KC(kSecValuePersistentRef)];
    id matchList = options[KC(kSecMatchItemList)];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    id useList = options[KC(kSecUseItemList)];
#pragma clang diagnostic pop
    if (matchList && useList) {
        if (failureReason) *failureReason = @"ambiguous-item-list";
        else LCKeychainLogMessage(op, itemClass ?: @"unsupported", errSecParam, @"ambiguous-item-list");
        return errSecParam;
    }
    id itemListInput = matchList ?: useList;
    BOOL hasPersistentSelector = persistentInput != nil || itemListInput != nil;
    NSArray *referenceList = [itemListInput isKindOfClass:NSArray.class] ? itemListInput : nil;
    if (!referenceList && persistentInput) referenceList = @[persistentInput];

    // Infer itemClass from referenceList when omitted.
    if (!itemClass && referenceList.count > 0) {
        id first = referenceList.firstObject;
        itemClass = LCKeychainRefClass(first);
        if (!itemClass) {
            CFTypeID tid = CFGetTypeID((__bridge CFTypeRef)first);
            if (tid == SecKeyGetTypeID()) itemClass = KC(kSecClassKey);
            else if (tid == SecCertificateGetTypeID()) itemClass = KC(kSecClassCertificate);
            else if (tid == SecIdentityGetTypeID()) itemClass = KC(kSecClassIdentity);
        }
    }

    NSDictionary *types = [itemClass isKindOfClass:NSString.class] ? LCKeychainAttributeTypes(itemClass) : nil;
    NSString *className = types ? itemClass : @"unsupported";
    BOOL keyItem = [itemClass isEqual:KC(kSecClassKey)];
    BOOL identityItem = [itemClass isEqual:KC(kSecClassIdentity)];
    BOOL certificateItem = [itemClass isEqual:KC(kSecClassCertificate)] || identityItem;
    if (keyItem) className = @"key";
    if ([itemClass isEqual:KC(kSecClassCertificate)]) className = @"certificate";
    if ([itemClass isEqual:KC(kSecClassIdentity)]) className = @"identity";

    OSStatus (^fail)(OSStatus, NSString *) = ^OSStatus(OSStatus status, NSString *reason) {
        if (failureReason) *failureReason = reason;
        // Keep a diagnostic even when the caller supplies failureReason.  These
        // failures are otherwise very hard to distinguish from an app-side
        // retry, and the value itself is deliberately never logged.
        // Standard parameter errors are part of the system-compatible API
        // contract. Do not surface them as LiveContainer faults. Keep logging
        // for storage, crypto, entitlement, and unexpected internal errors.
        BOOL isExpectedParameterError = status == errSecParam &&
            [reason hasPrefix:@"unsupported-option:"];
        if (status != errSecItemNotFound && !isExpectedParameterError) {
            LCKeychainLogMessage(op, className, status, reason);
            LCDebugLog(@"Keychain", @"reject op=%@ class=%@ status=%d reason=%@ inputKeys=%@ updateKeys=%@",
                       op, className, (int)status, reason ?: @"unknown",
                       [[options allKeys] componentsJoinedByString:@","],
                       updates ? [[(__bridge NSDictionary *)updates allKeys] componentsJoinedByString:@","] : @"");
        }
        return status;
    };

    // Parse persistent refs AND/OR transient object refs in match/use list.
    NSMutableSet<NSData *> *recordRefs = nil;
    NSMutableArray *objectListFilter = nil;
    if (hasPersistentSelector) {
        if (operation == LCKeychainAdd || options[KC(kSecValueRef)] || (persistentInput && itemListInput) ||
            !referenceList.count) {
            return fail(errSecParam, @"invalid-persistent-selector");
        }
        for (id reference in referenceList) {
            NSString *referenceClass = LCKeychainRefClass(reference);
            if (referenceClass) {
                if (![referenceClass isEqual:itemClass]) return fail(errSecParam, @"persistent-reference-class-mismatch");
                if (!recordRefs) recordRefs = [NSMutableSet set];
                [recordRefs addObject:identityItem ? LCKeychainRefWithClass(reference, KC(kSecClassCertificate)) : reference];
            } else if (!itemListInput && [reference isKindOfClass:NSData.class]) {
                return errSecItemNotFound;
            } else {
                CFTypeID tid = CFGetTypeID((__bridge CFTypeRef)reference);
                BOOL okObj = (keyItem && tid == SecKeyGetTypeID()) ||
                             ([itemClass isEqual:KC(kSecClassCertificate)] && tid == SecCertificateGetTypeID()) ||
                             (identityItem && tid == SecIdentityGetTypeID());
                if (!okObj) return fail(errSecParam, @"unsupported-reference-list");
                if (!objectListFilter) objectListFilter = [NSMutableArray array];
                [objectListFilter addObject:reference];
            }
        }
    }

    if (!types) return fail(errSecParam, itemClass ? @"unsupported-class" : @"missing-class");

    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    attributes[KC(kSecClass)] = itemClass;
    BOOL returnData = NO, returnAttributes = NO, returnRef = NO, returnPersistentRef = NO;
    BOOL passwordItem = !keyItem && !certificateItem;
    BOOL genericPassword = [itemClass isEqual:KC(kSecClassGenericPassword)];
    NSString *byteAttribute = genericPassword ? KC(kSecAttrGeneric) : (keyItem || identityItem) ? KC(kSecAttrApplicationTag) : nil;

    // Parse authentication options & ACL.
    LAContext *authContext = preparedAuthContext;
    NSString *operationPrompt = nil;
    LCKeychainAuthUIMode uiMode = LCKeychainAuthUIModeAllow;
    LCKeychainACLRecord *inputACL = nil;
    BOOL caseInsensitive = NO;

    id rawACL = options[KC(kSecAttrAccessControl)];
    if (rawACL) {
        if (CFGetTypeID((__bridge CFTypeRef)rawACL) != SecAccessControlGetTypeID()) {
            return fail(errSecParam, @"invalid-access-control-type");
        }
        if (operation == LCKeychainAdd || !passwordItem) {
            NSString *aclReason = nil;
            OSStatus aclStatus = errSecSuccess;
            inputACL = [LCKeychainACL recordFromAccessControl:(__bridge SecAccessControlRef)rawACL
                                                  errorStatus:&aclStatus
                                                       reason:&aclReason];
            if (!inputACL) return fail(aclStatus, aclReason ?: @"invalid-access-control");
            if (options[KC(kSecAttrAccessible)] && ![options[KC(kSecAttrAccessible)] isEqual:inputACL.protection]) {
                return fail(errSecParam, @"conflicting-access-control");
            }
            if (operation == LCKeychainAdd) {
                attributes[KC(kSecAttrAccessible)] = inputACL.protection;
            }
        }
    }

    id valueReference = nil;
    NSData *inputValueData = nil;
    NSString *certificateEmail = nil, *certificateSubject = nil;
    NSDate *certificateDate = nil;
    NSSet<NSData *> *certificateIssuers = nil;
    SecPolicyRef certificatePolicy = NULL;
    BOOL trustedOnly = NO;
    NSMutableDictionary *identityKeyAttrs = nil;
    NSData *identityKeyPlaintext = nil;
    NSUInteger matchLimit = operation == LCKeychainCopy ? 1 : NSUIntegerMax;

    for (NSString *key in options) {
        if ([key isEqual:KC(kSecClass)] || [key isEqual:KC(kSecAttrAccessControl)]) continue;
        id value = options[key];
        if ([key isEqual:KC(kSecReturnData)] || [key isEqual:KC(kSecReturnAttributes)] ||
            [key isEqual:KC(kSecReturnRef)] || [key isEqual:KC(kSecReturnPersistentRef)]) {
            if (!LCKeychainIsBoolean(value)) {
                return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            }
            // SecItemDelete / SecItemUpdate have no result; ignore boolean return flags when callers reuse a query dict.
            if (operation == LCKeychainDelete || operation == LCKeychainUpdate) continue;
            if (![value boolValue]) continue;
            if ([key isEqual:KC(kSecReturnData)] && !identityItem) returnData = YES;
            else if ([key isEqual:KC(kSecReturnAttributes)]) returnAttributes = YES;
            else if ([key isEqual:KC(kSecReturnPersistentRef)]) returnPersistentRef = YES;
            else if ((keyItem || certificateItem) && [key isEqual:KC(kSecReturnRef)]) returnRef = YES;
            else return fail(errSecParam, LCKeychainSafeOption(key, value, types));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        } else if ([key isEqual:KC(kSecUseAuthenticationUI)]) {
            if ([value isEqual:KC(kSecUseAuthenticationUIAllow)]) uiMode = LCKeychainAuthUIModeAllow;
            else if ([value isEqual:KC(kSecUseAuthenticationUIFail)]) uiMode = LCKeychainAuthUIModeFail;
            else if ([value isEqual:KC(kSecUseAuthenticationUISkip)]) {
                if (operation != LCKeychainCopy) return fail(errSecParam, LCKeychainSafeOption(key, value, types));
                uiMode = LCKeychainAuthUIModeSkip;
            } else {
                if (!(passwordItem && operation == LCKeychainCopy) || (!LCKeychainIsBoolean(value) && ![value isKindOfClass:NSString.class])) {
                    return fail(errSecParam, LCKeychainSafeOption(key, value, types));
                }
            }
        } else if ([key isEqual:KC(kSecUseNoAuthenticationUI)]) {
            if (!LCKeychainIsBoolean(value)) return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            if ([value boolValue]) uiMode = LCKeychainAuthUIModeFail;
        } else if ([key isEqual:KC(kSecUseOperationPrompt)]) {
            if (![value isKindOfClass:NSString.class]) return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            operationPrompt = value;
#pragma clang diagnostic pop
        } else if ([key isEqual:KC(kSecUseAuthenticationContext)]) {
            if (![value isKindOfClass:LAContext.class]) return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            authContext = value;
        } else if ([key isEqual:KC(kSecUseDataProtectionKeychain)]) {
            if (!LCKeychainIsBoolean(value)) return fail(errSecParam, LCKeychainSafeOption(key, value, types));
        } else if ([key isEqual:KC(kSecAttrCreationDate)] || [key isEqual:KC(kSecAttrModificationDate)]) {
            if (operation == LCKeychainAdd || ![value isKindOfClass:NSDate.class]) {
                return fail(errSecParam, passwordItem ? @"invalid-password-date-selector" : @"invalid-date-selector");
            }
            attributes[key] = value;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        } else if ([key isEqual:KC(kSecValuePersistentRef)] || [key isEqual:KC(kSecMatchItemList)] || [key isEqual:KC(kSecUseItemList)]) {
#pragma clang diagnostic pop
            continue;
        } else if ([key isEqual:KC(kSecMatchEmailAddressIfPresent)]) {
            if (!certificateItem || operation != LCKeychainCopy || ![value isKindOfClass:NSString.class] || ![value length]) {
                return fail(errSecParam, @"invalid-certificate-email-filter");
            }
            certificateEmail = value;
        } else if ([key isEqual:KC(kSecMatchSubjectContains)]) {
            if (!certificateItem || operation != LCKeychainCopy || ![value isKindOfClass:NSString.class] || ![value length]) {
                return fail(errSecParam, @"invalid-certificate-subject-filter");
            }
            certificateSubject = value;
        } else if ([key isEqual:KC(kSecMatchCaseInsensitive)]) {
            if (operation != LCKeychainCopy || !LCKeychainIsBoolean(value)) {
                return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            }
            caseInsensitive = [value boolValue];
        } else if ([key isEqual:KC(kSecMatchTrustedOnly)]) {
            if (!certificateItem || operation != LCKeychainCopy || !LCKeychainIsBoolean(value)) {
                return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            }
            trustedOnly = [value boolValue];
        } else if ([key isEqual:KC(kSecMatchPolicy)]) {
            if (!certificateItem || operation != LCKeychainCopy ||
                CFGetTypeID((__bridge CFTypeRef)value) != SecPolicyGetTypeID()) {
                return fail(errSecParam, @"invalid-certificate-policy-filter");
            }
            certificatePolicy = (__bridge SecPolicyRef)value;
        } else if ([key isEqual:KC(kSecMatchIssuers)]) {
            if (!certificateItem || operation != LCKeychainCopy || ![value isKindOfClass:NSArray.class] || ![value count]) {
                return fail(errSecParam, @"invalid-certificate-issuer-filter");
            }
            for (id name in value) {
                if (![name isKindOfClass:NSData.class] || ![name length]) return fail(errSecParam, @"invalid-certificate-issuer-filter");
            }
            certificateIssuers = [NSSet setWithArray:value];
        } else if ([key isEqual:KC(kSecMatchValidOnDate)]) {
            if (!certificateItem || operation != LCKeychainCopy ||
                (value != NSNull.null && ![value isKindOfClass:NSDate.class])) {
                return fail(errSecParam, @"invalid-certificate-date-filter");
            }
            certificateDate = value == NSNull.null ? NSDate.date : value;
        } else if ([key isEqual:KC(kSecMatchLimit)]) {
            if (operation != LCKeychainCopy && operation != LCKeychainDelete) return fail(errSecParam, @"invalid-match-limit");
            if ([value isEqual:KC(kSecMatchLimitAll)]) matchLimit = NSUIntegerMax;
            else if ([value isEqual:KC(kSecMatchLimitOne)]) matchLimit = 1;
            else if ([value isKindOfClass:NSNumber.class] && !LCKeychainIsBoolean(value) &&
                     [value longLongValue] > 0 && [value isEqual:@([value longLongValue])]) {
                matchLimit = [value unsignedIntegerValue];
            } else return fail(errSecParam, @"unsupported-match-limit");
        } else if ((certificateItem || keyItem) && [key isEqual:KC(kSecValueRef)]) {
            valueReference = value;
        } else if ([key isEqual:byteAttribute] && [value isKindOfClass:NSString.class]) {
            id bytes = LCKeychainByteAttribute(value);
            if (!bytes) return fail(errSecParam, genericPassword ? @"invalid-generic-string-encoding" : @"invalid-application-tag");
            attributes[key] = bytes;
        } else if ([key isEqual:KC(kSecValueData)] && [value isKindOfClass:NSData.class]) {
            if (operation == LCKeychainAdd) {
                inputValueData = value;
                attributes[key] = value;
            }
            // On copy/update/delete, iOS securityd accepts and ignores kSecValueData (e.g. reused add dicts).
        } else if (LCKeychainValidAttribute(key, value, types, operation != LCKeychainAdd)) {
            attributes[key] = value;
        } else {
            return fail(errSecParam, LCKeychainSafeOption(key, value, types));
        }
    }

    // Resolve and enforce AccessGroup via entitlements context.
    NSString *resolvedGroup = nil;
    NSString *groupReason = nil;
    OSStatus groupStatus = LCKeychainResolveAccessGroup(attributes[KC(kSecAttrAccessGroup)],
                                                        context,
                                                        operation == LCKeychainAdd,
                                                        &resolvedGroup,
                                                        &groupReason);
    if (groupStatus != errSecSuccess) return fail(groupStatus, groupReason ?: @"access-group-error");
    if (resolvedGroup.length) {
        attributes[KC(kSecAttrAccessGroup)] = resolvedGroup;
    } else if (operation != LCKeychainAdd) {
        [attributes removeObjectForKey:KC(kSecAttrAccessGroup)];
    }

    // Prepare certificate / identity / key input.
    if (certificateItem && (operation == LCKeychainAdd || valueReference)) {
        if (valueReference && inputValueData) return fail(errSecParam, @"ambiguous-certificate-input");
        id certificate = valueReference;
        if (identityItem) {
            if (!valueReference || CFGetTypeID((__bridge CFTypeRef)valueReference) != SecIdentityGetTypeID()) {
                return fail(errSecParam, @"identity-reference-required");
            }
            SecIdentityRef identity = (__bridge SecIdentityRef)valueReference;
            SecCertificateRef cert = NULL;
            OSStatus st = SecIdentityCopyCertificate(identity, &cert);
            if (st != errSecSuccess || !cert) return fail(errSecDecode, @"identity-certificate-unavailable");
            certificate = CFBridgingRelease(cert);
            if (operation == LCKeychainAdd) {
                SecKeyRef key = NULL;
                st = SecIdentityCopyPrivateKey(identity, &key);
                if (st != errSecSuccess || !key) return fail(errSecDecode, @"identity-key-unavailable");
                id privateObj = CFBridgingRelease(key);
                NSMutableDictionary *keyRec = [@{KC(kSecClass): KC(kSecClassKey)} mutableCopy];
                for (NSString *name in LCKeychainAttributeTypes(KC(kSecClassKey))) {
                    if (attributes[name] && !LCKeychainAttributeTypes(KC(kSecClassCertificate))[name]) {
                        keyRec[name] = attributes[name];
                        [attributes removeObjectForKey:name];
                    }
                }
                for (NSString *name in @[KC(kSecAttrAccessGroup), KC(kSecAttrAccessible), KC(kSecAttrSynchronizable)]) {
                    if (attributes[name]) keyRec[name] = attributes[name];
                }
                NSString *keyReason = nil;
                st = LCKeychainPrepareKey(keyRec, privateObj, YES, &identityKeyPlaintext, &keyReason);
                if (st != errSecSuccess) return fail(st, keyReason);
                if (![keyRec[KC(kSecAttrKeyClass)] isEqual:KC(kSecAttrKeyClassPrivate)]) {
                    return fail(errSecParam, @"identity-requires-private-key");
                }
                identityKeyAttrs = keyRec;
            }
        }
        if (operation == LCKeychainAdd) {
            OSStatus st = LCKeychainPrepareCertificate(attributes, certificate, &inputValueData);
            if (st != errSecSuccess) return fail(st, @"invalid-certificate");
            if (identityItem && ![attributes[KC(kSecAttrPublicKeyHash)] isEqual:identityKeyAttrs[KC(kSecAttrApplicationLabel)]]) {
                return fail(errSecParam, @"identity-key-mismatch");
            }
            attributes[KC(kSecClass)] = KC(kSecClassCertificate);
        } else {
            if (CFGetTypeID((__bridge CFTypeRef)certificate) != SecCertificateGetTypeID()) return fail(errSecParam, @"invalid-certificate-reference");
            inputValueData = CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)certificate));
            if (!inputValueData) return fail(errSecDecode, @"invalid-certificate");
            // Compute issuer + serial for indexed matching against stored certificate rows.
            NSMutableDictionary *certMatcher = [NSMutableDictionary dictionary];
            if (LCKeychainPrepareCertificate(certMatcher, certificate, NULL) == errSecSuccess) {
                attributes[KC(kSecAttrIssuer)] = certMatcher[KC(kSecAttrIssuer)];
                attributes[KC(kSecAttrSerialNumber)] = certMatcher[KC(kSecAttrSerialNumber)];
            }
        }
    }

    if (keyItem && operation == LCKeychainAdd && !preparedKeyAttrs) {
        if ((valueReference && inputValueData) || [attributes[KC(kSecAttrIsPermanent)] isEqual:@NO]) {
            return fail(errSecParam, @"invalid-key-add");
        }
        NSString *keyReason = nil;
        OSStatus st = LCKeychainPrepareKey(attributes, valueReference, NO, &inputValueData, &keyReason);
        if (st != errSecSuccess) return fail(st, keyReason);
    } else if (keyItem && valueReference) {
        if (CFGetTypeID((__bridge CFTypeRef)valueReference) != SecKeyGetTypeID()) return fail(errSecParam, @"invalid-key-reference");
        NSDictionary *keyAttributes = CFBridgingRelease(LCManagedCopyKeyAttributes((__bridge SecKeyRef)valueReference, NULL));
        if (!LCKeychainSoftwareAsymmetricKey(keyAttributes)) {
            return fail(errSecUnimplemented, @"unsupported-key-reference");
        }
        for (NSString *name in @[KC(kSecAttrKeyType), KC(kSecAttrKeyClass), KC(kSecAttrApplicationLabel), KC(kSecAttrApplicationTag)]) {
            id value = keyAttributes[name];
            if (!value && [name isEqual:KC(kSecAttrApplicationTag)]) continue;
            if (!value) return fail(errSecDecode, @"incomplete-key-reference");
            if (attributes[name] && ![attributes[name] isEqual:value]) return errSecItemNotFound;
            attributes[name] = value;
        }
    }

    // Parse & validate updates dictionary.
    NSDictionary *changes = (__bridge NSDictionary *)updates;
    LCKeychainACLRecord *updatedACL = nil;
    NSData *updatedValueData = nil;
    if (operation == LCKeychainUpdate) {
        if (![changes isKindOfClass:NSDictionary.class] || !changes.count) return fail(errSecParam, @"invalid-update");
        NSMutableDictionary *normalized = changes.mutableCopy;

        if (normalized[KC(kSecAttrAccessControl)]) {
            id updRawACL = normalized[KC(kSecAttrAccessControl)];
            if (CFGetTypeID((__bridge CFTypeRef)updRawACL) != SecAccessControlGetTypeID()) {
                return fail(errSecParam, @"invalid-access-control-type");
            }
            NSString *aclReason = nil;
            OSStatus aclStatus = errSecSuccess;
            updatedACL = [LCKeychainACL recordFromAccessControl:(__bridge SecAccessControlRef)updRawACL
                                                    errorStatus:&aclStatus
                                                         reason:&aclReason];
            if (!updatedACL) return fail(aclStatus, aclReason ?: @"invalid-access-control");
            if (normalized[KC(kSecAttrAccessible)] && ![normalized[KC(kSecAttrAccessible)] isEqual:updatedACL.protection]) {
                return fail(errSecParam, @"conflicting-access-control");
            }
            normalized[KC(kSecAttrAccessible)] = updatedACL.protection;
            [normalized removeObjectForKey:KC(kSecAttrAccessControl)];
        }

        // Echoed timestamps are accepted and ignored (store owns timestamps).
        for (NSString *tsKey in @[KC(kSecAttrCreationDate), KC(kSecAttrModificationDate)]) {
            id val = normalized[tsKey];
            if (!val) continue;
            if (![val isKindOfClass:NSDate.class]) return fail(errSecParam, LCKeychainSafeOption(tsKey, val, types));
            [normalized removeObjectForKey:tsKey];
        }

        id byteVal = byteAttribute ? normalized[byteAttribute] : nil;
        if ([byteVal isKindOfClass:NSString.class]) {
            id bytes = LCKeychainByteAttribute(byteVal);
            if (!bytes) return fail(errSecParam, genericPassword ? @"invalid-generic-string-encoding" : @"invalid-application-tag");
            normalized[byteAttribute] = bytes;
        }

        for (NSString *key in normalized) {
            id value = normalized[key];
            if ([key isEqual:KC(kSecValueData)]) {
                if (![value isKindOfClass:NSData.class]) return fail(errSecParam, LCKeychainSafeOption(key, value, types));
                updatedValueData = value;
                continue;
            }
            if ([key isEqual:KC(kSecAttrAccessGroup)]) {
                return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            }
            if (!LCKeychainValidAttribute(key, value, types, NO)) {
                return fail(errSecParam, LCKeychainSafeOption(key, value, types));
            }
            if (certificateItem) {
                BOOL allowedCertUpdate = [key isEqual:KC(kSecAttrLabel)] || [key isEqual:KC(kSecAttrAccessible)] ||
                                         (!identityItem && [key isEqual:KC(kSecAttrSynchronizable)]);
                if (!allowedCertUpdate) return fail(errSecUnimplemented, @"unsupported-certificate-update");
            } else if (keyItem) {
                BOOL allowedKeyUpdate = [key isEqual:KC(kSecAttrLabel)] || [key isEqual:KC(kSecAttrApplicationTag)] ||
                                        [key isEqual:KC(kSecAttrAccessible)] || [key isEqual:KC(kSecAttrSynchronizable)] ||
                                        [key isEqual:KC(kSecAttrIsExtractable)] || [key isEqual:KC(kSecAttrIsSensitive)] ||
                                        [LCKeychainKeyUsageAttributes() containsObject:key];
                if (!allowedKeyUpdate) return fail(errSecUnimplemented, @"unsupported-key-update");
            }
        }
        [normalized removeObjectForKey:KC(kSecValueData)];
        changes = normalized.copy;
    }

    // Normalize kSecAttrSynchronizable filter on non-add operations.
    id sync = attributes[KC(kSecAttrSynchronizable)];
    if (operation != LCKeychainAdd) {
        if ([sync isEqual:KC(kSecAttrSynchronizableAny)]) [attributes removeObjectForKey:KC(kSecAttrSynchronizable)];
        else if (!sync && !hasPersistentSelector && !valueReference) attributes[KC(kSecAttrSynchronizable)] = @NO;
    }

    // Open SQLite store & software keybag.
    OSStatus openStatus = errSecSuccess;
    NSString *reason = nil;
    LCKeychainSQLiteStore *store = [LCKeychainSQLiteStore openStoreAtDirectory:directory errorStatus:&openStatus reason:&reason];
    if (!store) return fail(openStatus, reason ?: @"store-open-failed");

    // Automatically migrate any legacy items-v2 / items-v1 plist stores.
    NSData *(^identityBlock)(NSDictionary *) = ^NSData *(NSDictionary *item) { return LCKeychainIdentityHash(item); };
    LCKeychainProtectionBucket (^bucketBlock)(NSDictionary *) = ^LCKeychainProtectionBucket(NSDictionary *item) {
        return LCKeychainBucketForAccessible(item[KC(kSecAttrAccessible)]);
    };
    BOOL (^validateBlock)(NSDictionary *) = ^BOOL(NSDictionary *item) { return LCKeychainValidateLegacyRecord(item); };

    OSStatus migStatus = [store migrateLegacyPlistStoreAtDirectory:directory
                                                defaultAccessGroup:(context.ownsLegacyEmptyGroup ? context.defaultAccessGroup : nil)
                                                        metaMarker:@"v2-migrated"
                                                retireSourceOnDone:YES
                                                     validateBlock:validateBlock
                                                     identityBlock:identityBlock
                                                       bucketBlock:bucketBlock
                                                            reason:&reason];
    if (migStatus != errSecSuccess) {
        [store close];
        return fail(migStatus, reason ?: @"v2-migration-failed");
    }

    if (migration.oldDirectory) {
        migStatus = [store migrateLegacyPlistStoreAtDirectory:migration.oldDirectory
                                           defaultAccessGroup:(context.ownsLegacyEmptyGroup ? context.defaultAccessGroup : nil)
                                                   metaMarker:@"old-done"
                                           retireSourceOnDone:YES
                                                validateBlock:validateBlock
                                                identityBlock:identityBlock
                                                  bucketBlock:bucketBlock
                                                       reason:&reason];
        if (migStatus != errSecSuccess) {
            [store close];
            return fail(migStatus, reason ?: @"old-migration-failed");
        }
    }

    if (context.legacyExtensionDirectory) {
        NSString *extMarker = [@"ext-directory-migrated:" stringByAppendingString:context.legacyExtensionDirectory.lastPathComponent];
        migStatus = [store migrateLegacyPlistStoreAtDirectory:context.legacyExtensionDirectory
                                           defaultAccessGroup:context.defaultAccessGroup
                                                   metaMarker:extMarker
                                           retireSourceOnDone:YES
                                                validateBlock:validateBlock
                                                identityBlock:identityBlock
                                                  bucketBlock:bucketBlock
                                                       reason:&reason];
        if (migStatus != errSecSuccess) {
            [store close];
            return fail(migStatus, reason ?: @"ext-migration-failed");
        }
    }

    NSDictionary *defaults = (keyItem || certificateItem) ? @{KC(kSecAttrSynchronizable): @NO} : LCKeychainPasswordDefaults(itemClass);
    __block id output = nil;
    __block OSStatus status = errSecSuccess;

    // Build access group filter for queries when kSecAttrAccessGroup is omitted.
    NSSet<NSString *> *queryAllowedGroups = nil;
    if (operation != LCKeychainAdd && !attributes[KC(kSecAttrAccessGroup)] && context.enforceAccessGroups && context.allowedAccessGroups.count > 0) {
        NSMutableSet<NSString *> *allowed = context.allowedAccessGroups.mutableCopy;
        if (context.defaultAccessGroup.length) [allowed addObject:context.defaultAccessGroup];
        if (context.ownsLegacyEmptyGroup) [allowed addObject:@""];
        queryAllowedGroups = allowed.copy;
    }

    status = [store inTransaction:^OSStatus(NSString **txReason) {
        if (operation == LCKeychainAdd) {
            NSDate *now = NSDate.date;
            // Validate ApplicationPassword requirement on Add before writing.
            NSData *addAppPassword = nil;
            if (inputACL.requireApplicationPassword) {
                addAppPassword = [LCKeychainACL applicationPasswordForContext:authContext];
                if (!addAppPassword) {
                    *txReason = @"application-password-required-on-add";
                    return uiMode != LCKeychainAuthUIModeAllow ? errSecInteractionNotAllowed : errSecAuthFailed;
                }
            }

            if (preparedKeyAttrs) {
                for (NSUInteger i = 0; i < preparedKeyAttrs.count; i++) {
                    NSMutableDictionary *kAttrs = preparedKeyAttrs[i];
                    NSData *kPlain = preparedKeyPlaintexts[i];
                    id aclObj = i < preparedKeyACLs.count ? preparedKeyACLs[i] : NSNull.null;
                    LCKeychainACLRecord *kACL = [aclObj isKindOfClass:LCKeychainACLRecord.class] ? aclObj : nil;
                    NSData *kAppPwd = nil;
                    if (kACL.requireApplicationPassword) {
                        kAppPwd = [LCKeychainACL applicationPasswordForContext:authContext];
                        if (!kAppPwd) {
                            *txReason = @"application-password-required-on-key-add";
                            return errSecAuthFailed;
                        }
                    }
                    LCKeychainStoredRow *row = LCKeychainRowFromAttributes(kAttrs, kACL, nil, now, now);
                    OSStatus ins = [store insertRow:row plaintext:kPlain applicationPassword:kAppPwd reason:txReason];
                    if (ins != errSecSuccess) return ins;
                }
                return errSecSuccess;
            }

            if (identityKeyAttrs) {
                // Identity add: insert certificate + private key; reuse existing identical component.
                LCKeychainStoredRow *certRow = LCKeychainRowFromAttributes(attributes, inputACL, nil, now, now);
                LCKeychainStoredRow *keyRow = LCKeychainRowFromAttributes(identityKeyAttrs, inputACL, nil, now, now);

                OSStatus fetchSt = errSecSuccess;
                NSArray<LCKeychainStoredRow *> *existingAll = [store fetchRowsForClass:nil recordRefs:nil accessGroups:nil exactAttributes:nil errorStatus:&fetchSt reason:txReason];
                if (!existingAll) return fetchSt;

                LCKeychainStoredRow *existingCert = nil, *existingKey = nil;
                for (LCKeychainStoredRow *r in existingAll) {
                    if ([r.identityHash isEqual:certRow.identityHash]) existingCert = r;
                    if ([r.identityHash isEqual:keyRow.identityHash]) existingKey = r;
                }
                if (existingCert && existingKey) {
                    *txReason = @"duplicate-identity";
                    return errSecDuplicateItem;
                }
                if (existingCert) {
                    OSStatus decSt = errSecSuccess;
                    NSData *exData = [existingCert decryptValueWithKeybag:store.keybag applicationPassword:addAppPassword errorStatus:&decSt reason:txReason];
                    if (!exData || ![exData isEqual:inputValueData]) {
                        *txReason = @"identity-component-conflict";
                        return errSecDuplicateItem;
                    }
                    certRow = existingCert;
                } else {
                    OSStatus ins = [store insertRow:certRow plaintext:inputValueData applicationPassword:addAppPassword reason:txReason];
                    if (ins != errSecSuccess) return ins;
                }
                if (existingKey) {
                    OSStatus decSt = errSecSuccess;
                    NSData *exData = [existingKey decryptValueWithKeybag:store.keybag applicationPassword:addAppPassword errorStatus:&decSt reason:txReason];
                    if (!exData || ![exData isEqual:identityKeyPlaintext]) {
                        *txReason = @"identity-component-conflict";
                        return errSecDuplicateItem;
                    }
                    keyRow = existingKey;
                } else {
                    OSStatus ins = [store insertRow:keyRow plaintext:identityKeyPlaintext applicationPassword:addAppPassword reason:txReason];
                    if (ins != errSecSuccess) return ins;
                }

                if (result && (returnAttributes || returnData || returnRef || returnPersistentRef)) {
                    output = LCKeychainBuildResult(certRow, inputValueData, keyRow, identityKeyPlaintext, defaults,
                                                   returnData, returnAttributes, returnRef, returnPersistentRef,
                                                   authContext, operationPrompt);
                    if ((returnRef || returnPersistentRef) && !output) {
                        *txReason = @"reference-restore-failed";
                        return errSecDecode;
                    }
                }
                return errSecSuccess;
            }

            // Standard single-item Add.
            NSData *plain = inputValueData ?: NSData.data;
            LCKeychainStoredRow *row = LCKeychainRowFromAttributes(attributes, inputACL, nil, now, now);
            OSStatus ins = [store insertRow:row plaintext:plain applicationPassword:addAppPassword reason:txReason];
            if (ins != errSecSuccess) return ins;

            if (result && (returnAttributes || returnData || returnRef || returnPersistentRef)) {
                output = LCKeychainBuildResult(row, plain, nil, nil, defaults,
                                               returnData, returnAttributes, returnRef, returnPersistentRef,
                                               authContext, operationPrompt);
                if ((returnRef || returnPersistentRef) && !output) {
                    *txReason = @"reference-restore-failed";
                    return errSecDecode;
                }
            }
            return errSecSuccess;
        }

        // Copy / Update / Delete path.
        NSString *fetchClass = identityItem ? nil : itemClass;
        OSStatus fetchSt = errSecSuccess;
        NSArray<LCKeychainStoredRow *> *allRows = [store fetchRowsForClass:fetchClass
                                                                recordRefs:(identityItem ? nil : recordRefs)
                                                              accessGroups:queryAllowedGroups
                                                           exactAttributes:caseInsensitive ? nil : attributes
                                                               errorStatus:&fetchSt
                                                                    reason:txReason];
        if (!allRows) return fetchSt;

        // Build objectList matcher (if kSecMatchItemList / kSecUseItemList contained native Sec*Refs).
        NSMutableSet<NSData *> *objectListCertDERs = nil;
        NSMutableArray<NSDictionary *> *objectListKeyIds = nil;
        if (objectListFilter.count) {
            for (id obj in objectListFilter) {
                CFTypeID tid = CFGetTypeID((__bridge CFTypeRef)obj);
                if (tid == SecCertificateGetTypeID()) {
                    NSData *der = CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)obj));
                    if (der) {
                        if (!objectListCertDERs) objectListCertDERs = [NSMutableSet set];
                        [objectListCertDERs addObject:der];
                    }
                } else if (tid == SecIdentityGetTypeID()) {
                    SecCertificateRef cert = NULL;
                    if (SecIdentityCopyCertificate((__bridge SecIdentityRef)obj, &cert) == errSecSuccess && cert) {
                        NSData *der = CFBridgingRelease(SecCertificateCopyData(cert));
                        CFRelease(cert);
                        if (der) {
                            if (!objectListCertDERs) objectListCertDERs = [NSMutableSet set];
                            [objectListCertDERs addObject:der];
                        }
                    }
                } else if (tid == SecKeyGetTypeID()) {
                    NSDictionary *ka = CFBridgingRelease(LCManagedCopyKeyAttributes((__bridge SecKeyRef)obj, NULL));
                    if (ka[KC(kSecAttrApplicationLabel)]) {
                        if (!objectListKeyIds) objectListKeyIds = [NSMutableArray array];
                        [objectListKeyIds addObject:ka];
                    }
                }
            }
        }

        // Build issuer graph & private key index for certificate / identity lookups.
        NSMutableDictionary<NSString *, NSMutableDictionary<NSData *, NSMutableSet<NSData *> *> *> *issuerLinks =
            certificateIssuers ? [NSMutableDictionary dictionary] : nil;
        if (issuerLinks) {
            for (LCKeychainStoredRow *r in allRows) {
                if (![r.itemClass isEqual:KC(kSecClassCertificate)]) continue;
                NSData *subject = r.attributes[KC(kSecAttrSubject)];
                NSData *issuer = r.attributes[KC(kSecAttrIssuer)];
                if (!subject || !issuer || [subject isEqual:issuer]) continue;
                if (!issuerLinks[r.accessGroup]) issuerLinks[r.accessGroup] = [NSMutableDictionary dictionary];
                if (!issuerLinks[r.accessGroup][subject]) issuerLinks[r.accessGroup][subject] = [NSMutableSet set];
                [issuerLinks[r.accessGroup][subject] addObject:issuer];
            }
        }

        NSMutableDictionary<NSArray *, NSMutableArray<LCKeychainStoredRow *> *> *privateKeyIndex =
            identityItem ? [NSMutableDictionary dictionary] : nil;
        if (identityItem) {
            for (LCKeychainStoredRow *r in allRows) {
                if (![r.itemClass isEqual:KC(kSecClassKey)] ||
                    ![r.attributes[KC(kSecAttrKeyClass)] isEqual:KC(kSecAttrKeyClassPrivate)]) continue;
                NSArray *pair = LCKeychainIdentityPair(r.attributes, KC(kSecAttrApplicationLabel));
                if (!pair) continue;
                if (!privateKeyIndex[pair]) privateKeyIndex[pair] = [NSMutableArray array];
                [privateKeyIndex[pair] addObject:r];
            }
        }

        NSMutableArray<LCKeychainStoredRow *> *matchedRows = [NSMutableArray array];
        NSMutableDictionary<NSData *, LCKeychainStoredRow *> *matchedIdentityKeys = identityItem ? [NSMutableDictionary dictionary] : nil;
        NSMutableDictionary<NSData *, NSData *> *cachedDecrypted = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSData *, NSData *> *cachedKeyDecrypted = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSData *, NSData *> *cachedAppPasswords = [NSMutableDictionary dictionary];
        BOOL requireUniqueKey = keyItem && valueReference && operation != LCKeychainCopy;
        NSUInteger effectiveLimit = requireUniqueKey ? 2 : matchLimit;

        for (LCKeychainStoredRow *row in allRows) {
            if (LCKeychainIsPeerGroup(context, row.accessGroup)) continue;
            if (recordRefs && ![recordRefs containsObject:row.recordRef]) continue;

            // If inputACL was provided as a non-password selector, match its protection/ACL.
            if (inputACL && !passwordItem) {
                if (![row.accessible isEqualToString:inputACL.protection]) continue;
            }

            LCKeychainStoredRow *pairedKey = nil;
            if (identityItem) {
                if (![row.itemClass isEqual:KC(kSecClassCertificate)]) continue;
                NSArray *pair = LCKeychainIdentityPair(row.attributes, KC(kSecAttrPublicKeyHash));
                for (LCKeychainStoredRow *kRow in pair ? privateKeyIndex[pair] : nil) {
                    if (LCKeychainMatches(row.attributes, kRow.attributes, attributes, defaults, caseInsensitive, context)) {
                        pairedKey = kRow;
                        break;
                    }
                }
                if (!pairedKey) continue;
            } else {
                if (![row.itemClass isEqualToString:itemClass]) continue;
                if (!LCKeychainMatches(row.attributes, nil, attributes, defaults, caseInsensitive, context)) continue;
            }

            if (objectListKeyIds.count) {
                BOOL hit = NO;
                for (NSDictionary *ka in objectListKeyIds) {
                    if ([ka[KC(kSecAttrApplicationLabel)] isEqual:row.attributes[KC(kSecAttrApplicationLabel)]] &&
                        [ka[KC(kSecAttrKeyClass)] isEqual:row.attributes[KC(kSecAttrKeyClass)]] &&
                        [ka[KC(kSecAttrKeyType)] isEqual:row.attributes[KC(kSecAttrKeyType)]]) {
                        hit = YES;
                        break;
                    }
                }
                if (!hit) continue;
            }

            if (certificateIssuers) {
                NSDictionary *links = issuerLinks[row.accessGroup];
                NSMutableSet *frontier = [NSMutableSet setWithObject:row.attributes[KC(kSecAttrIssuer)]];
                NSMutableSet *visited = [NSMutableSet set];
                BOOL found = NO;
                for (NSUInteger depth = 0; frontier.count && depth <= 10; depth++) {
                    if ([frontier intersectsSet:certificateIssuers]) { found = YES; break; }
                    [visited unionSet:frontier];
                    NSMutableSet *next = [NSMutableSet set];
                    for (NSData *name in frontier) {
                        if (links[name]) [next unionSet:links[name]];
                    }
                    [next minusSet:visited];
                    frontier = next;
                }
                if (!found) continue;
            }

            // Evaluate ACL + decrypt if needed for certificate filtering or copy result.
            BOOL needsCertBytes = (certificateEmail || certificateDate || certificateSubject || certificatePolicy || trustedOnly || objectListCertDERs.count > 0);
            BOOL needsSecretOnCopy = (operation == LCKeychainCopy) && (returnData || returnRef || needsCertBytes);
            BOOL needsAuthOnCopy = (operation == LCKeychainCopy) && (needsSecretOnCopy || (row.acl.requiresInteractiveAuth && !row.acl.requirePrivateKeyUsage));

            if (needsAuthOnCopy) {
                NSData *appPwd = nil;
                NSString *authReason = nil;
                OSStatus authSt = [LCKeychainACL evaluateACL:row.acl
                                                   operation:LCKeychainACLOperationRead
                                                     context:authContext
                                                      uiMode:uiMode
                                                      prompt:operationPrompt
                                             outAppPassword:&appPwd
                                                      reason:&authReason];
                if (authSt != errSecSuccess) {
                    if (uiMode == LCKeychainAuthUIModeSkip && authSt == errSecInteractionNotAllowed) {
                        continue; // Skip protected item when kSecUseAuthenticationUISkip is set.
                    }
                    *txReason = authReason ?: @"acl-auth-failed";
                    return authSt;
                }
                if (appPwd) cachedAppPasswords[row.recordRef] = appPwd;
            }

            if (needsCertBytes || (operation == LCKeychainCopy && (returnData || returnRef))) {
                OSStatus decSt = errSecSuccess;
                NSData *plain = [row decryptValueWithKeybag:store.keybag
                                        applicationPassword:cachedAppPasswords[row.recordRef]
                                                errorStatus:&decSt
                                                     reason:txReason];
                if (!plain) return decSt;
                cachedDecrypted[row.recordRef] = plain;

                if (objectListCertDERs.count && ![objectListCertDERs containsObject:plain]) continue;
                if ((certificateEmail || certificateDate || certificateSubject || certificatePolicy || trustedOnly) &&
                    !LCKeychainCertificateMatches(plain, certificateEmail, certificateDate, certificateSubject,
                                                  caseInsensitive, certificatePolicy, trustedOnly)) {
                    continue;
                }
                if (pairedKey && returnRef) {
                    NSData *kAppPwd = nil;
                    NSString *kAuthReason = nil;
                    OSStatus kAuthSt = [LCKeychainACL evaluateACL:pairedKey.acl
                                                        operation:LCKeychainACLOperationRead
                                                          context:authContext
                                                           uiMode:uiMode
                                                           prompt:operationPrompt
                                                  outAppPassword:&kAppPwd
                                                           reason:&kAuthReason];
                    if (kAuthSt != errSecSuccess) {
                        if (uiMode == LCKeychainAuthUIModeSkip && kAuthSt == errSecInteractionNotAllowed) continue;
                        *txReason = kAuthReason ?: @"identity-key-auth-failed";
                        return kAuthSt;
                    }
                    OSStatus kDecSt = errSecSuccess;
                    NSData *kPlain = [pairedKey decryptValueWithKeybag:store.keybag
                                                   applicationPassword:kAppPwd
                                                           errorStatus:&kDecSt
                                                                reason:txReason];
                    if (!kPlain) return kDecSt;
                    cachedKeyDecrypted[pairedKey.recordRef] = kPlain;
                }
            }

            [matchedRows addObject:row];
            if (pairedKey) matchedIdentityKeys[row.recordRef] = pairedKey;
            if (matchedRows.count >= effectiveLimit) break;
        }

        if (requireUniqueKey && matchedRows.count > 1) {
            *txReason = @"ambiguous-key-reference";
            return errSecParam;
        }

        if (!matchedRows.count) {
            *txReason = @"item-not-found";
            return errSecItemNotFound;
        }

        if (operation == LCKeychainCopy) {
            if (result && (returnAttributes || returnData || returnRef || returnPersistentRef)) {
                NSMutableArray *results = [NSMutableArray arrayWithCapacity:matchedRows.count];
                for (LCKeychainStoredRow *row in matchedRows) {
                    LCKeychainStoredRow *pairedKey = matchedIdentityKeys[row.recordRef];
                    id built = LCKeychainBuildResult(row,
                                                     cachedDecrypted[row.recordRef],
                                                     pairedKey,
                                                     pairedKey ? cachedKeyDecrypted[pairedKey.recordRef] : nil,
                                                     defaults,
                                                     returnData,
                                                     returnAttributes,
                                                     returnRef,
                                                     returnPersistentRef,
                                                     authContext,
                                                     operationPrompt);
                    if (!built) {
                        *txReason = @"reference-restore-failed";
                        return errSecDecode;
                    }
                    [results addObject:built];
                }
                output = (matchLimit == 1) ? results.firstObject : results.copy;
            }
            return errSecSuccess;
        }

        if (operation == LCKeychainDelete) {
            NSMutableArray<NSData *> *refsToDelete = [NSMutableArray arrayWithCapacity:matchedRows.count];
            for (LCKeychainStoredRow *row in matchedRows) {
                [refsToDelete addObject:row.recordRef];
            }
            return [store deleteRowsWithRefs:refsToDelete reason:txReason];
        }

        // LCKeychainUpdate: validate collisions across the full class before applying updates.
        NSDate *now = NSDate.date;
        NSMutableSet<NSData *> *matchedRefSet = [NSMutableSet setWithCapacity:matchedRows.count];
        for (LCKeychainStoredRow *r in matchedRows) [matchedRefSet addObject:r.recordRef];

        NSMutableSet<NSData *> *untouchedHashes = [NSMutableSet set];
        for (LCKeychainStoredRow *r in allRows) {
            if (![matchedRefSet containsObject:r.recordRef]) [untouchedHashes addObject:r.identityHash];
        }

        NSMutableArray<LCKeychainStoredRow *> *updatedRows = [NSMutableArray arrayWithCapacity:matchedRows.count];
        NSMutableArray<id> *newPlaintexts = [NSMutableArray arrayWithCapacity:matchedRows.count];
        NSMutableArray<id> *newAppPwds = [NSMutableArray arrayWithCapacity:matchedRows.count];
        NSMutableSet<NSData *> *batchHashes = [NSMutableSet set];
        BOOL conflictsWithExisting = NO, conflictsWithinUpdate = NO;

        for (LCKeychainStoredRow *row in matchedRows) {
            // Authenticate update if existing item has an ACL.
            NSData *oldAppPwd = nil;
            NSString *authReason = nil;
            OSStatus authSt = [LCKeychainACL evaluateACL:row.acl
                                               operation:LCKeychainACLOperationUpdate
                                                 context:authContext
                                                  uiMode:uiMode
                                                  prompt:operationPrompt
                                         outAppPassword:&oldAppPwd
                                                  reason:&authReason];
            if (authSt != errSecSuccess) {
                *txReason = authReason ?: @"update-auth-failed";
                return authSt;
            }

            NSMutableDictionary *merged = row.attributes.mutableCopy;
            [merged addEntriesFromDictionary:changes];
            LCKeychainACLRecord *targetACL = updatedACL ?: row.acl;
            LCKeychainStoredRow *updatedRow = LCKeychainRowFromAttributes(merged, targetACL, row.recordRef, row.creationDate, now);
            updatedRow.encryptedValue = row.encryptedValue;

            if ([untouchedHashes containsObject:updatedRow.identityHash]) conflictsWithExisting = YES;
            if ([batchHashes containsObject:updatedRow.identityHash]) conflictsWithinUpdate = YES;
            [batchHashes addObject:updatedRow.identityHash];

            BOOL needReencrypt = (updatedValueData != nil) ||
                                 (updatedRow.protectionBucket != row.protectionBucket) ||
                                 (updatedACL != nil);
            NSData *targetPlaintext = nil;
            NSData *targetAppPwd = nil;
            if (needReencrypt) {
                if (updatedValueData) {
                    targetPlaintext = updatedValueData;
                } else {
                    OSStatus decSt = errSecSuccess;
                    targetPlaintext = [row decryptValueWithKeybag:store.keybag
                                              applicationPassword:oldAppPwd
                                                      errorStatus:&decSt
                                                           reason:txReason];
                    if (!targetPlaintext) return decSt;
                }
                if (targetACL.requireApplicationPassword) {
                    targetAppPwd = [LCKeychainACL applicationPasswordForContext:authContext] ?: oldAppPwd;
                    if (!targetAppPwd) {
                        *txReason = @"application-password-required-on-update";
                        return errSecAuthFailed;
                    }
                }
            }

            [updatedRows addObject:updatedRow];
            [newPlaintexts addObject:targetPlaintext ?: NSNull.null];
            [newAppPwds addObject:targetAppPwd ?: NSNull.null];
        }

        if (conflictsWithExisting || conflictsWithinUpdate) {
            NSString *conflictKind = conflictsWithExisting && conflictsWithinUpdate ? @"duplicate-item-update-both" :
                conflictsWithExisting ? @"duplicate-item-update-existing" : @"duplicate-item-update-batch";
            NSMutableArray<NSString *> *fields = [NSMutableArray array];
            NSArray<NSString *> *identityFields = passwordItem ? (genericPassword ? @[KC(kSecAttrAccount), KC(kSecAttrService)] :
                @[KC(kSecAttrAccount), KC(kSecAttrServer), KC(kSecAttrSecurityDomain), KC(kSecAttrProtocol),
                  KC(kSecAttrAuthenticationType), KC(kSecAttrPort), KC(kSecAttrPath)]) :
                keyItem ? @[KC(kSecAttrApplicationTag)] : @[];
            if (!identityItem) identityFields = [identityFields arrayByAddingObject:KC(kSecAttrSynchronizable)];
            for (NSString *field in identityFields) {
                id val = changes[field];
                if (!val) continue;
                id defaultVal = [field isEqual:KC(kSecAttrApplicationTag)] ? NSData.data : defaults[field];
                for (LCKeychainStoredRow *origRow in matchedRows) {
                    if (![val isEqual:(origRow.attributes[field] ?: defaultVal)]) {
                        [fields addObject:field];
                        break;
                    }
                }
            }
            *txReason = [NSString stringWithFormat:@"%@ matched=%lu identity-fields=%@", conflictKind,
                (unsigned long)matchedRows.count, fields.count ? [fields componentsJoinedByString:@","] : @"none"];
            return errSecDuplicateItem;
        }

        // Apply all updates atomically inside this SQLite transaction.
        // To avoid transient UNIQUE conflicts when swapping identities within a batch, update via delete + re-insert
        // when identity_hash changed across multiple rows, or update directly when single row.
        for (NSUInteger i = 0; i < updatedRows.count; i++) {
            LCKeychainStoredRow *uRow = updatedRows[i];
            NSData *plain = [newPlaintexts[i] isKindOfClass:NSData.class] ? newPlaintexts[i] : nil;
            NSData *pwd = [newAppPwds[i] isKindOfClass:NSData.class] ? newAppPwds[i] : nil;
            OSStatus uSt = [store updateRow:uRow newPlaintext:plain applicationPassword:pwd reason:txReason];
            if (uSt != errSecSuccess) return uSt;
        }
        return errSecSuccess;
    } reason:&reason];

    [store close];

    if (status != errSecSuccess) return fail(status, reason);
    if (result && output) *result = CFBridgingRetain(output);
    return errSecSuccess;
}

#pragma mark - Public Perform Wrappers

OSStatus LCManagedKeychainPerform(NSURL *directory, LCKeychainOperation operation,
                                  CFDictionaryRef input, CFDictionaryRef updates, CFTypeRef *result) {
    return LCKeychainPerform(directory, nil, operation, input, updates, result, nil, nil, nil, nil, nil, nil, NULL);
}

OSStatus LCManagedKeychainPerformWithLegacyRead(NSURL *directory, LCKeychainOperation operation,
    CFDictionaryRef input, CFDictionaryRef updates, CFTypeRef *result, LCKeychainLegacyRead legacyRead) {
    return LCKeychainPerform(directory, nil, operation, input, updates, result, nil, nil, nil, nil, legacyRead, nil, NULL);
}

OSStatus LCManagedKeychainPerformMigrating(NSURL *directory, LCKeychainMigration *migration,
    LCKeychainOperation operation, CFDictionaryRef input, CFDictionaryRef updates, CFTypeRef *result) {
    return LCKeychainPerform(directory, nil, operation, input, updates, result, nil, nil, nil, nil, nil, migration, NULL);
}

OSStatus LCManagedKeychainPerformWithContext(NSURL *directory,
                                             LCKeychainContext *context,
                                             LCKeychainMigration *migration,
                                             LCKeychainOperation operation,
                                             CFDictionaryRef input,
                                             CFDictionaryRef updates,
                                             CFTypeRef *result) {
    return LCKeychainPerform(directory, context, operation, input, updates, result, nil, nil, nil, nil, nil, migration, NULL);
}

#pragma mark - Software Key Generation & Import

static NSString *LCKeychainKeyParameterReason(NSString *location, id key, id value, NSString *problem) {
    static NSCharacterSet *nonIdentifier;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nonIdentifier = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-"].invertedSet;
    });
    NSString *field = [key isKindOfClass:NSString.class] && [key length] > 0 && [key length] <= 64 &&
        [key rangeOfCharacterFromSet:nonIdentifier].location == NSNotFound ? key : @"unavailable";
    return [NSString stringWithFormat:@"phase=parameters location=%@ field=%@ value-type=%@ issue=%@",
        location, field, value ? LCKeychainOptionValueType(value) : @"missing", problem];
}

static OSStatus LCKeychainParseKeyOptions(id input,
                                          BOOL import,
                                          LCKeychainContext *context,
                                          NSDictionary **native,
                                          NSArray<NSMutableDictionary *> **storage,
                                          NSArray<id> **acls,
                                          LAContext **outAuthContext,
                                          NSString **outPrompt,
                                          BOOL *softwareToken,
                                          NSString **reason) {
    NSString *root = import ? @"import" : @"top";
    if (![input isKindOfClass:NSDictionary.class]) {
        *reason = LCKeychainKeyParameterReason(root, @"parameters", input, @"expected-dictionary");
        return errSecParam;
    }
    NSDictionary *options = input;
    NSString *privateAttrs = KC(kSecPrivateKeyAttrs), *publicAttrs = KC(kSecPublicKeyAttrs);
    NSString *token = KC(kSecAttrTokenID), *permanent = KC(kSecAttrIsPermanent);
    NSDictionary *privateOptions = options[privateAttrs], *publicOptions = options[publicAttrs];
    if (import && (privateOptions || publicOptions)) {
        *reason = LCKeychainKeyParameterReason(root, privateOptions ? privateAttrs : publicAttrs,
            privateOptions ?: publicOptions, @"unsupported-key-attributes-dictionary");
        return errSecUnimplemented;
    }
    if ((privateOptions && ![privateOptions isKindOfClass:NSDictionary.class]) ||
        (publicOptions && ![publicOptions isKindOfClass:NSDictionary.class])) {
        BOOL invalidPrivate = privateOptions && ![privateOptions isKindOfClass:NSDictionary.class];
        *reason = LCKeychainKeyParameterReason(root, invalidPrivate ? privateAttrs : publicAttrs,
            invalidPrivate ? privateOptions : publicOptions, @"expected-dictionary");
        return errSecParam;
    }
    *softwareToken = options[token] || privateOptions[token] || publicOptions[token];
    NSArray *levels = import ? @[options] : @[options, privateOptions ?: @{}, publicOptions ?: @{}];
    NSArray *locations = @[root, @"private", @"public"];
    NSDictionary *types = LCKeychainAttributeTypes(KC(kSecClassKey));
    NSMutableDictionary *crypto = [NSMutableDictionary dictionary];
    NSMutableArray<NSMutableDictionary *> *records = [NSMutableArray array];
    NSMutableArray<id> *levelACLs = [NSMutableArray array];

    for (NSUInteger index = 0; index < levels.count; index++) {
        NSString *location = locations[index];
        NSDictionary *level = levels[index];
        LCKeychainACLRecord *levelACL = nil;
        if (level[KC(kSecAttrAccessControl)]) {
            id rawACL = level[KC(kSecAttrAccessControl)];
            if (CFGetTypeID((__bridge CFTypeRef)rawACL) != SecAccessControlGetTypeID()) {
                *reason = LCKeychainKeyParameterReason(location, KC(kSecAttrAccessControl), rawACL, @"invalid-access-control-type");
                return errSecParam;
            }
            OSStatus aclSt = errSecSuccess;
            NSString *aclReason = nil;
            levelACL = [LCKeychainACL recordFromAccessControl:(__bridge SecAccessControlRef)rawACL errorStatus:&aclSt reason:&aclReason];
            if (!levelACL) {
                *reason = LCKeychainKeyParameterReason(location, KC(kSecAttrAccessControl), rawACL, aclReason ?: @"invalid-acl");
                return aclSt;
            }
            if (level[KC(kSecAttrAccessible)] && ![level[KC(kSecAttrAccessible)] isEqual:levelACL.protection]) {
                *reason = LCKeychainKeyParameterReason(location, KC(kSecAttrAccessControl), rawACL, @"conflicting-access-control");
                return errSecParam;
            }
        }
        [levelACLs addObject:levelACL ?: NSNull.null];

        NSMutableDictionary *record = [NSMutableDictionary dictionary];
        if (levelACL && !import) {
            record[KC(kSecAttrAccessible)] = levelACL.protection;
        }
        for (id field in level) {
            id value = level[field];
            BOOL valid = YES;
            if (!index && ([field isEqual:privateAttrs] || [field isEqual:publicAttrs])) continue;
            if ([field isEqual:KC(kSecAttrAccessControl)]) continue;
            if ([field isEqual:KC(kSecClass)]) {
                if ([KC(kSecClassKey) isEqual:value]) continue;
                *reason = LCKeychainKeyParameterReason(location, field, value, @"expected-key-item-class");
                return errSecParam;
            }
            if ([field isEqual:token]) {
                valid = [value isKindOfClass:NSString.class] && [value length] > 0;
                if (valid && !import) record[field] = value;
            } else if ([field isEqual:KC(kSecUseAuthenticationContext)]) {
                valid = [value isKindOfClass:LAContext.class];
                if (valid && outAuthContext && !*outAuthContext) *outAuthContext = value;
            } else if ([field isEqual:KC(kSecUseDataProtectionKeychain)]) {
                valid = LCKeychainIsBoolean(value);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            } else if ([field isEqual:KC(kSecUseNoAuthenticationUI)]) {
                valid = LCKeychainIsBoolean(value);
            } else if ([field isEqual:KC(kSecUseOperationPrompt)]) {
                valid = [value isKindOfClass:NSString.class];
                if (valid && outPrompt && !*outPrompt) *outPrompt = value;
            } else if ([field isEqual:KC(kSecUseAuthenticationUI)]) {
                valid = [value isEqual:KC(kSecUseAuthenticationUIAllow)] || [value isEqual:KC(kSecUseAuthenticationUIFail)];
#pragma clang diagnostic pop
            } else if (import && [field isEqual:permanent]) {
                valid = LCKeychainIsBoolean(value);
                if (valid && [value boolValue]) {
                    *reason = LCKeychainKeyParameterReason(location, field, value, @"use-SecItemAdd-to-persist-import");
                    return errSecUnimplemented;
                }
            } else if ([field isEqual:KC(kSecAttrKeyType)] || [field isEqual:KC(kSecAttrKeyClass)] ||
                       [field isEqual:KC(kSecAttrKeySizeInBits)]) {
                valid = LCKeychainValidAttribute(field, value, types, NO);
                if (valid && !index && (import || ![field isEqual:KC(kSecAttrKeyClass)])) crypto[field] = value;
            } else if ([field isKindOfClass:NSString.class] && types[field]) {
                id normalized = [field isEqual:KC(kSecAttrApplicationTag)] ? LCKeychainByteAttribute(value) : value;
                valid = LCKeychainValidAttribute(field, normalized, types, NO);
                if (valid && !import) record[field] = normalized;
            } else {
                *reason = LCKeychainKeyParameterReason(location, field, value, @"unsupported-key-option");
                return errSecUnimplemented;
            }
            if (!valid) {
                *reason = LCKeychainKeyParameterReason(location, field, value, @"invalid-value");
                return errSecParam;
            }
        }
        if (!import) [records addObject:record];
    }

    NSString *keyType = KC(kSecAttrKeyType), *shape = import ? KC(kSecAttrKeyClass) : KC(kSecAttrKeySizeInBits);
    if (!crypto[keyType] || !crypto[shape]) {
        *reason = LCKeychainKeyParameterReason(root, !crypto[keyType] ? keyType : shape, nil, @"missing-required-field");
        return errSecParam;
    }

    if (!import) {
        crypto[permanent] = @NO;
        NSMutableDictionary *privateRecord = [records[0] mutableCopy];
        NSMutableDictionary *publicRecord = [records[0] mutableCopy];
        [privateRecord addEntriesFromDictionary:records[1]];
        [publicRecord addEntriesFromDictionary:records[2]];

        // Apply Entitlements AccessGroup resolution for private & public records.
        for (NSMutableDictionary *rec in @[privateRecord, publicRecord]) {
            NSString *resolved = nil, *gReason = nil;
            OSStatus gSt = LCKeychainResolveAccessGroup(rec[KC(kSecAttrAccessGroup)], context, YES, &resolved, &gReason);
            if (gSt != errSecSuccess) {
                *reason = gReason ?: @"access-group-not-entitled";
                return gSt;
            }
            if (resolved.length) rec[KC(kSecAttrAccessGroup)] = resolved;
        }

        if (!privateRecord[permanent] && (options[token] || privateOptions[token])) privateRecord[permanent] = @YES;
        if (*softwareToken && !privateRecord[KC(kSecAttrIsExtractable)]) {
            privateRecord[KC(kSecAttrIsExtractable)] = @NO;
        }
        *storage = @[privateRecord, publicRecord];

        id privACL = levelACLs[1] != NSNull.null ? levelACLs[1] : levelACLs[0];
        id pubACL = levelACLs[2] != NSNull.null ? levelACLs[2] : levelACLs[0];
        if (acls) *acls = @[privACL, pubACL];
    }
    *native = crypto;
    return errSecSuccess;
}

static SecKeyRef LCKeychainKeyFailure(NSString *operation, OSStatus status, NSString *reason,
                                      BOOL softwareToken, CFErrorRef *error) {
    LCKeychainLogMessage(operation, @"key", status, softwareToken ? [reason stringByAppendingString:@" backend=software-token"] : reason);
    if (error) *error = CFErrorCreate(NULL, kCFErrorDomainOSStatus, status, NULL);
    return NULL;
}

SecKeyRef LCManagedCreateKeyWithData(CFDataRef data, CFDictionaryRef parameters, CFErrorRef *error) {
    if (error) *error = NULL;
    NSString *operation = @"SecKeyCreateWithData", *reason = nil;
    if (![(__bridge id)data isKindOfClass:NSData.class]) {
        reason = LCKeychainKeyParameterReason(@"import", @"keyData", (__bridge id)data, @"expected-data");
        return LCKeychainKeyFailure(operation, errSecParam, reason, NO, error);
    }
    NSDictionary *native = nil;
    BOOL softwareToken = NO;
    OSStatus status = LCKeychainParseKeyOptions((__bridge id)parameters, YES, nil, &native, NULL, NULL, NULL, NULL, &softwareToken, &reason);
    if (status != errSecSuccess) return LCKeychainKeyFailure(operation, status, reason, softwareToken, error);
    CFErrorRef nativeError = NULL;
    SecKeyRef key = SecKeyCreateWithData(data, (__bridge CFDictionaryRef)native, &nativeError);
    if (!key) {
        LCKeychainLogMessage(operation, @"key", LCKeyCreationErrorStatus(nativeError), @"phase=crypto issue=import-failed");
    } else {
        NSDictionary *inParams = (__bridge NSDictionary *)parameters;
        LCKeychainACLRecord *acl = nil;
        if (inParams[KC(kSecAttrAccessControl)]) {
            acl = [LCKeychainACL recordFromAccessControl:(__bridge SecAccessControlRef)inParams[KC(kSecAttrAccessControl)]
                                             errorStatus:NULL reason:NULL];
        }
        LCKeychainAttachKeyMetadata(key, inParams, acl, inParams[KC(kSecUseAuthenticationContext)], nil);
        if (softwareToken) LCKeychainLogMessage(operation, @"key", errSecSuccess, @"token-key-import-software-emulated");
    }
    if (error) *error = nativeError;
    else if (nativeError) CFRelease(nativeError);
    return key;
}

static SecKeyRef LCManagedGenerateSoftwareKey(NSURL *directory,
                                              LCKeychainContext *context,
                                              NSString *operation,
                                              CFDictionaryRef parameters,
                                              SecKeyRef *publicKey,
                                              CFErrorRef *error) CF_RETURNS_RETAINED {
    if (publicKey) *publicKey = NULL;
    if (error) *error = NULL;
    NSString *reason = nil;
    NSDictionary *native = nil;
    NSArray<NSMutableDictionary *> *storage = nil;
    NSArray<id> *acls = nil;
    LAContext *authContext = nil;
    NSString *prompt = nil;
    BOOL softwareToken = NO;
    OSStatus status = LCKeychainParseKeyOptions((__bridge id)parameters, NO, context, &native, &storage, &acls,
                                                &authContext, &prompt, &softwareToken, &reason);
    if (status != errSecSuccess) return LCKeychainKeyFailure(operation, status, reason, softwareToken, error);

    CFErrorRef nativeError = NULL;
    SecKeyRef private = SecKeyCreateRandomKey((__bridge CFDictionaryRef)native, &nativeError);
    if (!private) {
        LCKeychainLogMessage(operation, @"key", LCKeyCreationErrorStatus(nativeError), @"phase=crypto issue=generate-failed");
        if (error) *error = nativeError;
        else if (nativeError) CFRelease(nativeError);
        return NULL;
    }
    if (nativeError) CFRelease(nativeError);

    NSString *permanent = KC(kSecAttrIsPermanent);
    BOOL storePublic = [storage[1][permanent] boolValue];
    SecKeyRef public = (publicKey || storePublic) ? SecKeyCopyPublicKey(private) : NULL;
    if ((publicKey || storePublic) && !public) {
        status = errSecInternalComponent;
        reason = @"phase=crypto location=public issue=public-key-unavailable";
    } else {
        LCKeychainACLRecord *privACL = [acls[0] isKindOfClass:LCKeychainACLRecord.class] ? acls[0] : nil;
        LCKeychainACLRecord *pubACL = [acls[1] isKindOfClass:LCKeychainACLRecord.class] ? acls[1] : nil;
        LCKeychainAttachKeyMetadata(private, storage[0], privACL, authContext, prompt);
        if (public) LCKeychainAttachKeyMetadata(public, storage[1], pubACL, authContext, prompt);

        NSMutableArray<NSMutableDictionary *> *preparedAttrs = [NSMutableArray arrayWithCapacity:2];
        NSMutableArray<NSData *> *preparedPlains = [NSMutableArray arrayWithCapacity:2];
        NSMutableArray<id> *preparedACLs = [NSMutableArray arrayWithCapacity:2];
        for (NSUInteger index = 0; index < storage.count; index++) {
            if (![storage[index][permanent] boolValue]) continue;
            NSMutableDictionary *record = [storage[index] mutableCopy];
            record[KC(kSecClass)] = KC(kSecClassKey);
            NSData *plain = nil;
            status = LCKeychainPrepareKey(record, (__bridge id)(index ? public : private), NO, &plain, &reason);
            if (status != errSecSuccess) {
                reason = [NSString stringWithFormat:@"phase=store location=%@ issue=%@", index ? @"public" : @"private", reason];
                break;
            }
            [preparedAttrs addObject:record];
            [preparedPlains addObject:plain];
            [preparedACLs addObject:acls[index]];
            // Refresh attached metadata with prepared intrinsic fields (applicationLabel, keySize, etc.).
            LCKeychainAttachKeyMetadata(index ? public : private, record,
                                        [acls[index] isKindOfClass:LCKeychainACLRecord.class] ? acls[index] : nil,
                                        authContext, prompt);
        }
        if (status == errSecSuccess && preparedAttrs.count) {
            NSDictionary *keyClass = @{KC(kSecClass): KC(kSecClassKey)};
            status = LCKeychainPerform(directory, context, LCKeychainAdd, (__bridge CFDictionaryRef)keyClass,
                                       NULL, NULL, preparedAttrs, preparedPlains, preparedACLs, authContext, nil, nil, &reason);
            if (status != errSecSuccess) reason = [@"phase=store issue=" stringByAppendingString:reason ?: @"persistent-key-store-failed"];
        }
    }
    if (status != errSecSuccess) {
        if (public) CFRelease(public);
        CFRelease(private);
        return LCKeychainKeyFailure(operation, status, reason, softwareToken, error);
    }
    if (publicKey) *publicKey = public;
    else if (public) CFRelease(public);
    if (softwareToken) LCKeychainLogMessage(operation, @"key", errSecSuccess, @"token-key-generation-software-emulated");
    return private;
}

SecKeyRef LCManagedCreateRandomKey(NSURL *directory, CFDictionaryRef parameters, CFErrorRef *error) {
    return LCManagedGenerateSoftwareKey(directory, nil, @"SecKeyCreateRandomKey", parameters, NULL, error);
}

SecKeyRef LCManagedCreateRandomKeyWithContext(NSURL *directory, LCKeychainContext *context, CFDictionaryRef parameters, CFErrorRef *error) {
    return LCManagedGenerateSoftwareKey(directory, context, @"SecKeyCreateRandomKey", parameters, NULL, error);
}

OSStatus LCManagedGenerateKeyPair(NSURL *directory, CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    return LCManagedGenerateKeyPairWithContext(directory, nil, parameters, publicKey, privateKey);
}

OSStatus LCManagedGenerateKeyPairWithContext(NSURL *directory, LCKeychainContext *context, CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    if (privateKey) *privateKey = NULL;
    CFErrorRef error = NULL;
    SecKeyRef private = LCManagedGenerateSoftwareKey(directory, context, @"SecKeyGeneratePair", parameters, publicKey, &error);
    if (!private) {
        OSStatus status = LCKeyCreationErrorStatus(error);
        if (error) CFRelease(error);
        return status;
    }
    if (privateKey) *privateKey = private;
    else CFRelease(private);
    return errSecSuccess;
}

void LCManagedKeychainCheckpoint(NSURL *directory) {
    [LCKeychainSQLiteStore checkpointStoreAtDirectory:directory];
}

void LCManagedKeychainAdaptAfterRestore(NSURL *directory) {
    [LCKeychainSQLiteStore adaptBiometryDomainStateForRestoredDirectory:directory];
}
