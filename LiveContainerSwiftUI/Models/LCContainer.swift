//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation
import Combine
import UIKit

@objc(LCContainer)
@objcMembers
public class LCContainer : NSObject, ObservableObject, Hashable {
    @Published dynamic var folderName : String
    @Published dynamic var name : String
    @Published dynamic var isShared : Bool
    
    @Published dynamic var storageBookMark: Data?
    @Published dynamic var resolvedContainerURL: URL?
    @Published dynamic var bookmarkResolved = false
    @nonobjc var bookmarkResolveContinuation: UnsafeContinuation<(), Never>? = nil
    
    @Published dynamic var isolateAppGroup : Bool

    static let availableDeviceProfiles: [String] = [
        "iPhone Duo",
        "iPhone 17 Pro Max",
        "iPhone 17 Pro",
        "iPhone 17",
        "iPhone 17 Air",
        "iPhone 16 Pro Max",
        "iPhone 16 Pro",
        "iPhone 16",
        "iPhone 16e",
        "iPhone 15 Pro Max",
        "iPhone 15 Pro",
        "iPhone 14 Pro Max",
        "iPhone 14 Pro",
        "iPhone 13 Pro Max",
        "iPhone 13 Pro"
    ]

    @Published dynamic var spoofIdentifierForVendor : Bool {
        didSet {
            if spoofIdentifierForVendor && spoofedIdentifier == nil {
                spoofedIdentifier = UUID().uuidString
            }
        }
    }
    public var spoofedIdentifier: String?
    @Published dynamic var deviceSpoofingEnabled: Bool = false {
        didSet {
            if deviceSpoofingEnabled && deviceSpoofIDFA.isEmpty {
                deviceSpoofIDFA = UUID().uuidString
            }
        }
    }
    @Published dynamic var deviceSpoofModelEnabled: Bool = false
    @Published dynamic var deviceSpoofProfile: String = "iPhone 16 Pro"
    @Published dynamic var deviceSpoofIDFA: String = ""
    @Published dynamic var deviceSpoofDeviceName: String = ""
    @Published dynamic var deviceSpoofFingerprintExtras: Bool = true
    @Published dynamic var iCloudStorageMode: String = "global"
    private var infoDict : [String:Any]?
    public var containerURL : URL {
        if let resolvedContainerURL {
            return resolvedContainerURL
        }
        
        if isShared {
            return LCPath.lcGroupDataPath.appendingPathComponent("\(folderName)")
        } else {
            return LCPath.dataPath.appendingPathComponent("\(folderName)")
        }
    }
    private var infoDictUrl : URL? {
        guard storageBookMark == nil || resolvedContainerURL != nil else { return nil }
        return containerURL.appendingPathComponent("LCContainerInfo.plist")
    }
    public var keychainGroupId : Int {
        get {
            if infoDict == nil, let infoDictUrl {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return -1
            }
            return infoDict["keychainGroupId"] as? Int ?? -1
        }
    }
    
    public var appIdentifier : String? {
        get {
            if infoDict == nil, let infoDictUrl {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return nil
            }
            return infoDict["appIdentifier"] as? String ?? nil
        }
    }
    
    init(folderName: String, name: String, isShared : Bool, isolateAppGroup: Bool = false, spoofIdentifierForVendor: Bool = true, spoofedIdentifier: String? = nil, bookmarkData: Data? = nil, resolvedContainerURL: URL? = nil) {
        self.folderName = folderName
        self.name = name
        self.isShared = isShared
        self.isolateAppGroup = isolateAppGroup
        self.spoofIdentifierForVendor = spoofIdentifierForVendor
        if let spoofedIdentifier {
            self.spoofedIdentifier = spoofedIdentifier
        } else if spoofIdentifierForVendor {
            self.spoofedIdentifier = UUID().uuidString
        }
        self.storageBookMark = bookmarkData
        self.resolvedContainerURL = resolvedContainerURL
        super.init()
    }
    
    convenience init(infoDict : [String : Any], isShared : Bool) {
        let bookmarkData : Data? = infoDict["bookmarkData"] as? Data
        
        self.init(folderName: infoDict["folderName"] as? String ?? "ERROR",
                  name: infoDict["name"] as? String ?? "ERROR",
                  isShared: isShared,
                  isolateAppGroup: false,
                  spoofIdentifierForVendor: false,
                  bookmarkData: bookmarkData,
                  resolvedContainerURL: nil
        )
        
        if let bookmarkData {
            var isStale = false
            do {
                resolvedContainerURL = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
            } catch {
                print(error.localizedDescription)
            }
            bookmarkResolved = true
        }

        // Listing apps must not recreate a missing data directory.
        guard let infoDictUrl else { return }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: infoDictUrl.path) {
                let plistInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoDictUrl), format: nil)
                if let plistInfo = plistInfo as? [String : Any] {
                    self.infoDict = plistInfo
                    applyInfoDict(plistInfo, persistMigration: true)
                }
            } else {
                // Brand new external container without LCContainerInfo.plist
                spoofedIdentifier = UUID().uuidString
                spoofIdentifierForVendor = true
            }
        } catch {
            
        }
    }
    
    private func writeInfoPlist(_ dict: [String: Any]) {
        guard let infoDictUrl else { return }
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistData = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try plistData.write(to: infoDictUrl, options: .atomic)
        } catch {
            
        }
    }
    
    private func applyInfoDict(_ plistInfo: [String: Any], persistMigration: Bool) {
        isolateAppGroup = plistInfo["isolateAppGroup"] as? Bool ?? false
        let existingIDFV = plistInfo["spoofedIdentifierForVendor"] as? String
        let hasValidIDFV = existingIDFV.flatMap(UUID.init(uuidString:)) != nil
        if hasValidIDFV {
            spoofedIdentifier = existingIDFV
            spoofIdentifierForVendor = plistInfo["spoofIdentifierForVendor"] as? Bool ?? false
        } else if let hostIDFV = UIDevice.current.identifierForVendor?.uuidString {
            spoofedIdentifier = hostIDFV
            spoofIdentifierForVendor = true
            if persistMigration {
                var migrated = plistInfo
                migrated["spoofIdentifierForVendor"] = true
                migrated["spoofedIdentifierForVendor"] = hostIDFV
                infoDict = migrated
                writeInfoPlist(migrated)
            }
        } else {
            spoofedIdentifier = nil
            spoofIdentifierForVendor = plistInfo["spoofIdentifierForVendor"] as? Bool ?? false
        }
        deviceSpoofingEnabled = plistInfo["deviceSpoofingEnabled"] as? Bool ?? false
        deviceSpoofModelEnabled = plistInfo["deviceSpoofModelEnabled"] as? Bool ?? deviceSpoofingEnabled
        if let profile = plistInfo["deviceSpoofProfile"] as? String, !profile.isEmpty {
            deviceSpoofProfile = profile
        } else {
            deviceSpoofProfile = "iPhone 16 Pro"
        }
        if let idfa = plistInfo["deviceSpoofIDFA"] as? String, !idfa.isEmpty {
            deviceSpoofIDFA = idfa
        } else if deviceSpoofingEnabled {
            deviceSpoofIDFA = UUID().uuidString
        } else {
            deviceSpoofIDFA = ""
        }
        deviceSpoofDeviceName = plistInfo["deviceSpoofDeviceName"] as? String ?? ""
        deviceSpoofFingerprintExtras = plistInfo["deviceSpoofFingerprintExtras"] as? Bool ?? true
        let mode = plistInfo["iCloudStorageMode"] as? String
        if mode == "local" || mode == "custom" || mode == "global" {
            iCloudStorageMode = mode!
        } else {
            iCloudStorageMode = "global"
        }
    }
    
    func applyLegacyHostIDFVIfNeeded() {
        let hasValidIDFV = spoofedIdentifier.flatMap(UUID.init(uuidString:)) != nil
        guard !hasValidIDFV else {
            return
        }
        if let hostIDFV = UIDevice.current.identifierForVendor?.uuidString {
            spoofedIdentifier = hostIDFV
            spoofIdentifierForVendor = true
        }
    }
    
    func toDict() -> [String : Any] {
        var ans : [String: Any] = [
            "folderName" : folderName,
            "name" : name
        ]
        if let storageBookMark {
            ans["bookmarkData"] = storageBookMark
        }
        return ans
    }
    
    func makeLCContainerInfoPlist(appIdentifier : String, keychainGroupId : Int) {
        infoDict = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : keychainGroupId,
            "isolateAppGroup" : isolateAppGroup,
            "spoofIdentifierForVendor": spoofIdentifierForVendor,
            "deviceSpoofingEnabled": deviceSpoofingEnabled,
            "deviceSpoofModelEnabled": deviceSpoofModelEnabled,
            "deviceSpoofProfile": deviceSpoofProfile,
            "deviceSpoofIDFA": deviceSpoofIDFA,
            "deviceSpoofDeviceName": deviceSpoofDeviceName,
            "deviceSpoofFingerprintExtras": deviceSpoofFingerprintExtras,
            "iCloudStorageMode": iCloudStorageMode
        ]
        if let spoofedIdentifier {
            infoDict!["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        
        if let infoDict {
            writeInfoPlist(infoDict)
        }
    }
    
    func reloadInfoPlist() {
        guard let infoDictUrl else {
            infoDict = nil
            return
        }
        infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
    }

    func loadName(migrateIDFV: Bool = true) {
        reloadInfoPlist()
        guard let infoDict else {
            return
        }
        name = infoDict["name"] as? String ?? "ERROR"
        applyInfoDict(infoDict, persistMigration: migrateIDFV)
    }
    
    static func == (lhs: LCContainer, rhs: LCContainer) -> Bool {
        return lhs === rhs
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

extension LCAppInfo {
    var containers : [LCContainer] {
        get {
            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false, spoofIdentifierForVendor: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }
            
            var upgrade = false
            // upgrade
            if let oldDataUUID = dataUUID, containerInfo == nil {
                containerInfo = [[
                    "folderName": oldDataUUID,
                    "name": oldDataUUID
                ]]
                upgrade = true
            }
            let dictArr = containerInfo as? [[String : Any]] ?? []
            return dictArr.map{ dict in
                let ans = LCContainer(infoDict: dict, isShared: isShared)
                if upgrade, FileManager.default.fileExists(atPath: ans.containerURL.path) {
                    if let hostIDFV = UIDevice.current.identifierForVendor?.uuidString {
                        ans.spoofedIdentifier = hostIDFV
                        ans.spoofIdentifierForVendor = true
                    }
                    ans.makeLCContainerInfoPlist(appIdentifier: bundleIdentifier()!, keychainGroupId: 0)
                }
                return ans
            }
        }
        set {
            containerInfo = newValue.map { container in
                return container.toDict()
            }
        }
    }

}
