import Foundation
import Testing
@testable import CanvasArchiveApp

@Suite("Remembering the archive folder between launches")
struct ArchiveFolderLinkTests {

    private func makeFolder(_ name: String) throws -> URL {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "ArchiveFolderLinkTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = parent.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("A saved link finds the folder again")
    func roundTrip() throws {
        let folder = try makeFolder("UNI")
        let resolved = try ArchiveFolderLink.resolve(try ArchiveFolderLink.make(for: folder))
        #expect(resolved.folder.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
    }

    @Test("The link follows a renamed folder")
    func followsRename() throws {
        let folder = try makeFolder("UNI")
        let link = try ArchiveFolderLink.make(for: folder)
        let renamed = folder.deletingLastPathComponent().appending(path: "UNI 2026", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: folder, to: renamed)
        let resolved = try ArchiveFolderLink.resolve(link)
        #expect(resolved.folder.lastPathComponent == "UNI 2026")
    }

    @Test("A deleted folder is reported, not silently ignored")
    func deletedFolder() throws {
        let folder = try makeFolder("UNI")
        let link = try ArchiveFolderLink.make(for: folder)
        try FileManager.default.removeItem(at: folder)
        #expect(throws: (any Error).self) { try ArchiveFolderLink.resolve(link) }
    }

    @Test("Links saved by older builds as security-scoped bookmarks still resolve")
    func legacyScopedBookmark() throws {
        let folder = try makeFolder("UNI")
        let legacy = try folder.bookmarkData(options: [.withSecurityScope],
                                             includingResourceValuesForKeys: nil, relativeTo: nil)
        let resolved = try ArchiveFolderLink.resolve(legacy)
        #expect(resolved.folder.lastPathComponent == "UNI")
    }

    @Test("Garbage is reported as a missing archive")
    func garbage() {
        #expect(throws: ArchiveFolderLink.Problem.folderGone) { try ArchiveFolderLink.resolve(Data("x".utf8)) }
    }
}

@Suite("Choosing where a new archive goes")
struct ArchiveFolderChoiceTests {

    @Test("A folder with other files gets an archive folder inside it; an empty or new one is used as is")
    func ownFolder() throws {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "ArchiveFolderChoiceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let documents = parent.appending(path: "Documents", directoryHint: .isDirectory)
        let empty = parent.appending(path: "Empty", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: documents.appending(path: "essay.docx"))
        try Data().write(to: empty.appending(path: ".DS_Store"))

        #expect(ArchiveFolderChoice.archiveFolder(for: documents).lastPathComponent == "Canvas Archive")
        #expect(ArchiveFolderChoice.archiveFolder(for: empty) == empty)
        let new = parent.appending(path: "New", directoryHint: .isDirectory)
        #expect(ArchiveFolderChoice.archiveFolder(for: new) == new)
    }
}
