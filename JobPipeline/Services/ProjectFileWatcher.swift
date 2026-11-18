import Darwin
import Foundation

/// Watches the `data` directory rather than either JSONL file. Watching the
/// directory keeps the observation alive when an external tool atomically
/// replaces one of the JSONL files with `rename` / `replaceItemAt`.
nonisolated final class ProjectFileWatcher {
    typealias EventHandler = (DispatchSource.FileSystemEvent) -> Void

    private let dataDirectoryURL: URL
    private let queue = DispatchQueue(label: "com.example.JobPipeline.file-watcher")
    private let onEvent: EventHandler
    private var source: DispatchSourceFileSystemObject?

    init(dataDirectoryURL: URL, onEvent: @escaping EventHandler) {
        self.dataDirectoryURL = dataDirectoryURL
        self.onEvent = onEvent
    }

    func start() -> Bool {
        stop()

        let descriptor = open(dataDirectoryURL.path(percentEncoded: false), O_EVTONLY)
        guard descriptor >= 0 else { return false }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.onEvent(source.data)
        }
        source.setCancelHandler {
            close(descriptor)
        }
        self.source = source
        source.resume()
        return true
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    deinit {
        stop()
    }
}
