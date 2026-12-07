#import "LCKeychainACL.h"
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdatomic.h>

#define KC(key) ((__bridge NSString *)key)

typedef CFDataRef (*LCSecAccessControlCopyDataFn)(SecAccessControlRef);
typedef SecAccessControlRef (*LCSecAccessControlCreateFromDataFn)(CFAllocatorRef, CFDataRef, CFErrorRef *);
typedef CFTypeRef (*LCSecAccessControlGetProtectionFn)(SecAccessControlRef);
typedef CFDictionaryRef (*LCSecAccessControlGetConstraintsFn)(SecAccessControlRef);
typedef bool (*LCSecAccessControlGetRequirePasswordFn)(SecAccessControlRef);

static LCSecAccessControlCopyDataFn gSecACLCopyData = NULL;
static LCSecAccessControlCreateFromDataFn gSecACLCreateFromData = NULL;
static LCSecAccessControlGetProtectionFn gSecACLGetProtection = NULL;
static LCSecAccessControlGetConstraintsFn gSecACLGetConstraints = NULL;
static LCSecAccessControlGetRequirePasswordFn gSecACLGetRequirePassword = NULL;

static void LCResolveACLFunctions(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOLOAD);
        if (!sec) sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
        if (!sec) return;
        gSecACLCopyData = (LCSecAccessControlCopyDataFn)dlsym(sec, "SecAccessControlCopyData");
        gSecACLCreateFromData = (LCSecAccessControlCreateFromDataFn)dlsym(sec, "SecAccessControlCreateFromData");
        gSecACLGetProtection = (LCSecAccessControlGetProtectionFn)dlsym(sec, "SecAccessControlGetProtection");
        gSecACLGetConstraints = (LCSecAccessControlGetConstraintsFn)dlsym(sec, "SecAccessControlGetConstraints");
        gSecACLGetRequirePassword = (LCSecAccessControlGetRequirePasswordFn)dlsym(sec, "SecAccessControlGetRequirePassword");
    });
}

static char LCContextAppPasswordKey;
static char LCContextEvaluatedPoliciesKey;

static LCKeychainTestAuthenticatorBlock gTestAuthenticator = nil;
static NSData *gTestBiometryDomainState = nil;
static BOOL gUseTestBiometryDomainState = NO;

@implementation LCKeychainACLRecord

- (BOOL)requiresInteractiveAuth {
    return self.requireUserPresence || self.requireBiometryAny || self.requireBiometryCurrentSet || self.requireDevicePasscode;
}

- (NSDictionary *)toPolicyDictionary {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    if (self.protection) dict[@"protection"] = self.protection;
    if (self.requireUserPresence) dict[@"userPresence"] = @YES;
    if (self.requireBiometryAny) dict[@"biometryAny"] = @YES;
    if (self.requireBiometryCurrentSet) dict[@"biometryCurrentSet"] = @YES;
    if (self.requireDevicePasscode) dict[@"devicePasscode"] = @YES;
    if (self.requireApplicationPassword) dict[@"applicationPassword"] = @YES;
    if (self.requirePrivateKeyUsage) dict[@"privateKeyUsage"] = @YES;
    if (self.useOr) dict[@"useOr"] = @YES;
    if (self.biometryDomainState) dict[@"biometryDomainState"] = self.biometryDomainState;
    return dict.copy;
}

+ (nullable instancetype)fromSerializedACL:(nullable NSData *)aclData policyDictionary:(nullable NSDictionary *)policy {
    if (!aclData.length && ![policy isKindOfClass:NSDictionary.class]) return nil;
    LCKeychainACLRecord *rec = [LCKeychainACLRecord new];
    rec.serializedACL = aclData;
    if ([policy isKindOfClass:NSDictionary.class]) {
        rec.protection = [policy[@"protection"] isKindOfClass:NSString.class] ? policy[@"protection"] : nil;
        rec.requireUserPresence = [policy[@"userPresence"] boolValue];
        rec.requireBiometryAny = [policy[@"biometryAny"] boolValue];
        rec.requireBiometryCurrentSet = [policy[@"biometryCurrentSet"] boolValue];
        rec.requireDevicePasscode = [policy[@"devicePasscode"] boolValue];
        rec.requireApplicationPassword = [policy[@"applicationPassword"] boolValue];
        rec.requirePrivateKeyUsage = [policy[@"privateKeyUsage"] boolValue];
        rec.useOr = [policy[@"useOr"] boolValue];
        rec.biometryDomainState = [policy[@"biometryDomainState"] isKindOfClass:NSData.class] ? policy[@"biometryDomainState"] : nil;
    }
    return rec;
}

- (nullable SecAccessControlRef)createAccessControlRef {
    LCResolveACLFunctions();
    if (self.serializedACL.length && gSecACLCreateFromData) {
        SecAccessControlRef ref = gSecACLCreateFromData(kCFAllocatorDefault, (__bridge CFDataRef)self.serializedACL, NULL);
        if (ref) return ref;
    }
    if (!self.protection.length) return NULL;
    SecAccessControlCreateFlags flags = 0;
    if (self.requireUserPresence) flags |= kSecAccessControlUserPresence;
    if (self.requireBiometryCurrentSet) flags |= kSecAccessControlBiometryCurrentSet;
    else if (self.requireBiometryAny) flags |= kSecAccessControlBiometryAny;
    if (self.requireDevicePasscode) flags |= kSecAccessControlDevicePasscode;
    if (self.requireApplicationPassword) flags |= kSecAccessControlApplicationPassword;
    if (self.requirePrivateKeyUsage) flags |= kSecAccessControlPrivateKeyUsage;
    if (self.useOr) flags |= kSecAccessControlOr;
    return SecAccessControlCreateWithFlags(kCFAllocatorDefault, (__bridge CFTypeRef)self.protection, flags, NULL);
}

@end

static void LCInspectConstraintTree(id node, LCKeychainACLRecord *record) {
    if (![node isKindOfClass:NSDictionary.class]) return;
    NSDictionary *dict = (NSDictionary *)node;
    id cpo = dict[@"cpo"];
    if ([cpo isKindOfClass:NSString.class]) {
        if ([cpo isEqualToString:@"DeviceOwnerAuthentication"]) {
            record.requireUserPresence = YES;
        }
    }
    id cbio = dict[@"cbio"];
    if ([cbio isKindOfClass:NSDictionary.class]) {
        NSDictionary *bioDict = (NSDictionary *)cbio;
        if (bioDict[@"pbioh"] != nil) {
            record.requireBiometryCurrentSet = YES;
        } else {
            record.requireBiometryAny = YES;
        }
    }
    if ([dict[@"cup"] boolValue]) {
        record.requireDevicePasscode = YES;
    }
    if ([dict[@"prp"] boolValue]) {
        record.requireApplicationPassword = YES;
    }
    if ([dict[@"pkofn"] isKindOfClass:NSNumber.class] && [dict[@"pkofn"] integerValue] == 1) {
        record.useOr = YES;
    }
    for (NSString *key in dict) {
        if ([key isEqualToString:@"cbio"]) continue;
        id child = dict[key];
        if ([child isKindOfClass:NSDictionary.class]) {
            LCInspectConstraintTree(child, record);
        }
    }
}

@implementation LCKeychainACL

+ (void)setTestAuthenticator:(nullable LCKeychainTestAuthenticatorBlock)authenticator {
    @synchronized(self) {
        gTestAuthenticator = [authenticator copy];
    }
}

+ (void)setTestBiometryDomainState:(nullable NSData *)domainState {
    @synchronized(self) {
        gTestBiometryDomainState = [domainState copy];
        gUseTestBiometryDomainState = (domainState != nil);
    }
}

+ (nullable NSData *)currentBiometryDomainState {
    @synchronized(self) {
        if (gUseTestBiometryDomainState) return gTestBiometryDomainState;
    }
    LAContext *ctx = [LAContext new];
    NSError *error = nil;
    // canEvaluatePolicy populates domainState / evaluatedPolicyDomainState.
    [ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&error];
    if (@available(iOS 18.0, macOS 15.0, *)) {
        NSData *hash = ctx.domainState.biometry.stateHash;
        if (hash) return hash;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return ctx.evaluatedPolicyDomainState;
#pragma clang diagnostic pop
}

+ (void)setApplicationPassword:(nullable NSData *)password forContext:(LAContext *)context {
    if (!context) return;
    objc_setAssociatedObject(context, &LCContextAppPasswordKey, [password copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
}

+ (nullable NSData *)applicationPasswordForContext:(nullable LAContext *)context {
    if (!context) return nil;
    return objc_getAssociatedObject(context, &LCContextAppPasswordKey);
}

+ (nullable LCKeychainACLRecord *)recordFromAccessControl:(SecAccessControlRef)acl
                                              errorStatus:(OSStatus *)status
                                                   reason:(NSString **)reason {
    if (!acl || CFGetTypeID(acl) != SecAccessControlGetTypeID()) {
        if (status) *status = errSecParam;
        if (reason) *reason = @"invalid-access-control-type";
        return nil;
    }
    LCResolveACLFunctions();
    LCKeychainACLRecord *record = [LCKeychainACLRecord new];

    if (gSecACLCopyData) {
        NSData *data = CFBridgingRelease(gSecACLCopyData(acl));
        record.serializedACL = data;
    }
    if (gSecACLGetProtection) {
        id prot = (__bridge id)gSecACLGetProtection(acl);
        if ([prot isKindOfClass:NSString.class]) {
            record.protection = prot;
        }
    }
    if (gSecACLGetRequirePassword && gSecACLGetRequirePassword(acl)) {
        record.requireApplicationPassword = YES;
    }
    if (gSecACLGetConstraints) {
        NSDictionary *constraints = (__bridge NSDictionary *)gSecACLGetConstraints(acl);
        if ([constraints isKindOfClass:NSDictionary.class]) {
            if (constraints[@"osgn"] || constraints[@"okd"] || constraints[@"ock"]) {
                record.requirePrivateKeyUsage = YES;
            }
            if ([constraints[@"prp"] boolValue]) {
                record.requireApplicationPassword = YES;
            }
            // Inspect read/use operation constraints (od, osgn, okd, ock).
            for (NSString *opKey in @[@"od", @"osgn", @"okd", @"ock"]) {
                id opNode = constraints[opKey];
                if (opNode) LCInspectConstraintTree(opNode, record);
            }
        }
    }

    if (!record.protection.length) {
        // Fallback: probe standard accessibility values with zero flags.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray<NSString *> *known = @[
            KC(kSecAttrAccessibleWhenUnlocked),
            KC(kSecAttrAccessibleWhenUnlockedThisDeviceOnly),
            KC(kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly),
            KC(kSecAttrAccessibleAfterFirstUnlock),
            KC(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly),
            KC(kSecAttrAccessibleAlways),
            KC(kSecAttrAccessibleAlwaysThisDeviceOnly),
        ];
#pragma clang diagnostic pop
        for (NSString *prot in known) {
            SecAccessControlRef probe = SecAccessControlCreateWithFlags(NULL, (__bridge CFTypeRef)prot, 0, NULL);
            BOOL match = probe && CFEqual(acl, probe);
            if (probe) CFRelease(probe);
            if (match) {
                record.protection = prot;
                break;
            }
        }
    }

    if (!record.protection.length) {
        record.protection = KC(kSecAttrAccessibleWhenUnlocked);
    }

    if (record.requireBiometryCurrentSet) {
        record.biometryDomainState = [self currentBiometryDomainState];
    }

    if (status) *status = errSecSuccess;
    return record;
}

static OSStatus LCMapLAErrorToOSStatus(NSError *error) {
    if (!error) return errSecAuthFailed;
    if ([error.domain isEqualToString:LAErrorDomain]) {
        switch ((LAError)error.code) {
            case LAErrorUserCancel:
            case LAErrorSystemCancel:
            case LAErrorAppCancel:
                return errSecUserCanceled;
            case LAErrorNotInteractive:
            case LAErrorPasscodeNotSet:
            case LAErrorBiometryNotAvailable:
            case LAErrorBiometryNotEnrolled:
            case LAErrorBiometryLockout:
                return errSecInteractionNotAllowed;
            case LAErrorAuthenticationFailed:
            case LAErrorUserFallback:
            default:
                return errSecAuthFailed;
        }
    }
    return errSecAuthFailed;
}

static OSStatus LCEvaluateLAPolicySync(LAContext *context, LAPolicy policy, NSString *reasonText) {
    // Cache successful policy evaluation on the caller's LAContext instance so reusing a context
    // across sequential calls doesn't spam prompts.
    NSMutableSet<NSNumber *> *evaluated = objc_getAssociatedObject(context, &LCContextEvaluatedPoliciesKey);
    if ([evaluated containsObject:@(policy)]) {
        return errSecSuccess;
    }

    __block _Atomic(BOOL) finished = NO;
    __block BOOL succeeded = NO;
    __block NSError *evalError = nil;
    dispatch_semaphore_t sem = [NSThread isMainThread] ? nil : dispatch_semaphore_create(0);

    [context evaluatePolicy:policy localizedReason:reasonText reply:^(BOOL success, NSError * _Nullable error) {
        succeeded = success;
        evalError = error;
        atomic_store(&finished, YES);
        if (sem) dispatch_semaphore_signal(sem);
    }];

    if (sem) {
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    } else {
        // Pump main runloop without deadlocking UIKit/Face ID sheet presentation.
        while (!atomic_load(&finished)) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
        }
    }

    if (succeeded) {
        if (!evaluated) {
            evaluated = [NSMutableSet set];
            objc_setAssociatedObject(context, &LCContextEvaluatedPoliciesKey, evaluated, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [evaluated addObject:@(policy)];
        return errSecSuccess;
    }
    return LCMapLAErrorToOSStatus(evalError);
}

+ (OSStatus)evaluateACL:(nullable LCKeychainACLRecord *)acl
              operation:(LCKeychainACLOperationKind)opKind
                context:(nullable LAContext *)context
                 uiMode:(LCKeychainAuthUIMode)uiMode
                 prompt:(nullable NSString *)prompt
        outAppPassword:(NSData **)outAppPassword
                 reason:(NSString **)reason {
    if (outAppPassword) *outAppPassword = nil;
    if (!acl) return errSecSuccess;

    // Extract application password credential if required.
    if (acl.requireApplicationPassword) {
        NSData *appPwd = [self applicationPasswordForContext:context];
        if (!appPwd) {
            if (uiMode != LCKeychainAuthUIModeAllow || context.interactionNotAllowed) {
                if (reason) *reason = @"application-password-missing-no-ui";
                return errSecInteractionNotAllowed;
            }
            if (reason) *reason = @"application-password-missing";
            return errSecAuthFailed;
        }
        if (outAppPassword) *outAppPassword = appPwd;
    }

    // Delete does not require interactive authentication in Apple Keychain (odel = 1).
    if (opKind == LCKeychainACLOperationDelete) {
        return errSecSuccess;
    }

    // If the ACL only constrains private key usage (osgn/okd/ock), reading attributes/ref via
    // SecItemCopyMatching does NOT trigger auth — auth happens when the private key is actually used.
    if (acl.requirePrivateKeyUsage && opKind != LCKeychainACLOperationPrivateKeyUse) {
        return errSecSuccess;
    }

    if (!acl.requiresInteractiveAuth) {
        return errSecSuccess;
    }

    // Check BiometryCurrentSet invalidation before prompting.
    NSData *currentDomain = nil;
    if (acl.requireBiometryCurrentSet) {
        currentDomain = [self currentBiometryDomainState];
        if (acl.biometryDomainState.length > 0 && currentDomain != nil &&
            ![acl.biometryDomainState isEqualToData:currentDomain]) {
            if (!acl.useOr) {
                if (reason) *reason = @"biometry-current-set-invalidated";
                return errSecAuthFailed;
            }
        }
    }

    if (uiMode == LCKeychainAuthUIModeFail || uiMode == LCKeychainAuthUIModeSkip || context.interactionNotAllowed) {
        if (reason) *reason = @"auth-interaction-not-allowed";
        return errSecInteractionNotAllowed;
    }

    NSString *localizedReason = prompt.length ? prompt : (context.localizedReason.length ? context.localizedReason : @"验证身份以访问钥匙串项目");

    LCKeychainTestAuthenticatorBlock testAuth = nil;
    @synchronized(self) {
        testAuth = gTestAuthenticator;
    }
    if (testAuth) {
        OSStatus testStatus = testAuth(acl, opKind, context, localizedReason, currentDomain);
        if (testStatus != errSecSuccess && reason) *reason = @"test-auth-rejected";
        return testStatus;
    }

    LAContext *evalContext = context ?: [LAContext new];
    BOOL needsBio = acl.requireBiometryAny || acl.requireBiometryCurrentSet;
    BOOL needsPasscode = acl.requireDevicePasscode;
    BOOL needsUserPresence = acl.requireUserPresence;

    if (needsUserPresence || (needsBio && needsPasscode && acl.useOr)) {
        OSStatus st = LCEvaluateLAPolicySync(evalContext, LAPolicyDeviceOwnerAuthentication, localizedReason);
        if (st != errSecSuccess && reason) *reason = @"la-user-presence-failed";
        return st;
    }

    if (needsBio && needsPasscode && !acl.useOr) {
        // Both required (AND): evaluate biometrics, then device owner auth.
        OSStatus bioSt = LCEvaluateLAPolicySync(evalContext, LAPolicyDeviceOwnerAuthenticationWithBiometrics, localizedReason);
        if (bioSt != errSecSuccess) {
            if (reason) *reason = @"la-biometry-failed";
            return bioSt;
        }
        OSStatus passSt = LCEvaluateLAPolicySync(evalContext, LAPolicyDeviceOwnerAuthentication, localizedReason);
        if (passSt != errSecSuccess && reason) *reason = @"la-passcode-failed";
        return passSt;
    }

    if (needsBio) {
        OSStatus bioSt = LCEvaluateLAPolicySync(evalContext, LAPolicyDeviceOwnerAuthenticationWithBiometrics, localizedReason);
        if (bioSt != errSecSuccess && reason) *reason = @"la-biometry-failed";
        return bioSt;
    }

    if (needsPasscode) {
        OSStatus passSt = LCEvaluateLAPolicySync(evalContext, LAPolicyDeviceOwnerAuthentication, localizedReason);
        if (passSt != errSecSuccess && reason) *reason = @"la-passcode-failed";
        return passSt;
    }

    return errSecSuccess;
}

#pragma mark - Lightweight X.509 DER Validity Parser (iOS 15+ fallback)

static BOOL LCASN1ReadTLV(const uint8_t *buf, NSUInteger len, NSUInteger *offset,
                          uint8_t *outTag, const uint8_t **outVal, NSUInteger *outValLen) {
    if (*offset >= len) return NO;
    uint8_t tag = buf[(*offset)++];
    if (*offset >= len) return NO;
    uint8_t lenByte = buf[(*offset)++];
    NSUInteger valLen = 0;
    if ((lenByte & 0x80) == 0) {
        valLen = lenByte;
    } else {
        NSUInteger numBytes = lenByte & 0x7F;
        if (numBytes == 0 || numBytes > 4 || *offset + numBytes > len) return NO;
        for (NSUInteger i = 0; i < numBytes; i++) {
            valLen = (valLen << 8) | buf[(*offset)++];
        }
    }
    if (*offset + valLen > len) return NO;
    if (outTag) *outTag = tag;
    if (outVal) *outVal = buf + *offset;
    if (outValLen) *outValLen = valLen;
    *offset += valLen;
    return YES;
}

static NSDate *LCASN1ParseTime(uint8_t tag, const uint8_t *val, NSUInteger len) {
    if (tag != 0x17 && tag != 0x18) return nil; // UTCTime (0x17) or GeneralizedTime (0x18)
    NSString *str = [[NSString alloc] initWithBytes:val length:len encoding:NSASCIIStringEncoding];
    if (!str.length) return nil;
    static NSDateFormatter *utcFmt;
    static NSDateFormatter *genFmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSLocale *posix = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        NSTimeZone *gmt = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
        utcFmt = [NSDateFormatter new];
        utcFmt.locale = posix;
        utcFmt.timeZone = gmt;
        utcFmt.dateFormat = @"yyMMddHHmmss'Z'";
        genFmt = [NSDateFormatter new];
        genFmt.locale = posix;
        genFmt.timeZone = gmt;
        genFmt.dateFormat = @"yyyyMMddHHmmss'Z'";
    });
    @synchronized(utcFmt) {
        return tag == 0x17 ? [utcFmt dateFromString:str] : [genFmt dateFromString:str];
    }
}

+ (BOOL)certificateDER:(NSData *)der isValidOnDate:(NSDate *)date {
    if (!der.length || !date) return NO;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
        if (!cert) return NO;
        NSDate *start = CFBridgingRelease(SecCertificateCopyNotValidBeforeDate(cert));
        NSDate *end = CFBridgingRelease(SecCertificateCopyNotValidAfterDate(cert));
        CFRelease(cert);
        if (start && end) {
            return [start compare:date] != NSOrderedDescending && [end compare:date] != NSOrderedAscending;
        }
    }
    // Parse Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { [0] version OPTIONAL, serialNumber, signature, issuer, validity, ... } }
    const uint8_t *bytes = der.bytes;
    NSUInteger offset = 0;
    uint8_t tag = 0;
    const uint8_t *certVal = NULL;
    NSUInteger certLen = 0;
    if (!LCASN1ReadTLV(bytes, der.length, &offset, &tag, &certVal, &certLen) || tag != 0x30) return NO;

    NSUInteger innerOff = 0;
    const uint8_t *tbsVal = NULL;
    NSUInteger tbsLen = 0;
    if (!LCASN1ReadTLV(certVal, certLen, &innerOff, &tag, &tbsVal, &tbsLen) || tag != 0x30) return NO;

    NSUInteger tbsOff = 0;
    const uint8_t *fieldVal = NULL;
    NSUInteger fieldLen = 0;
    // Field 0: optional explicit [0] version (tag 0xA0)
    if (!LCASN1ReadTLV(tbsVal, tbsLen, &tbsOff, &tag, &fieldVal, &fieldLen)) return NO;
    if (tag == 0xA0) {
        // Consume serialNumber
        if (!LCASN1ReadTLV(tbsVal, tbsLen, &tbsOff, &tag, &fieldVal, &fieldLen)) return NO;
    }
    // Consume signature AlgorithmIdentifier & issuer Name
    if (!LCASN1ReadTLV(tbsVal, tbsLen, &tbsOff, &tag, &fieldVal, &fieldLen)) return NO;
    if (!LCASN1ReadTLV(tbsVal, tbsLen, &tbsOff, &tag, &fieldVal, &fieldLen)) return NO;
    // Now read validity SEQUENCE
    if (!LCASN1ReadTLV(tbsVal, tbsLen, &tbsOff, &tag, &fieldVal, &fieldLen) || tag != 0x30) return NO;

    NSUInteger valOff = 0;
    uint8_t t1 = 0, t2 = 0;
    const uint8_t *v1 = NULL, *v2 = NULL;
    NSUInteger l1 = 0, l2 = 0;
    if (!LCASN1ReadTLV(fieldVal, fieldLen, &valOff, &t1, &v1, &l1)) return NO;
    if (!LCASN1ReadTLV(fieldVal, fieldLen, &valOff, &t2, &v2, &l2)) return NO;

    NSDate *notBefore = LCASN1ParseTime(t1, v1, l1);
    NSDate *notAfter = LCASN1ParseTime(t2, v2, l2);
    if (!notBefore || !notAfter) return NO;
    return [notBefore compare:date] != NSOrderedDescending && [notAfter compare:date] != NSOrderedAscending;
}

@end
