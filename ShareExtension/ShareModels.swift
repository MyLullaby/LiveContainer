import Combine
import Foundation
import UniformTypeIdentifiers

final class SharePayload: ObservableObject {
    enum Kind {
        case loading
        case url(URL)
        case file(URL)
        case empty
        case failed(String)
    }

    @Published var kind: Kind = .loading

    var sharedURL: URL? {
        if case .url(let url) = kind {
            return url
        }
        return nil
    }
    
    static func load(from context: NSExtensionContext?) async throws -> SharePayload.Kind {
        guard let items = context?.inputItems as? [NSExtensionItem] else {
            return .empty
        }

        let providers = items.flatMap { $0.attachments ?? [] }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
                if let url = item as? URL {
                    return try payloadKind(for: url)
                }
                if let data = item as? Data, let string = String(data: data, encoding: .utf8), let url = URL(string: string) {
                    return try payloadKind(for: url)
                }
                if let string = item as? String, let url = URL(string: string) {
                    return try payloadKind(for: url)
                }
            }
        }
        for provider in providers {
            guard let type = provider.registeredTypeIdentifiers.first(where: {
                guard let content = UTType($0) else { return false }
                return content.conforms(to: .data)
            }) else { continue }
            let url: URL = try await withCheckedThrowingContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                    guard let url else {
                        continuation.resume(throwing: error ?? ShareExtensionError("无法读取分享文件。"))
                        return
                    }
                    do {
                        continuation.resume(returning: try Self.copyToSharedInbox(url))
                    } catch { continuation.resume(throwing: error) }
                }
            }
            return .file(url)
        }
        return .empty
    }

    private static func payloadKind(for url: URL) throws -> SharePayload.Kind {
        url.isFileURL ? .file(try copyToSharedInbox(url)) : .url(url)
    }

    private static func copyToSharedInbox(_ sourceURL: URL) throws -> URL {
        guard let root = LCSharedUtils.appGroupPath() else {
            throw ShareExtensionError("无法访问共享目录。")
        }
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Library/Caches/LCSharedFileInbox/\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = sourceURL.lastPathComponent.isEmpty ? "SharedFile" : sourceURL.lastPathComponent
        let destination = folder.appendingPathComponent(name)
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        do {
            try fm.copyItem(at: sourceURL, to: destination)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        return destination
    }
}

struct ShareContainer: Identifiable, Hashable {
    let id: String
    let folderName: String
    let name: String
    let isShared: Bool
}

struct ShareApp: Identifiable, Hashable {
    let id: String
    let relativeBundlePath: String
    let displayName: String
    let bundleIdentifier: String
    let isShared: Bool
    let isHidden: Bool
    let isLocked: Bool
    let containers: [ShareContainer]
    let iconURL: URL?
    let lastLaunched: Date?
    let installationDate: Date?
    let isBuiltInSideStore: Bool

    var primaryContainer: ShareContainer? {
        containers.first
    }
}

struct ShareExtensionError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}
