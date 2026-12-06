import Photos
import Foundation

/// PhotoKit sends ordered chunks. The lock also covers the app cancelling before
/// requestData has returned its request ID, and file-write failures.
final class PhotoResourceTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private var request: PHAssetResourceDataRequestID?
    private var cancelled = false
    private var writeError: Error?

    func cancel() {
        lock.lock()
        cancelled = true
        let id = request
        lock.unlock()
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }
    func write(_ resource: PHAssetResource, to url: URL, options: PHAssetResourceRequestOptions) async throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    self.lock.lock()
                    guard self.writeError == nil && !self.cancelled else { self.lock.unlock(); return }
                    do { try file.write(contentsOf: data); self.lock.unlock() }
                    catch { self.writeError = error; self.lock.unlock(); self.cancel() }
                } completionHandler: { error in
                    self.lock.lock()
                    let error = self.writeError ?? (self.cancelled ? CancellationError() : error)
                    self.lock.unlock()
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
                lock.lock()
                request = id
                let stop = cancelled
                lock.unlock()
                if stop { PHAssetResourceManager.default().cancelDataRequest(id) }
            }
        } onCancel: { self.cancel() }
    }
}
