//
//  ContainedPath.swift
//  OmniTAKMobile
//
//  A name that comes from a file someone else made (a zip entry, a name in a manifest) is
//  not a safe place to write. "../x" and "/x" point outside the folder the file is being
//  unpacked into. This resolves such a name under a folder, or refuses it.
//

import Foundation

enum ContainedPath {

    /// Whether a relative path names something inside the folder it is resolved under: not
    /// absolute, with no ".." step, and with at least one step that is a name (so not empty,
    /// and not "." alone, which is the folder itself). A backslash counts as a separator
    /// here, so a name written on Windows cannot hide a step.
    static func isSafe(_ relativePath: String) -> Bool {
        guard !relativePath.hasPrefix("/"),
              !relativePath.hasPrefix("\\"),
              !relativePath.contains("\0") else { return false }
        let steps = relativePath.split(omittingEmptySubsequences: true) { $0 == "/" || $0 == "\\" }
        return !steps.contains("..") && steps.contains { $0 != "." }
    }

    /// Whether a name can be used as the name of one file or folder: a single step.
    static func isSingleName(_ name: String) -> Bool {
        isSafe(name) && !name.contains("/") && !name.contains("\\")
    }

    /// `relativePath` under `folder`, or nil when it would land outside it.
    static func url(for relativePath: String, in folder: URL) -> URL? {
        guard isSafe(relativePath) else { return nil }
        let root = folder.standardizedFileURL
        let resolved = root.appendingPathComponent(relativePath).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        // `isSafe` has already refused every way out. This is the same rule asked of the
        // result, so a path that is not under the folder is never returned.
        return resolved.path.hasPrefix(prefix) ? resolved : nil
    }
}
