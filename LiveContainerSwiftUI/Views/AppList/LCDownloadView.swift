//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//

import SwiftUI

@MainActor
public final class DownloadHelper: ObservableObject {
    // Only the progress overlay observes byte counts. Tab and app list views
    // sharing the helper only need to update when the download starts or ends.
    final class TransferProgress: ObservableObject {
        @Published var sizes: (downloaded: Int64, total: Int64) = (0, 0)
    }
    let progress = TransferProgress()
    @Published private(set) var isDownloading = false
    private var downloadTask: URLSessionDownloadTask?
    private var delegate: DownloadDelegate?
    private var activeID: UUID?

    func download(url: URL, to destination: URL) async throws -> Bool {
        guard !isDownloading else { throw URLError(.resourceUnavailable) }
        guard !Task.isCancelled else { return false }
        let id = UUID()
        activeID = id
        progress.sizes = (0, 0)
        isDownloading = true
        defer {
            activeID = nil
            downloadTask = nil
            delegate = nil
            isDownloading = false
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = DownloadDelegate(destination: destination, continuation: continuation) { [weak progress] downloaded, total in
                    progress?.sizes = (downloaded, total)
                }
                self.delegate = delegate
                let config = URLSessionConfiguration.background(withIdentifier: "com.livecontainer.download.\(id.uuidString)")
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
                let task = session.downloadTask(with: url)
                downloadTask = task
                task.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.activeID == id { self?.cancel() }
            }
        }
    }

    func cancel() {
        downloadTask?.cancel()
        delegate?.finish(.success(false))
    }
}

struct DownloadAlert : View {
    @ObservedObject var progress: DownloadHelper.TransferProgress
    let cancelDownload: () -> Void
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        
        Color.black.opacity(0.2) // Semi-transparent grey background
            .edgesIgnoringSafeArea(.all) // Covers entire screen
        
        VStack {
            Text("lc.download.downloading".loc)
                .font(.headline)
                .padding(.top)
            
            if progress.sizes.total > 0 {
                ProgressView(value: Double(progress.sizes.downloaded), total: Double(progress.sizes.total))
                    .padding()
                Text("\(formatBytes(progress.sizes.downloaded)) / \(formatBytes(progress.sizes.total))")
                    .font(.subheadline)
                    .padding(.bottom)
            } else {
                ProgressView()
                    .padding()
                Text(formatBytes(progress.sizes.downloaded))
                    .font(.subheadline)
                    .padding(.bottom)
            }

            Button(action: cancelDownload) {
                Text("lc.common.cancel".loc)
                    .foregroundColor(.red)
                    .padding(.bottom)
            }
        }
        .frame(width: 300)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(12)
        .shadow(radius: 10)
        .padding()
    }
    
    private func formatBytes(_ bytes: Int64) -> String {
        Self.formatter.string(fromByteCount: bytes)
    }
}

public struct DownloadAlertModifier: ViewModifier {
    @ObservedObject var helper: DownloadHelper

    public func body(content: Content) -> some View {
        ZStack {
            content
            if helper.isDownloading {
                DownloadAlert(progress: helper.progress, cancelDownload: helper.cancel)
            }
        }
        .animation(.easeInOut(duration: 0.1), value: helper.isDownloading)
    }
}

// Delegate methods and cancellation run on the main queue. Each request owns its
// continuation so delayed callbacks cannot finish a subsequent download.
@MainActor
private final class DownloadDelegate: NSObject, @preconcurrency URLSessionDownloadDelegate {
    private let destination: URL
    private var continuation: CheckedContinuation<Bool, Error>?
    private let progressCallback: (Int64, Int64) -> Void
    private var lastProgressTime: TimeInterval = 0

    init(destination: URL, continuation: CheckedContinuation<Bool, Error>, progressCallback: @escaping (Int64, Int64) -> Void) {
        self.destination = destination
        self.continuation = continuation
        self.progressCallback = progressCallback
    }

    func finish(_ result: Result<Bool, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        pending.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard continuation != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastProgressTime >= 0.1 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        lastProgressTime = now
        progressCallback(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard continuation != nil else { return }
        guard let response = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        guard (200...299).contains(response.statusCode) else {
            finish(.failure(NSError(domain: "LCDownload", code: response.statusCode,
                                    userInfo: [NSLocalizedDescriptionKey: "HTTP Error: \(response.statusCode)"])))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(true))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}

extension View {
    public func downloadAlert(helper: DownloadHelper) -> some View {
        self.modifier(DownloadAlertModifier(helper: helper))
    }
}
