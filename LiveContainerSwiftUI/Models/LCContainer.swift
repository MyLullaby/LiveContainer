//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation
import UIKit

class LCContainer : ObservableObject, Hashable {
    @Published var folderName : String
    @Published var name : String
    @Published var isShared : Bool
    
    @Published var storageBookMark: Data?
    @Published var resolvedContainerURL: URL?
    @Published var bookmarkResolved = false
    var bookmarkResolveContinuation: UnsafeContinuation<(), Never>? = nil
    
    @Published var isolateAppGroup : Bool

    @Published var spoofIdentifierForVendor : Bool {
        didSet {
            if spoofIdentifierForVendor && spoofedIdentifier == nil {
                spoofedIdentifier = UUID().uuidString
            }
        }
    }
    public var spoofedIdentifier: String?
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
    private var infoDictUrl : URL {
        return containerURL.appendingPathComponent("LCContainerInfo.plist")
    }
    public var keychainGroupId : Int {
        get {
            if infoDict == nil {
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
            if infoDict == nil {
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

                do {
                    var isStale = false
                    let url = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)

                    self.resolvedContainerURL = url

                } catch {
                    print(error.localizedDescription)
                }

                self.bookmarkResolved = true
        }
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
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
            "spoofIdentifierForVendor": spoofIdentifierForVendor
        ]
        if let spoofedIdentifier {
            infoDict!["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        
        if let infoDict {
            writeInfoPlist(infoDict)
        }
    }
    
    func reloadInfoPlist() {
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
                if upgrade {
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
