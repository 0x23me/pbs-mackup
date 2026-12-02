import Foundation

/// Folders usually not worth backing up because they can be rebuilt or re-downloaded.
public enum Suggestions {
    /// Folder names that are excludable wherever they appear.
    public static let names: Set<String> = [
        "node_modules", "DerivedData", ".build", ".venv", "venv", "__pycache__", ".gradle", ".terraform",
        "Pods", ".next", ".nuxt", ".tox", ".direnv", ".mypy_cache", ".pytest_cache", ".ruff_cache",
    ]
}
