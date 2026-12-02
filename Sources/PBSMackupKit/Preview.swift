import Foundation

extension Paths {
    /// Deletes files opened from a backup for viewing. They are plaintext copies of encrypted
    /// data, so this runs when the Backups window closes, at quit, and at launch (in case quit
    /// didn't get to it).
    public static func emptyPreview() { removeRestored(preview) }

    /// Copies `file` into its own folder in `preview` so another app can open it; cleaned up by
    /// `emptyPreview`. Used for logs: their folder is privacy-protected, so opening one there in
    /// Console or an editor triggers a TCC prompt or grants that app access for good. Copies the
    /// file only, never follows a symlink.
    public static func copyToLookAt(_ file: URL) throws -> URL {
        guard let data = readRegularFile(file) else { throw Failure(description: "\(file.path) cannot be read.") }
        let copy = preview.appendingPathComponent(UUID().uuidString).appendingPathComponent(file.lastPathComponent)
        try writePrivately(data, to: copy)
        return copy
    }
}
