import CoreServices
import Foundation

/// Debounced FSEvents watcher for a repository's git directory.
/// It only reports that "something relevant moved"; the caller decides whether anything really changed.
final class GitDirectoryWatcher {
    private let directories: [String]
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "app.gittwig.git-directory-watcher", qos: .utility)
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?

    init(directories: [String], debounce: TimeInterval = 0.6, onChange: @escaping @Sendable () -> Void) {
        self.directories = directories
        self.debounce = debounce
        self.onChange = onChange
    }

    deinit { stop() }

    func start() {
        guard stream == nil, !directories.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<GitDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = (unsafeBitCast(eventPaths, to: NSArray.self) as? [String]) ?? []
            watcher.handle(paths)
        }
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, directories as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, FSEventStreamCreateFlags(flags)
        ) else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        // Let an in-flight callback finish before the owner releases us.
        queue.sync { pending?.cancel(); pending = nil }
    }

    private func handle(_ paths: [String]) {
        let relevant = paths.contains { path in
            guard let directory = directories.first(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
                return Self.isRelevant(relativePath: path)
            }
            return Self.isRelevant(relativePath: String(path.dropFirst(directory.count).drop(while: { $0 == "/" })))
        }
        guard relevant else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [onChange] in onChange() }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    /// HEAD, index, refs and config matter; object storage, logs and lock files are noise.
    static func isRelevant(relativePath: String) -> Bool {
        if relativePath.isEmpty { return true }
        if relativePath.hasSuffix(".lock") { return false }
        let first = relativePath.split(separator: "/").first.map(String.init) ?? relativePath
        return !["objects", "logs", "hooks", "lfs", "gc.log", "gc.pid"].contains(first)
    }
}
