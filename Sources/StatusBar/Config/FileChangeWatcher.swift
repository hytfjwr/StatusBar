import Foundation
import OSLog

private let logger = Logger(subsystem: "com.statusbar", category: "FileChangeWatcher")

// MARK: - FileChangeWatcher

/// Reports changes to a single file, however they are made.
///
/// Watching the directory alone misses writes into the existing file, and watching the file alone
/// loses it once another file is renamed over it. So both are watched, and the file watch moves
/// to the new file whenever the path starts pointing to a different one.
@MainActor
final class FileChangeWatcher {
    /// Identifies one version of the file's contents without reading them.
    private struct Version: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }

        func isSameFile(as other: Self) -> Bool {
            device == other.device && inode == other.inode
        }
    }

    private let fileURL: URL
    private let debounce: Duration
    private let onChange: @MainActor () -> Void

    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    /// The version of the file when `fileSource` was opened; tells which file it is watching.
    private var watchedVersion: Version?
    private var checkTask: Task<Void, Never>?

    /// The version already handled. Only a different one is reported.
    private var seenVersion: Version?

    init(fileURL: URL, debounce: Duration = .milliseconds(200), onChange: @escaping @MainActor () -> Void) {
        self.fileURL = fileURL
        self.debounce = debounce
        self.onChange = onChange
    }

    /// Treat what is on disk now as already handled. Call right before reading the file,
    /// and right after writing it, so that our own writes are not reported.
    func markCurrentVersionSeen() {
        seenVersion = currentVersion()
    }

    func start() {
        guard directorySource == nil else {
            return
        }
        let directoryPath = fileURL.deletingLastPathComponent().path
        let fd = open(directoryPath, O_EVTONLY)
        guard fd >= 0 else {
            logger.warning("Failed to open \(directoryPath) for watching")
            return
        }
        directorySource = makeSource(fileDescriptor: fd, eventMask: .write)
        watchCurrentFile()
    }

    func stop() {
        directorySource?.cancel()
        directorySource = nil
        stopWatchingFile()
        checkTask?.cancel()
        checkTask = nil
    }

    // MARK: - Private

    private func currentVersion() -> Version? {
        var info = stat()
        // stat (not lstat), so that a symlinked file is compared by its target.
        guard stat(fileURL.path, &info) == 0 else {
            return nil
        }
        return Version(info)
    }

    /// Point `fileSource` at the file now at `fileURL`, unless it is already watching that one.
    private func watchCurrentFile() {
        if let watchedVersion, let current = currentVersion(), watchedVersion.isSameFile(as: current) {
            return
        }
        stopWatchingFile()

        let fd = open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else {
            return // Missing for now. The directory watch reports when it is back.
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return
        }
        watchedVersion = Version(info)
        fileSource = makeSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename])
    }

    private func stopWatchingFile() {
        fileSource?.cancel()
        fileSource = nil
        watchedVersion = nil
    }

    private func makeSource(
        fileDescriptor: Int32,
        eventMask: DispatchSource.FileSystemEvent
    ) -> DispatchSourceFileSystemObject {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: eventMask,
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.scheduleCheck()
            }
        }
        // Catch changes made before the source started delivering events.
        source.setRegistrationHandler { [weak self] in
            Task { @MainActor in
                self?.scheduleCheck()
            }
        }
        source.setCancelHandler {
            close(fileDescriptor)
        }
        source.resume()
        return source
    }

    private func scheduleCheck() {
        checkTask?.cancel()
        checkTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else {
                return
            }
            self?.check()
        }
    }

    private func check() {
        watchCurrentFile()
        guard let version = currentVersion(), version != seenVersion else {
            return
        }
        // `command > file` empties the file before the command has output anything.
        // The write that follows is reported.
        guard version.size > 0 else {
            return
        }
        seenVersion = version
        onChange()
    }
}
