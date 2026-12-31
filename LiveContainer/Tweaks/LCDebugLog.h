#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface LCDebugLog : NSObject
+ (BOOL)isEnabled;
+ (BOOL)setLoggingEnabled:(BOOL)enabled;
+ (NSString *)readLogs;
+ (NSString *)readLogsWithMaxBytes:(NSUInteger)maxBytes;
+ (BOOL)clearLogs;
+ (NSString *)readKeychainLogs;
+ (BOOL)clearKeychainLogs;
+ (NSString *)readCloudKitLogs;
+ (BOOL)clearCloudKitLogs;
+ (unsigned long long)logFileSize;
+ (unsigned long long)maxLogFileSize;
+ (nullable NSURL *)logFileURL;
+ (void)configureICloudSyncRootURL:(nullable NSURL *)rootURL;
+ (void)refreshICloudSyncFromHostDefaults;
+ (BOOL)syncToICloudNow:(NSError * _Nullable * _Nullable)error;
+ (nullable NSString *)iCloudSyncTargetDescription;
+ (nullable NSDate *)lastICloudSyncDate;
+ (nullable NSString *)lastICloudSyncError;
+ (void)recordMessage:(NSString *)message category:(NSString *)category NS_SWIFT_NAME(record(_:category:));
+ (void)flushLaunchLogs;
@end

void LCDebugLogMessage(NSString *category, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
// Finite, informational startup events only. Errors and crash diagnostics stay synchronous.
void LCLaunchLog(NSString *category, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
void LCKeychainLogMessage(NSString *operation, NSString *itemClass, int status, NSString *reason);
void LCCloudKitLogMessage(NSString *api, NSString * _Nullable detail);
#define LCDebugLog(category, ...) LCDebugLogMessage(category, __VA_ARGS__)
NS_ASSUME_NONNULL_END
