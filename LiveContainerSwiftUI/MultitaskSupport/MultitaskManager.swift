//
//  MultitaskManager.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

enum MultitaskMode : Int {
    case virtualWindow = 0
    case nativeWindow = 1
}

@objc class MultitaskManager : NSObject {
    static private let lock = NSLock()
    static private var usingMultitaskContainers : [String] = []
    
    @objc class func registerMultitaskContainer(container: String) {
        lock.lock()
        defer { lock.unlock() }
        if !usingMultitaskContainers.contains(container) {
            usingMultitaskContainers.append(container)
        }
    }
    
    @objc class func unregisterMultitaskContainer(container: String) {
        lock.lock()
        defer { lock.unlock() }
        usingMultitaskContainers.removeAll(where: { c in
            return c == container
        })
    }
    
    @objc class func isUsing(container: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return usingMultitaskContainers.contains { c in
            return c == container
        }
    }
    
    @objc class func isMultitasking() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !usingMultitaskContainers.isEmpty
    }

    @MainActor class func stopAllForStandaloneLaunch() async throws {
        guard #available(iOS 16.0, *) else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var requested = Set<String>()
        while true {
            let containers = lock.withLock { usingMultitaskContainers }
            for container in containers where !requested.contains(container) {
                if AppSceneViewController.stopForMaintenance(container: container) {
                    requested.insert(container)
                }
            }
            if containers.isEmpty && requested.allSatisfy({
                LCSharedUtils.getContainerUsingLCScheme(withFolderName: $0) == nil
            }) {
                return
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw "未能关闭当前 LC 的多任务应用，未启动分享目标。"
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
    }
}
