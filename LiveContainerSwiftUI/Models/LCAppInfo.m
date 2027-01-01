@import CommonCrypto;
@import MachO;

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "LCAppInfo.h"
#import "LCUtils.h"
#import "../../LiveContainer/LCSharedUtils.h"


@implementation LCAppInfo {
    UIColor *_decodedColor;
    UIColor *_decodedColorDark;
}

static BOOL LCIsHostLiveContainerIdentifier(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) {
        return NO;
    }
    NSString *lower = value.lowercaseString;
    if ([lower containsString:@".com.kdt.livecontainer"] || [lower hasPrefix:@"com.kdt.livecontainer"]) {
        return YES;
    }
    NSString *hostBundleID = NSBundle.mainBundle.bundleIdentifier.lowercaseString;
    if (hostBundleID.length > 0 &&
        ([lower isEqualToString:hostBundleID] || [lower hasSuffix:[@"." stringByAppendingString:hostBundleID]])) {
        return YES;
    }
    return NO;
}

static NSDictionary *LCExtractProvisioningEntitlementsAtBundlePath(NSString *bundlePath) {
    if (bundlePath.length == 0) {
        return nil;
    }
    NSString *provPath = [bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"];
    NSData *provData = [NSData dataWithContentsOfFile:provPath];
    if (provData.length == 0) {
        return nil;
    }
    NSData *startTag = [@"<plist" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *endTag = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange start = [provData rangeOfData:startTag options:0 range:NSMakeRange(0, provData.length)];
    if (start.location == NSNotFound) {
        return nil;
    }
    NSRange end = [provData rangeOfData:endTag options:0 range:NSMakeRange(start.location, provData.length - start.location)];
    if (end.location == NSNotFound) {
        return nil;
    }
    NSData *xmlData = [provData subdataWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)];
    id prov = [NSPropertyListSerialization propertyListWithData:xmlData options:0 format:nil error:nil];
    if ([prov isKindOfClass:NSDictionary.class] && [prov[@"Entitlements"] isKindOfClass:NSDictionary.class]) {
        NSDictionary *entitlements = prov[@"Entitlements"];
        return entitlements.count > 0 ? entitlements : nil;
    }
    return nil;
}

static NSDictionary *LCSanitizeOriginalEntitlements(NSDictionary *raw, NSString *guestBundleId) {
    if (![raw isKindOfClass:NSDictionary.class] || raw.count == 0) {
        return nil;
    }
    NSString *appID = [raw[@"application-identifier"] isKindOfClass:NSString.class] ? raw[@"application-identifier"] : nil;
    if (appID.length > 0) {
        if (LCIsHostLiveContainerIdentifier(appID)) {
            return nil;
        }
        if (guestBundleId.length > 0 &&
            !([appID isEqualToString:guestBundleId] || [appID hasSuffix:[@"." stringByAppendingString:guestBundleId]])) {
            return nil;
        }
    }

    NSMutableDictionary *sanitized = [raw mutableCopy];
    for (NSString *arrayKey in @[@"keychain-access-groups", @"com.apple.security.application-groups"]) {
        id value = sanitized[arrayKey];
        if (![value isKindOfClass:NSArray.class]) {
            continue;
        }
        NSMutableArray<NSString *> *filtered = [NSMutableArray array];
        for (id entry in (NSArray *)value) {
            if ([entry isKindOfClass:NSString.class] && [(NSString *)entry length] > 0 &&
                !LCIsHostLiveContainerIdentifier((NSString *)entry)) {
                [filtered addObject:entry];
            }
        }
        if (filtered.count > 0) {
            sanitized[arrayKey] = [filtered copy];
        } else {
            [sanitized removeObjectForKey:arrayKey];
        }
    }
    return sanitized.count > 0 ? [sanitized copy] : nil;
}

static BOOL LCCaptureOriginalCodeSignatureMetadata(NSString *bundlePath,
                                                   NSString *execPath,
                                                   NSString *guestBundleId,
                                                   NSMutableDictionary *targetInfo) {
    if (!targetInfo) {
        return NO;
    }
    NSDictionary<NSString *, id> *sigInfo = LCExtractMachOCodeSignatureInfo(execPath.fileSystemRepresentation);
    NSDictionary *entitlements = LCSanitizeOriginalEntitlements(sigInfo[@"entitlements"], guestBundleId);
    if (!entitlements) {
        entitlements = LCSanitizeOriginalEntitlements(LCExtractProvisioningEntitlementsAtBundlePath(bundlePath), guestBundleId);
    }

    NSString *signingID = [sigInfo[@"signingIdentifier"] isKindOfClass:NSString.class] ? sigInfo[@"signingIdentifier"] : nil;
    if (signingID.length == 0 || LCIsHostLiveContainerIdentifier(signingID)) {
        signingID = nil;
    }

    NSString *teamID = [entitlements[@"com.apple.developer.team-identifier"] isKindOfClass:NSString.class]
        ? entitlements[@"com.apple.developer.team-identifier"] : nil;
    if (teamID.length == 0) {
        NSString *appID = [entitlements[@"application-identifier"] isKindOfClass:NSString.class]
            ? entitlements[@"application-identifier"] : nil;
        NSRange dotRange = [appID rangeOfString:@"."];
        if (dotRange.location == 10) {
            teamID = [appID substringToIndex:10];
        }
    }
    if (teamID.length == 0) {
        NSString *cdTeamID = [sigInfo[@"teamID"] isKindOfClass:NSString.class] ? sigInfo[@"teamID"] : nil;
        if (cdTeamID.length > 0 && signingID.length > 0 &&
            (guestBundleId.length == 0 || [signingID isEqualToString:guestBundleId])) {
            NSString *hostTeamID = [LCSharedUtils teamIdentifier];
            if (entitlements != nil || !hostTeamID.length || ![cdTeamID isEqualToString:hostTeamID]) {
                teamID = cdTeamID;
            }
        }
    }

    BOOL updated = NO;
    if (entitlements.count > 0 && ![targetInfo[@"LCOriginalEntitlements"] isEqual:entitlements]) {
        targetInfo[@"LCOriginalEntitlements"] = entitlements;
        updated = YES;
    }
    if (teamID.length > 0 && ![targetInfo[@"LCOriginalTeamID"] isEqual:teamID]) {
        targetInfo[@"LCOriginalTeamID"] = teamID;
        updated = YES;
    }
    if (signingID.length > 0 && ![targetInfo[@"LCOriginalSigningIdentifier"] isEqual:signingID]) {
        targetInfo[@"LCOriginalSigningIdentifier"] = signingID;
        updated = YES;
    }
    return updated;
}

- (instancetype)initWithBundlePath:(NSString*)bundlePath {
    self = [super init];
    self.isShared = false;
	if(self) {
        _bundlePath = bundlePath;
        _infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        _info = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        if(!_info) {
            _info = [[NSMutableDictionary alloc] init];
        }
        if(!_infoPlist) {
            _infoPlist = [[NSMutableDictionary alloc] init];
        }
        
        // migrate old appInfo
        if(_infoPlist[@"LCPatchRevision"] && [_info count] == 0) {
            NSArray* lcAppInfoKeys = @[
                @"LCPatchRevision",
                @"LCOrignalBundleIdentifier",
                @"LCDataUUID",
                @"LCTweakFolder",
                @"LCJITLessSignID",
                @"LCSelectedLanguage",
                @"LCExpirationDate",
                @"LCTeamId",
                @"isJITNeeded",
                @"isLocked",
                @"isHidden",
                @"doUseLCBundleId",
                @"doSymlinkInbox",
                @"bypassAssertBarrierOnQueue",
                @"signer",
                @"LCOrientationLock",
                @"cachedColor",
                @"LCContainers",
                @"hideLiveContainer",
                @"jitLaunchScriptJs"
            ];
            for(NSString* key in lcAppInfoKeys) {
                _info[key] = _infoPlist[key];
                [_infoPlist removeObjectForKey:key];
            }
            [_infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
            [self save];
        }
        
        // fix bundle id and execName if crash when signing
        if (_infoPlist[@"LCBundleIdentifier"]) {
            _infoPlist[@"CFBundleExecutable"] = _infoPlist[@"LCBundleExecutable"];
            _infoPlist[@"CFBundleIdentifier"] = _infoPlist[@"LCBundleIdentifier"];
            [_infoPlist removeObjectForKey:@"LCBundleExecutable"];
            [_infoPlist removeObjectForKey:@"LCBundleIdentifier"];
            [_infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
        }

        _autoSaveDisabled = false;
        // Save these defaults with the next app update; bootstrap uses the same defaults.
        if (!_info[@"dontInjectTweakLoader"]) _info[@"dontInjectTweakLoader"] = @YES;
        if (!_info[@"dontLoadTweakLoader"]) _info[@"dontLoadTweakLoader"] = @YES;
    }
    return self;
}

- (void)setBundlePath:(NSString*)newBundlePath {
    _bundlePath = newBundlePath;
}

- (NSMutableArray<NSString *>*)urlSchemes {
    // find all url schemes
    NSMutableArray* urlSchemes = [[NSMutableArray alloc] init];
    int nowSchemeCount = 0;
    if (_infoPlist[@"CFBundleURLTypes"]) {
        NSMutableArray* urlTypes = _infoPlist[@"CFBundleURLTypes"];

        for(int i = 0; i < [urlTypes count]; ++i) {
            NSMutableDictionary* nowUrlType = [urlTypes objectAtIndex:i];
            if (!nowUrlType[@"CFBundleURLSchemes"]){
                continue;
            }
            NSMutableArray *schemes = nowUrlType[@"CFBundleURLSchemes"];
            for(int j = 0; j < [schemes count]; ++j) {
                [urlSchemes insertObject:[schemes objectAtIndex:j] atIndex:nowSchemeCount];
                ++nowSchemeCount;
            }
        }
    }
    
    return urlSchemes;
}

- (NSString*)displayName {
    if (_infoPlist[@"CFBundleDisplayName"]) {
        return _infoPlist[@"CFBundleDisplayName"];
    } else if (_infoPlist[@"CFBundleName"]) {
        return _infoPlist[@"CFBundleName"];
    } else if (_infoPlist[@"CFBundleExecutable"]) {
        return _infoPlist[@"CFBundleExecutable"];
    } else {
        return @"App Corrupted, Please Reinstall This App";
    }
}

- (NSString *)bundleVersion {
    id version = _infoPlist[@"CFBundleVersion"];
    return [version isKindOfClass:NSString.class] ? version : nil;
}

- (BOOL)hasInstallableBundle {
    // Existing damaged apps can still be listed for removal. A new installation
    // must have real metadata, not the display strings used for damaged apps.
    NSString *identifier = self.doUseLCBundleId ? _info[@"LCOrignalBundleIdentifier"] : _infoPlist[@"CFBundleIdentifier"];
    NSString *executable = _infoPlist[@"CFBundleExecutable"];
    if (![identifier isKindOfClass:NSString.class] || !identifier.length ||
        ![executable isKindOfClass:NSString.class] || !executable.length ||
        ![executable.lastPathComponent isEqualToString:executable]) return NO;
    BOOL directory = NO;
    NSString *path = [_bundlePath stringByAppendingPathComponent:executable];
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] && !directory;
}

- (NSString*)version {
    NSString* version = _infoPlist[@"CFBundleShortVersionString"];
    if (!version) {
        version = _infoPlist[@"CFBundleVersion"];
    }
    if(version) {
        return version;
    } else {
        return @"Unknown";
    }
}

- (NSString*)bundleIdentifier {
    NSString* ans = nil;
    if([self doUseLCBundleId]) {
        ans = _info[@"LCOrignalBundleIdentifier"];
    } else {
        ans = _infoPlist[@"CFBundleIdentifier"];
    }
    if(ans) {
        return ans;
    } else {
        return @"Unknown";
    }
}

- (NSString*)dataUUID {
    return _info[@"LCDataUUID"];
}

- (NSString*)tweakFolder {
    return _info[@"LCTweakFolder"];
}

- (void)setDataUUID:(NSString *)uuid {
    _info[@"LCDataUUID"] = uuid;
    [self save];
}

- (void)setTweakFolder:(NSString *)tweakFolder {
    _info[@"LCTweakFolder"] = tweakFolder;
    [self save];
}

- (NSString*)selectedLanguage {
    return _info[@"LCSelectedLanguage"];
}

- (void)setSelectedLanguage:(NSString *)selectedLanguage {
    if([selectedLanguage isEqualToString: @""]) {
        _info[@"LCSelectedLanguage"] = nil;
    } else {
        _info[@"LCSelectedLanguage"] = selectedLanguage;
    }
    
    [self save];
}

- (NSString*)bundlePath {
    return _bundlePath;
}

- (NSMutableDictionary*)info {
    return _info;
}

- (UIImage*)iconIsDarkIcon:(BOOL)isDarkIcon {
    // if icon is already loaded in memory, return it
    if(_cachedIcon && !isDarkIcon) {
        return _cachedIcon;
    } else if (_cachedIconDark && isDarkIcon) {
        return _cachedIconDark;
    }
    
    // check if icon is cached on disk
    UIImage* uiIcon;
    NSString* cachedIconPath;
    if(isDarkIcon) {
        cachedIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconDark.png"];
    } else {
        cachedIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconLight.png"];
    }
    NSURL* cachedIconUrl = [NSURL fileURLWithPath:cachedIconPath isDirectory:NO];
    
    if([NSFileManager.defaultManager fileExistsAtPath:cachedIconPath]) {
        CGImageRef imageRef = loadCGImageFromURL(cachedIconUrl);
        if(imageRef) {
            uiIcon = [UIImage imageWithCGImage:imageRef];
            CGImageRelease(imageRef);
        }
    }
    
    // generate and save icon cache to disk
    if(!uiIcon) {
        uiIcon = [UIImage generateIconForBundleURL:[NSURL fileURLWithPath:_bundlePath isDirectory:YES] style:isDarkIcon hasBorder:YES];
        if (uiIcon.CGImage) {
            saveCGImage(uiIcon.CGImage, cachedIconUrl);
        }
    }
    
    // cache icon to memory
    if(isDarkIcon) {
        _cachedIconDark = uiIcon;
    } else {
        _cachedIcon = uiIcon;
    }

    return uiIcon;

}

- (UIImage*)springBoardIconIsDarkIcon:(BOOL)isDarkIcon {
    if(_cachedSpringBoardIcon && !isDarkIcon) {
        return _cachedSpringBoardIcon;
    } else if (_cachedSpringBoardIconDark && isDarkIcon) {
        return _cachedSpringBoardIconDark;
    }
    
    UIImage* uiIcon;
    NSString* cachedIconPath;
    if(isDarkIcon) {
        cachedIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconSBDark.png"];
    } else {
        cachedIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconSBLight.png"];
    }
    NSURL* cachedIconUrl = [NSURL fileURLWithPath:cachedIconPath isDirectory:NO];
    
    if([NSFileManager.defaultManager fileExistsAtPath:cachedIconPath]) {
        CGImageRef imageRef = loadCGImageFromURL(cachedIconUrl);
        if(imageRef) {
            uiIcon = [UIImage imageWithCGImage:imageRef];
            CGImageRelease(imageRef);
        }
    }
    
    if(!uiIcon) {
        uiIcon = [UIImage generateIconForBundleURL:[NSURL fileURLWithPath:_bundlePath isDirectory:YES] style:isDarkIcon hasBorder:NO];
        if (uiIcon.CGImage) {
            saveCGImage(uiIcon.CGImage, cachedIconUrl);
        }
    }
    
    if(isDarkIcon) {
        _cachedSpringBoardIconDark = uiIcon;
    } else {
        _cachedSpringBoardIcon = uiIcon;
    }
    
    return uiIcon;
}

- (void)clearIconCache {
    NSString* lightModeIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconLight.png"];
    NSString* darkModeIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconDark.png"];
    NSString* sbLightModeIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconSBLight.png"];
    NSString* sbDarkModeIconPath = [_bundlePath stringByAppendingPathComponent:@"LCAppIconSBDark.png"];
    [NSFileManager.defaultManager removeItemAtPath:lightModeIconPath error:nil];
    [NSFileManager.defaultManager removeItemAtPath:darkModeIconPath error:nil];
    [NSFileManager.defaultManager removeItemAtPath:sbLightModeIconPath error:nil];
    [NSFileManager.defaultManager removeItemAtPath:sbDarkModeIconPath error:nil];
    _decodedColor = nil;
    _decodedColorDark = nil;
    if (_info[@"cachedColor"] || _info[@"cachedColorDark"]) {
        [_info removeObjectsForKeys:@[@"cachedColor", @"cachedColorDark"]];
        [self save];
    }
    _cachedIcon = nil;
    _cachedIconDark = nil;
    _cachedSpringBoardIcon = nil;
    _cachedSpringBoardIconDark = nil;
}

- (UIImage *)generateLiveContainerWrappedIconWithStyle:(GeneratedIconStyle)style {
    UIImage* icon = [UIImage generateIconForBundleURL:[NSURL fileURLWithPath:_bundlePath] style:style hasBorder:NO];
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"LCFrameShortcutIcons"]) {
        return icon;
    }

    UIImage *lcIcon = [UIImage imageNamed:@"AppIcon60x60@2x"];
    CGFloat iconXY = (lcIcon.size.width - 40) / 2;
    UIGraphicsBeginImageContextWithOptions(lcIcon.size, NO, 0.0);
    [lcIcon drawInRect:CGRectMake(0, 0, lcIcon.size.width, lcIcon.size.height)];
    CGRect rect = CGRectMake(iconXY, iconXY, 40, 40);
    [[UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:7] addClip];
    [icon drawInRect:rect];
    UIImage *newIcon = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return newIcon;
}

- (NSDictionary *)generateWebClipConfigWithContainerId:(NSString*)containerId iconStyle:(GeneratedIconStyle)style{
    NSString* appClipUrl;
    if(containerId) {
        appClipUrl = [NSString stringWithFormat:@"livecontainer://livecontainer-launch?bundle-name=%@&container-folder-name=%@", self.bundlePath.lastPathComponent, containerId];
    } else {
        appClipUrl = [NSString stringWithFormat:@"livecontainer://livecontainer-launch?bundle-name=%@", self.bundlePath.lastPathComponent];
    }
    
    UIImage* icon = [self generateLiveContainerWrappedIconWithStyle:style];
    
    NSDictionary *payload = @{
        @"FullScreen": @YES,
        @"Icon": UIImagePNGRepresentation(icon),
        @"IgnoreManifestScope": @YES,
        @"IsRemovable": @YES,
        @"Label": self.displayName,
        @"PayloadDescription": [NSString stringWithFormat:@"Web Clip for launching %@ (%@) in LiveContainer", self.displayName, self.bundlePath.lastPathComponent],
        @"PayloadDisplayName": self.displayName,
        @"PayloadIdentifier": self.bundleIdentifier,
        @"PayloadType": @"com.apple.webClip.managed",
        @"PayloadUUID": NSUUID.UUID.UUIDString,
        @"PayloadVersion": @(1),
        @"Precomposed": @NO,
        @"toPayloadOrganization": @"LiveContainer",
        @"URL": appClipUrl
    };
    return @{
        @"ConsentText": @{
            @"default": [NSString stringWithFormat:@"This profile installs a web clip which opens %@ (%@) in LiveContainer", self.displayName, self.bundlePath.lastPathComponent]
        },
        @"PayloadContent": @[payload],
        @"PayloadDescription": payload[@"PayloadDescription"],
        @"PayloadDisplayName": self.displayName,
        @"PayloadIdentifier": self.bundleIdentifier,
        @"PayloadOrganization": @"LiveContainer",
        @"PayloadRemovalDisallowed": @(NO),
        @"PayloadType": @"Configuration",
        @"PayloadUUID": @"345097fb-d4f7-4a34-ab90-2e3f1ad62eed",
        @"PayloadVersion": @(1),
    };
}

- (void)save {
    if(!_autoSaveDisabled) {
        [self writeAppInfoWithError:NULL];
    }
}

- (BOOL)writeAppInfoWithError:(NSError **)error {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:_info format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    return data && [data writeToFile:[_bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]
                             options:NSDataWritingAtomic error:error];
}

- (void)patchExecAndSignIfNeedWithCompletionHandler:(void(^)(bool success, NSString* errorInfo))completetionHandler progressHandler:(void(^)(NSProgress* progress))progressHandler forceSign:(BOOL)forceSign {
    [NSUserDefaults.standardUserDefaults setObject:@(YES) forKey:@"SigningInProgress"];
    NSString *appPath = self.bundlePath;

    NSMutableDictionary *info = _info;
    NSMutableDictionary *infoPlist = _infoPlist;
    if (!info) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
        completetionHandler(NO, @"Info.plist not found");
        return;
    }
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString *execPath = [NSString stringWithFormat:@"%@/%@", appPath, _infoPlist[@"CFBundleExecutable"]];
    NSString *guestBundleId = [self bundleIdentifier];
    if ([guestBundleId isEqualToString:@"Unknown"]) {
        guestBundleId = infoPlist[@"CFBundleIdentifier"];
    }
    if (LCCaptureOriginalCodeSignatureMetadata(appPath, execPath, guestBundleId, info)) {
        [self save];
    }

    // Update patch
    int currentPatchRev = 7;
    BOOL recoverRev8Sign = ([info[@"LCPatchRevision"] intValue] == 8);
    if (recoverRev8Sign) {
        forceSign = true;
    }
    bool needPatch = [info[@"LCPatchRevision"] intValue] < currentPatchRev;
    if (needPatch || forceSign) {
        // copy-delete-move to avoid EXC_BAD_ACCESS (SIGKILL - CODESIGNING)
        NSString *backupPath = [NSString stringWithFormat:@"%@/%@_LiveContainerPatchBackUp", appPath, _infoPlist[@"CFBundleExecutable"]];
        NSError *err;
        [fm copyItemAtPath:execPath toPath:backupPath error:&err];
        [fm removeItemAtPath:execPath error:&err];
        [fm moveItemAtPath:backupPath toPath:execPath error:&err];
    }
    
    bool is32bit = false;
    if (needPatch) {
        bool reserveTweakLoaderSlot = ![fm fileExistsAtPath:[appPath stringByAppendingPathComponent:@"LCPluginManifest.plist"]];
        __block bool has64bitSlice = NO;
        __block bool isEncrypted = false;
        NSMutableDictionary *originalAlignments = [info[@"LCOriginalCommonSectionAlignments"] mutableCopy] ?: [NSMutableDictionary new];
        NSString *error = LCParseMachO(execPath.UTF8String, false, ^(const char *path, struct mach_header_64 *header, int fd, void* filePtr, uint64_t size) {
            if(header->cputype == CPU_TYPE_ARM64) {
                has64bitSlice |= YES;
                int patchResult = LCPatchExecSlice(path, header, size, ![self dontInjectTweakLoader], reserveTweakLoaderSlot);
                LCPatchCommonSectionAlignment(header, self.fixCommonSectionAlignment, originalAlignments);
                if(patchResult & PATCH_EXEC_RESULT_NO_SPACE_FOR_TWEAKLOADER) {
                    info[@"LCTweakLoaderCantInject"] = @YES;
                    info[@"dontInjectTweakLoader"] = @YES;
                }
                if(patchResult & (PATCH_EXEC_RESULT_SEG_COUNT_MISMATCH | PATCH_EXEC_RESULT_MISALIGNED_LINKEDIT_STRING_POOL)) {
                    info[@"segCountMismatch"] = @YES;
                }
            } else {
                // fix #1803: to make Security's codesign happy we change all slices' file type to MH_DYLIB
                header->filetype = MH_DYLIB;
            }
            isEncrypted |= LCIsMachOEncrypted(header);
        });
        is32bit = !has64bitSlice;
        if (isEncrypted) {
            error = @"The app you tried to install is encrypted. Please provide decrypted app.";
        }
        if (error) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
            completetionHandler(NO, error);
            return;
        }
        if (originalAlignments.count > 0) {
            info[@"LCOriginalCommonSectionAlignments"] = originalAlignments;
        } else {
            [info removeObjectForKey:@"LCOriginalCommonSectionAlignments"];
        }
        self.is32bit = is32bit;
        if (!is32bit) {
            LCPatchAppBundleFixupARM64eSlice([NSURL fileURLWithPath:appPath]);
        } else {
            self.isJITNeeded = YES;
            self.classicMode = YES;
            self.spoofSDKVersion = YES;
        }
        error = [self patchGuestExtensionsReservingTweakLoaderSlot:reserveTweakLoaderSlot];
        if (error) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
            completetionHandler(NO, error);
            return;
        }
        info[@"LCPatchRevision"] = @(currentPatchRev);
        forceSign = true;
        
        [self save];
    }

    if (!LCSharedUtils.certificatePassword || self.is32bit || self.dontSign) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
        completetionHandler(YES, nil);
        return;
    }

    // check if iOS think this app's signature is valid, if so, we can skip any further signature check
    NSString* executablePath = [appPath stringByAppendingPathComponent:infoPlist[@"CFBundleExecutable"]];
    if(!forceSign) {
        bool signatureValid = checkCodeSignature(executablePath.UTF8String);
        
        if(signatureValid) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
            completetionHandler(YES, nil);
            return;
        }
    }
    
    if (!LCUtils.certificateData) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
        completetionHandler(NO, @"lc.signer.noCertificateFoundErr");
        return;
    }
    
    NSURL *appPathURL = [NSURL fileURLWithPath:appPath];
    NSProgress *progress = [LCUtils signAppBundleWithURL:appPathURL completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"SigningInProgress"];
            if (!success) {
                completetionHandler(NO, error.localizedDescription);
            } else if (!checkCodeSignature(executablePath.UTF8String)) {
                completetionHandler(NO, @"lc.signer.latestCertificateInvalidErr");
            } else {
                if (recoverRev8Sign) {
                    info[@"LCPatchRevision"] = @(currentPatchRev);
                    [self save];
                }
                completetionHandler(YES, error.localizedDescription);
            }
        });
    }];
    if (progress) {
        progressHandler(progress);
    }
}

- (NSString *)patchGuestExtensionsReservingTweakLoaderSlot:(bool)reserveTweakLoaderSlot {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *pluginsPath = [self.bundlePath stringByAppendingPathComponent:@"PlugIns"];
    NSArray *plugins = [fm contentsOfDirectoryAtPath:pluginsPath error:nil];
    for (NSString *name in plugins) {
        if (![name.pathExtension isEqualToString:@"appex"]) continue;
        NSString *bundlePath = [pluginsPath stringByAppendingPathComponent:name];
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"Info.plist"]];

        // copy remove rename
        NSString *executable = plist[@"CFBundleExecutable"];
        NSString *path = [bundlePath stringByAppendingPathComponent:executable];
        NSString *extMetaPath = [bundlePath stringByAppendingPathComponent:@"LCAppExtension.plist"];
        NSMutableDictionary *extInfo = [NSMutableDictionary dictionaryWithContentsOfFile:extMetaPath] ?: [NSMutableDictionary dictionary];
        LCCaptureOriginalCodeSignatureMetadata(bundlePath, path, plist[@"CFBundleIdentifier"], extInfo);

        NSString *temporaryPath = [path stringByAppendingString:@".lcpatch"];
        NSError *fileError = nil;
        [fm removeItemAtPath:temporaryPath error:nil];
        if (![fm copyItemAtPath:path toPath:temporaryPath error:&fileError]) return fileError.localizedDescription;
        
        __block BOOL hasARM64 = NO;
        __block BOOL encrypted = NO;
        __block BOOL mismatch = NO;
        NSString *error = LCParseMachO(temporaryPath.fileSystemRepresentation, false, ^(const char *slicePath, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
            if (header->cputype != CPU_TYPE_ARM64) return;
            hasARM64 = YES;
            encrypted |= LCIsMachOEncrypted(header);
            if (!encrypted) {
                int patchResult = LCPatchExecSlice(path.fileSystemRepresentation, header, size, false, reserveTweakLoaderSlot);
                mismatch |= (patchResult & (PATCH_EXEC_RESULT_SEG_COUNT_MISMATCH | PATCH_EXEC_RESULT_MISALIGNED_LINKEDIT_STRING_POOL)) != 0;
            }
            // fix #1803: to make Security's codesign happy we change all slices' file type to MH_DYLIB
            if (header->cputype != CPU_TYPE_ARM64) {
                header->filetype = MH_DYLIB;
            }
        });
        if (!error && (!hasARM64 || encrypted)) {
            error = [NSString stringWithFormat:@"%@ requires a decrypted arm64 executable", name];
        }
        if (!error && ![fm replaceItemAtURL:[NSURL fileURLWithPath:path] withItemAtURL:[NSURL fileURLWithPath:temporaryPath] backupItemName:nil options:0 resultingItemURL:nil error:&fileError]) {
            error = fileError.localizedDescription;
        }
        [fm removeItemAtPath:temporaryPath error:nil];
        if (error) return error;
        // Keep extension-specific loader information separate from the app's.
        extInfo[@"segCountMismatch"] = @(mismatch);
        [extInfo writeBinToFile:extMetaPath atomically:YES];
    }
    return nil;
}

- (bool)isJITNeeded {
    if(_info[@"isJITNeeded"] != nil) {
        return [_info[@"isJITNeeded"] boolValue];
    } else {
        return NO;
    }
}

- (bool)helperProcessesSupport {
    // Preserve settings saved before this feature was renamed.
    return [_info[@"helperProcessesSupport"] boolValue];
}

- (void)setHelperProcessesSupport:(bool)enabled {
    _info[@"helperProcessesSupport"] = @(enabled);
    [self save];
}
- (void)setIsJITNeeded:(bool)isJITNeeded {
    _info[@"isJITNeeded"] = [NSNumber numberWithBool:isJITNeeded];
    [self save];
    
}

- (bool)classicMode {
    return [_info[@"classicMode"] boolValue];
}

- (void)setClassicMode:(bool)classicMode {
    _info[@"classicMode"] = @(classicMode);

    if(classicMode) {
        [self defaultClassicMode];
    } else {
        _info[@"LCClassicModeCache"] = nil;
        [self save];
    }
}

- (NSUInteger)defaultClassicMode {
    if(!self.classicMode) {
        return 0;
    }

    NSInteger systemMajorVersion = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSDictionary *cache = _info[@"LCClassicModeCache"];
    NSNumber *cachedMode = cache[@"defaultClassicMode"];
    NSNumber *cachedSystemMajorVersion = cache[@"systemMajorVersion"];
    if([cachedMode isKindOfClass:NSNumber.class] &&
       [cachedSystemMajorVersion isKindOfClass:NSNumber.class] &&
       cachedSystemMajorVersion.integerValue == systemMajorVersion) {
        return cachedMode.unsignedIntegerValue;
    }

    NSNumber *mode = LCGetDefaultClassicMode([NSURL fileURLWithPath:self.bundlePath isDirectory:YES]);

    _info[@"LCClassicModeCache"] = @{
        @"defaultClassicMode": mode,
        @"systemMajorVersion": @(systemMajorVersion),
    };
    [self save];
    return mode.unsignedIntegerValue;
}

- (bool)isLocked {
    if(_info[@"isLocked"] != nil) {
        return [_info[@"isLocked"] boolValue];
    } else {
        return NO;
    }
}
- (void)setIsLocked:(bool)isLocked {
    _info[@"isLocked"] = [NSNumber numberWithBool:isLocked];
    [self save];
    
}

- (bool)isHidden {
    if(_info[@"isHidden"] != nil) {
        return [_info[@"isHidden"] boolValue];
    } else {
        return NO;
    }
}
- (void)setIsHidden:(bool)isHidden {
    _info[@"isHidden"] = [NSNumber numberWithBool:isHidden];
    [self save];
    
}

- (bool)doSymlinkInbox {
    if(_info[@"doSymlinkInbox"] != nil) {
        return [_info[@"doSymlinkInbox"] boolValue];
    } else {
        return NO;
    }
}
- (void)setDoSymlinkInbox:(bool)doSymlinkInbox {
    _info[@"doSymlinkInbox"] = [NSNumber numberWithBool:doSymlinkInbox];
    [self save];
    
}

- (bool)hideLiveContainer {
    if(_info[@"hideLiveContainer"] != nil) {
        return [_info[@"hideLiveContainer"] boolValue];
    } else {
        return YES;
    }
}
- (void)setHideLiveContainer:(bool)hideLiveContainer {
    _info[@"hideLiveContainer"] = [NSNumber numberWithBool:hideLiveContainer];
    [self save];
}

- (bool)dontInjectTweakLoader {
    if(_info[@"dontInjectTweakLoader"] != nil) {
        return [_info[@"dontInjectTweakLoader"] boolValue];
    } else {
        return YES;
    }
}
- (void)setDontInjectTweakLoader:(bool)dontInjectTweakLoader {
    if(_info[@"dontInjectTweakLoader"] != nil && self.dontInjectTweakLoader == dontInjectTweakLoader) {
        return;
    }
    
    _info[@"dontInjectTweakLoader"] = [NSNumber numberWithBool:dontInjectTweakLoader];
    // we have to update patch to achieve this
    _info[@"LCPatchRevision"] = @(-1);
    [self save];
}

- (bool)fixCommonSectionAlignment {
    return [_info[@"fixCommonSectionAlignment"] boolValue];
}

- (void)setFixCommonSectionAlignment:(bool)enabled {
    if (self.fixCommonSectionAlignment == enabled) {
        return;
    }
    _info[@"fixCommonSectionAlignment"] = @(enabled);
    _info[@"LCPatchRevision"] = @(-1);
    [self save];
}

- (bool)dontLoadTweakLoader {
    if(_info[@"dontLoadTweakLoader"] != nil) {
        return [_info[@"dontLoadTweakLoader"] boolValue];
    } else {
        return YES;
    }
}

- (bool)useLCKeychain {
    return YES;
}

- (void)setUseLCKeychain:(bool)enabled {
    _info[@"useLCKeychain"] = @YES;
    [self save];
}

- (bool)replayThreadInitialization {
    return [_info[@"replayThreadInitialization"] boolValue];
}

- (void)setReplayThreadInitialization:(bool)enabled {
    _info[@"replayThreadInitialization"] = @(enabled);
    [self save];
}

- (NSDictionary *)threadInitializationDiagnostics {
    return [NSDictionary dictionaryWithContentsOfFile:[_bundlePath stringByAppendingPathComponent:@"LCThreadInitialization.plist"]];
}

- (void)setDontLoadTweakLoader:(bool)dontLoadTweakLoader {
    _info[@"dontLoadTweakLoader"] = [NSNumber numberWithBool:dontLoadTweakLoader];
    [self save];
}

- (bool)doUseLCBundleId {
    if(_info[@"doUseLCBundleId"] != nil) {
        return [_info[@"doUseLCBundleId"] boolValue];
    } else {
        return NO;
    }
}
- (void)setDoUseLCBundleId:(bool)doUseLCBundleId {
    _info[@"doUseLCBundleId"] = [NSNumber numberWithBool:doUseLCBundleId];
    NSString *infoPath = [NSString stringWithFormat:@"%@/Info.plist", self.bundlePath];
    if(doUseLCBundleId) {
        _info[@"LCOrignalBundleIdentifier"] = _infoPlist[@"CFBundleIdentifier"];
        _infoPlist[@"CFBundleIdentifier"] = NSBundle.mainBundle.bundleIdentifier;
    } else if (_info[@"LCOrignalBundleIdentifier"]) {
        _infoPlist[@"CFBundleIdentifier"] = _info[@"LCOrignalBundleIdentifier"];
        [_info removeObjectForKey:@"LCOrignalBundleIdentifier"];
    }
    [_infoPlist writeBinToFile:infoPath atomically:YES];
    [self save];
}

- (bool)fixFilePickerNew {
    if(_info[@"fixFilePickerNew"] != nil) {
        return [_info[@"fixFilePickerNew"] boolValue];
    } else {
        return NO;
    }
}

- (void)setFixFilePickerNew:(bool)fixFilePickerNew {
    _info[@"fixFilePickerNew"] = @(fixFilePickerNew);
    [self save];
}

- (bool)fixLocalNotification {
    if(_info[@"fixLocalNotification"] != nil) {
        return [_info[@"fixLocalNotification"] boolValue];
    } else {
        return NO;
    }
}

- (void)setFixLocalNotification:(bool)fixLocalNotification {
    _info[@"fixLocalNotification"] = @(fixLocalNotification);
    [self save];
}

- (bool)fixBackgroundTaskIdentifiers {
    return [_info[@"fixBackgroundTaskIdentifiers"] boolValue];
}

- (void)setFixBackgroundTaskIdentifiers:(bool)fixBackgroundTaskIdentifiers {
    _info[@"fixBackgroundTaskIdentifiers"] = @(fixBackgroundTaskIdentifiers);
    [self save];
}

- (LCOrientationLock)orientationLock {
    return (LCOrientationLock) [((NSNumber*) _info[@"LCOrientationLock"]) intValue];
}
- (void)setOrientationLock:(LCOrientationLock)orientationLock {
    _info[@"LCOrientationLock"] = [NSNumber numberWithInt:(int) orientationLock];
    [self save];
}

- (bool)preferMinimalWindowControls {
    return [_info[@"LCPreferMinimalWindowControls"] ?: @YES boolValue];
}

- (void)setPreferMinimalWindowControls:(bool)enabled {
    _info[@"LCPreferMinimalWindowControls"] = @(enabled);
    [self save];
}

- (bool)fullscreenBackGesture {
    return [_info[@"LCFullscreenBackGesture"] boolValue];
}

- (void)setFullscreenBackGesture:(bool)enabled {
    _info[@"LCFullscreenBackGesture"] = @(enabled);
    [self save];
}

- (bool)locationPermissionRequested {
    return [NSFileManager.defaultManager fileExistsAtPath:[_bundlePath stringByAppendingPathComponent:@"LCLocationAsked"]] || self.locationPermissionDenied;
}

- (void)setLocationPermissionRequested:(bool)locationPermissionRequested {
    NSString *marker = [_bundlePath stringByAppendingPathComponent:@"LCLocationAsked"];
    if (locationPermissionRequested) {
        [NSData.data writeToFile:marker atomically:YES];
    } else {
        [NSFileManager.defaultManager removeItemAtPath:marker error:nil];
    }
}

- (bool)locationPermissionDenied {
    return [NSFileManager.defaultManager fileExistsAtPath:[_bundlePath stringByAppendingPathComponent:@"LCLocationDenied"]];
}

- (void)setLocationPermissionDenied:(bool)locationPermissionDenied {
    NSString *marker = [_bundlePath stringByAppendingPathComponent:@"LCLocationDenied"];
    if (locationPermissionDenied) {
        [NSData.data writeToFile:marker atomically:YES];
    } else {
        [NSFileManager.defaultManager removeItemAtPath:marker error:nil];
    }
}

- (MultitaskSpecified)multitaskSpecified {
    return (MultitaskSpecified)[_info[@"MultitaskSpecified"] integerValue];
}
- (void)setMultitaskSpecified:(MultitaskSpecified)multitaskSpecified {
    _info[@"MultitaskSpecified"] = [NSNumber numberWithInt:(int) multitaskSpecified];
    [self save];
}

- (UIColor *)decodeColorForKey:(NSString *)key {
    NSData *data = _info[key];
    if (!data) return nil;
    NSError *error = nil;
    UIColor *color = [NSKeyedUnarchiver unarchivedObjectOfClass:UIColor.class fromData:data error:&error];
    if (error) NSLog(@"[LC] failed to get color %@", error);
    return color;
}

- (BOOL)storeColor:(UIColor *)color forKey:(NSString *)key {
    if (color) {
        NSError *error = nil;
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:color requiringSecureCoding:YES error:&error];
        if (!data) {
            NSLog(@"[LC] failed to set color %@", error);
            return NO;
        }
        _info[key] = data;
    } else {
        [_info removeObjectForKey:key];
    }
    [self save];
    return YES;
}

- (UIColor *)cachedColor {
    if (!_decodedColor) _decodedColor = [self decodeColorForKey:@"cachedColor"];
    return _decodedColor;
}

- (void)setCachedColor:(UIColor *)color {
    if ([self storeColor:color forKey:@"cachedColor"]) _decodedColor = color;
}

- (UIColor *)cachedColorDark {
    if (!_decodedColorDark) _decodedColorDark = [self decodeColorForKey:@"cachedColorDark"];
    return _decodedColorDark;
}

- (void)setCachedColorDark:(UIColor *)color {
    if ([self storeColor:color forKey:@"cachedColorDark"]) _decodedColorDark = color;
}

- (NSArray<NSDictionary*>* )containerInfo {
    return _info[@"LCContainers"];
}

- (void)setContainerInfo:(NSArray<NSDictionary *> *)containerInfo {
    _info[@"LCContainers"] = containerInfo;
    [self save];
}

- (bool)is32bit {
    if(_info[@"is32bit"] != nil) {
        return [_info[@"is32bit"] boolValue];
    } else {
        return NO;
    }
}
- (void)setIs32bit:(bool)is32bit {
    _info[@"is32bit"] = [NSNumber numberWithBool:is32bit];
    [self save];
    
}
- (bool)is32bitEmulator {
    return [_infoPlist[@"LC32BitTranslationLayer"] boolValue];
}

- (bool)dontSign {
    if(_info[@"dontSign"] != nil) {
        return [_info[@"dontSign"] boolValue];
    } else {
        return NO;
    }
}
- (void)setDontSign:(bool)dontSign {
    _info[@"dontSign"] = [NSNumber numberWithBool:dontSign];
    [self save];
    
}

- (NSString *)jitLaunchScriptJs {
    if (self.is32bit && LCUtils.isTXMScriptRequired) {
        return LCUtils.base64EncodedUniversalJITScript;
    }
    return _info[@"jitLaunchScriptJs"];
}

- (void)setJitLaunchScriptJs:(NSString *)jitLaunchScriptJs {
    if (jitLaunchScriptJs.length > 0) {
        _info[@"jitLaunchScriptJs"] = jitLaunchScriptJs;
    } else {
        [_info removeObjectForKey:@"jitLaunchScriptJs"];
    }
    if (!_autoSaveDisabled) [self save];
}

- (NSString *)selected32BitEmulator {
    return _info[@"selected32BitEmulator"];
}

- (void)setSelected32BitEmulator:(NSString *)selected32BitEmulator {
    if (selected32BitEmulator.length > 0) {
        _info[@"selected32BitEmulator"] = selected32BitEmulator;
    } else {
        [_info removeObjectForKey:@"selected32BitEmulator"];
    }
    if (!_autoSaveDisabled) [self save];
}

- (bool)spoofSDKVersion {
    if(!_info[@"spoofSDKVersion"]) {
        return false;
    } else {
        return [_info[@"spoofSDKVersion"] unsignedIntValue] != 0;
    }
}

- (void)setSpoofSDKVersion:(bool)doSpoof {
    if(!doSpoof) {
        _info[@"spoofSDKVersion"] = 0;
    } else {
        NSString *execPath = [NSString stringWithFormat:@"%@/%@", _bundlePath, _infoPlist[@"CFBundleExecutable"]];
        __block uint32_t sdkVersion = 0;
        LCParseMachO(execPath.UTF8String, true, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t size) {
            sdkVersion = dyld_get_sdk_version((const struct mach_header *)header);
        });
        // Hardcode spoofed SDK to iOS 11 if lower, as lower causes `Error in compatibility flow` crashes
        // for 32-bit apps, eg LiveExec32 has special hooks to fix issues, might cherry pick here later if needed
        uint32_t minSDK = self.is32bit ? 0x20000 : 0xb0000;
        if ((self.is32bit || sdkVersion) && sdkVersion < minSDK) {
            sdkVersion = minSDK;
        }
        NSLog(@"[LC] sdkversion = %8x", sdkVersion);
        _info[@"spoofSDKVersion"] = [NSNumber numberWithUnsignedInt:sdkVersion];
    }
    [self save];
}

- (NSDate*)lastLaunched {
    return _info[@"lastLaunched"];
}

- (void)setLastLaunched:(NSDate*)lastLaunched {
    _info[@"lastLaunched"] = lastLaunched;
    [self save];
}

- (NSDate*)installationDate {
    return _info[@"installationDate"];
}

- (void)setInstallationDate:(NSDate*)installationDate {
    _info[@"installationDate"] = installationDate;
    [self save];
}

- (NSString*)remark {
    return _info[@"remark"];
}

- (void)setRemark:(NSString *)remark {
    if([remark isEqualToString: @""]) {
        _info[@"remark"] = nil;
    } else {
        _info[@"remark"] = remark;
    }
    [self save];
}

@end
