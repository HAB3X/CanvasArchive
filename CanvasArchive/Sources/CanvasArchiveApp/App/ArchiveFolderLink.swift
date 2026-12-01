//
//  ArchiveFolderLink.swift
//  CanvasArchiveApp
//
//  Remembers the open archive's folder from one launch to the next.
//

import Foundation

/// A plain bookmark to the archive folder: it follows the folder if it is
/// renamed or moved on the same disk.
///
/// Not a security-scoped bookmark. The app isn't sandboxed, so it needs no
/// scope, and a security-scoped bookmark only resolves for the exact code
/// signature that made it. The app is ad-hoc signed, which gives every build a
/// new signature, so after an update the old bookmark failed to resolve
/// (NSFileReadCorruptFileError, 259) and the app opened on the welcome screen
/// as if it had never seen the archive. Bookmarks saved that way still
/// resolve here, because plain resolution ignores the scope.
enum ArchiveFolderLink {

    struct Resolved: Equatable {
        let folder: URL
        /// The folder moved or the bookmark is old: save a fresh one.
        let needsRefresh: Bool
    }

    enum Problem: LocalizedError, Equatable {
        case folderGone
        case folderMissing(String)

        var errorDescription: String? {
            switch self {
            case .folderGone:
                "CanvasArchive couldn't find the archive it had open last time. It may be on a drive that isn't connected, or it was deleted. Connect the drive, or choose Open Existing Archive… to find it."
            case .folderMissing(let path):
                "The archive that was open last time is no longer at \(path). Connect the drive it's on, or choose Open Existing Archive… to find it."
            }
        }
    }

    static func make(for folder: URL) throws -> Data {
        try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func resolve(_ data: Data) throws -> Resolved {
        var stale = false
        let folder: URL
        do {
            folder = try URL(resolvingBookmarkData: data, options: [.withoutUI],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            throw Problem.folderGone
        }
        guard FileManager.default.fileExists(atPath: folder.path) else {
            throw Problem.folderMissing(folder.path)
        }
        return Resolved(folder: folder, needsRefresh: stale)
    }
}

/// Where a new archive goes when the person picks a folder for it.
enum ArchiveFolderChoice {
    static let defaultName = "Canvas Archive"

    /// `~/Documents/Canvas Archive`.
    static var suggested: URL {
        URL.documentsDirectory.appending(path: defaultName, directoryHint: .isDirectory)
    }

    /// The archive gets a folder of its own: picking Documents must not spill
    /// course folders among the person's files. A missing or empty folder is
    /// used as it is. Same rule as the Windows/Linux app.
    static func archiveFolder(for chosen: URL) -> URL {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: chosen.path) else { return chosen }
        let visible = contents.filter { !$0.hasPrefix(".") }
        return visible.isEmpty ? chosen : chosen.appending(path: defaultName, directoryHint: .isDirectory)
    }
}
