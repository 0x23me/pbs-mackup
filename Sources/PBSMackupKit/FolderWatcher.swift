import Foundation

/// Calls back when an entry in a folder is created, replaced, renamed or removed, to avoid
/// polling. The app watches the support folder (config) and `Paths.guardedSupport` (state and
/// pause files). Not recursive. In-place writes aren't reported; atomic replaces are.
///
/// The folder may not exist yet or may be deleted and recreated; meanwhile the nearest existing
/// ancestor is watched. Stops on deinit.
///
/// Sendable by hand: `init` touches the state only until it resumes the source, and after that
/// only what runs on `queue` does.
public final class FolderWatcher: @unchecked Sendable {
    private let folder: URL
    private let queue: DispatchQueue
    private let changed: () -> Void
    private var source: DispatchSourceFileSystemObject?
    /// False while an ancestor is watched instead of the folder.
    private var found = false
    private var reporting = false

    /// `changed` is called on `queue`, which must be serial.
    public init(_ folder: URL, queue: DispatchQueue = .main, changed: @escaping () -> Void) {
        self.folder = folder
        self.queue = queue
        self.changed = changed
        watch()
    }

    deinit { source?.cancel() }

    /// Watches the folder, or its nearest existing ancestor.
    private func watch() {
        source?.cancel()
        source = nil
        found = false
        var path = folder.path
        var file = open(path, O_EVTONLY)
        while file < 0, path.count > 1 {
            path = (path as NSString).deletingLastPathComponent
            file = open(path, O_EVTONLY)
        }
        guard file >= 0 else { return }
        let found = path == folder.path
        self.found = found
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in self?.event() }
        source.setCancelHandler { close(file) }
        self.source = source
        source.resume()
        // Catch the folder being created between the open() above and resume().
        if !found {
            let now = open(folder.path, O_EVTONLY)
            if now >= 0 {
                close(now)
                queue.async { [weak self] in self?.event() }
            }
        }
    }

    private func event() {
        guard let source else { return }
        let before = found
        // Folder appeared, or was removed/renamed: re-resolve what to watch.
        if !found || !source.data.isDisjoint(with: [.delete, .rename]) { watch() }
        if before || found { report() }
    }

    /// Debounces by 0.1 s: an atomic write fires twice (temp file created, then renamed).
    private func report() {
        guard !reporting else { return }
        reporting = true
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            reporting = false
            changed()
        }
    }
}
