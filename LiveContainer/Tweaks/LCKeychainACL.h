#import <Foundation/Foundation.h>
#import <Security/Security.h>
@import LocalAuthentication;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LCKeychainAuthUIMode) {
    LCKeychainAuthUIModeAllow = 0,
    LCKeychainAuthUIModeFail = 1,
    LCKeychainAuthUIModeSkip = 2,
};

typedef NS_ENUM(NSInteger, LCKeychainACLOperationKind) {
    LCKeychainACLOperationRead = 0,
    LCKeychainACLOperationUpdate = 1,
    LCKeychainACLOperationDelete = 2,
    LCKeychainACLOperationPrivateKeyUse = 3,
};

/// Parsed representation of a SecAccessControlRef suitable for persistence and software evaluation.
@interface LCKeychainACLRecord : NSObject
@property(nonatomic, copy) NSData *serializedACL;
@property(nonatomic, copy) NSString *protection;
@property(nonatomic) BOOL requireUserPresence;
@property(nonatomic) BOOL requireBiometryAny;
@property(nonatomic) BOOL requireBiometryCurrentSet;
@property(nonatomic) BOOL requireDevicePasscode;
@property(nonatomic) BOOL requireApplicationPassword;
@property(nonatomic) BOOL requirePrivateKeyUsage;
@property(nonatomic) BOOL useOr;
@property(nonatomic, copy, nullable) NSData *biometryDomainState;

@property(nonatomic, readonly) BOOL requiresInteractiveAuth;

- (NSDictionary *)toPolicyDictionary;
+ (nullable instancetype)fromSerializedACL:(nullable NSData *)aclData policyDictionary:(nullable NSDictionary *)policy;

/// Reconstructs a real SecAccessControlRef (caller must CFRelease).
- (nullable SecAccessControlRef)createAccessControlRef CF_RETURNS_RETAINED;
@end

/// Optional test hook allowing deterministic authentication testing without system UI prompts.
/// Return errSecSuccess to authorize, or an OSStatus error (e.g. errSecUserCanceled, errSecAuthFailed).
typedef OSStatus (^LCKeychainTestAuthenticatorBlock)(LCKeychainACLRecord *acl,
                                                     LCKeychainACLOperationKind opKind,
                                                     LAContext *_Nullable context,
                                                     NSString *_Nullable prompt,
                                                     NSData *_Nullable currentDomainState);

@interface LCKeychainACL : NSObject

/// Parse and snapshot a SecAccessControlRef into a storable LCKeychainACLRecord.
+ (nullable LCKeychainACLRecord *)recordFromAccessControl:(SecAccessControlRef)acl
                                              errorStatus:(OSStatus *_Nullable)status
                                                   reason:(NSString *_Nullable *_Nullable)reason;

/// Snapshot current biometry policy domain state via LAContext (or test override).
+ (nullable NSData *)currentBiometryDomainState;

/// Associate / retrieve ApplicationPassword credential on an LAContext instance.
+ (void)setApplicationPassword:(nullable NSData *)password forContext:(LAContext *)context;
+ (nullable NSData *)applicationPasswordForContext:(nullable LAContext *)context;

/// Evaluate an ACL policy for the requested operation.
/// Extracts any applicationPassword from `context` into `*outAppPassword`.
+ (OSStatus)evaluateACL:(nullable LCKeychainACLRecord *)acl
              operation:(LCKeychainACLOperationKind)opKind
                context:(nullable LAContext *)context
                 uiMode:(LCKeychainAuthUIMode)uiMode
                 prompt:(nullable NSString *)prompt
        outAppPassword:(NSData *_Nullable *_Nullable)outAppPassword
                 reason:(NSString *_Nullable *_Nullable)reason;

/// Test hooks (nil restores real LocalAuthentication behavior).
+ (void)setTestAuthenticator:(nullable LCKeychainTestAuthenticatorBlock)authenticator;
+ (void)setTestBiometryDomainState:(nullable NSData *)domainState;

/// Lightweight X.509 DER Validity checker (works on iOS 15+ without requiring iOS 18 APIs).
+ (BOOL)certificateDER:(NSData *)der isValidOnDate:(NSDate *)date;

@end

NS_ASSUME_NONNULL_END
