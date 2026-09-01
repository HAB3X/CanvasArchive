//
//  FilesTreeView.swift
//  CanvasArchiveApp
//
//  Drill-in folder navigation over `FileNode`. Each folder screen lists its
//  sub-folders then its files, with size and locked / hidden badges. Files with a
//  downloaded `LocalAsset` open through `AssetLinkButton`.
//
//  Folder screens also offer a sort control (Name / Date modified / Size / Kind,
//  persisted) and file-kind filter chips derived from each node's `contentType`
//  / file extension. Folders always sort first (they live in their own section).
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct FilesTreeView: View {
    let courseCanvasID: Int

    @Query private var all: [FileNode]

    private var nodes: [FileNode] {
        all.filter { $0.course?.canvasID == courseCanvasID }
    }

    var body: some View {
        FileFolderView(folderCanvasID: nil, title: "Files", nodes: nodes)
    }
}

// MARK: - File kind (filter + "Kind" sort)

enum FileKind: String, CaseIterable, Identifiable {
    case pdf, word, excel, powerpoint, image, other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pdf: "PDF"
        case .word: "Word"
        case .excel: "Excel"
        case .powerpoint: "PowerPoint"
        case .image: "Image"
        case .other: "Other"
        }
    }

    var systemImage: String {
        switch self {
        case .pdf: "doc.text"
        case .word: "doc"
        case .excel: "tablecells"
        case .powerpoint: "rectangle.on.rectangle.angled"
        case .image: "photo"
        case .other: "doc.fill"
        }
    }

    /// Canonical ordering used both for the chip row and the "Kind" sort.
    var order: Int { Self.allCases.firstIndex(of: self) ?? .max }

    static func of(_ node: FileNode) -> FileKind {
        let ext = URL(filePath: node.name).pathExtension.lowercased()
        switch ext {
        case "pdf": return .pdf
        case "doc", "docx", "rtf", "odt", "pages": return .word
        case "xls", "xlsx", "csv", "tsv", "numbers", "ods": return .excel
        case "ppt", "pptx", "key", "odp": return .powerpoint
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "svg":
            return .image
        default: break
        }
        let ct = (node.contentType ?? "").lowercased()
        if ct.contains("pdf") { return .pdf }
        if ct.contains("word") || ct.contains("msword") || ct.contains("wordprocessing") { return .word }
        if ct.contains("excel") || ct.contains("spreadsheet") || ct == "text/csv" { return .excel }
        if ct.contains("presentation") || ct.contains("powerpoint") { return .powerpoint }
        if ct.hasPrefix("image/") { return .image }
        return .other
    }
}

// MARK: - Sort

enum FileSortMode: String, CaseIterable, Identifiable {
    case name, dateModified, size, kind

    var id: String { rawValue }

    var label: String {
        switch self {
        case .name: "Name"
        case .dateModified: "Date modified"
        case .size: "Size"
        case .kind: "Kind"
        }
    }

    var systemImage: String {
        switch self {
        case .name: "textformat"
        case .dateModified: "calendar"
        case .size: "arrow.up.arrow.down"
        case .kind: "square.grid.2x2"
        }
    }
}

// MARK: - One folder level

struct FileFolderView: View {
    let folderCanvasID: Int?
    let title: String
    let nodes: [FileNode]

    @Environment(AppEnvironment.self) private var env
    @AppStorage("files.sortMode") private var sortRaw = FileSortMode.name.rawValue
    @State private var activeKinds: Set<FileKind> = []
    @State private var selectedFileID: PersistentIdentifier?

    private var sortMode: FileSortMode { FileSortMode(rawValue: sortRaw) ?? .name }

    private var allIDs: Set<Int> { Set(nodes.map(\.canvasID)) }

    private var children: [FileNode] {
        nodes.filter { node in
            if let folderCanvasID {
                return node.parentCanvasID == folderCanvasID
            }
            // Root: no parent, or a parent that isn't itself in the archive.
            return node.parentCanvasID == nil || !allIDs.contains(node.parentCanvasID!)
        }
    }

    private var folders: [FileNode] {
        let raw = children.filter(\.isFolder)
        switch sortMode {
        case .dateModified:
            return raw.sorted { ($0.canvasUpdatedAt ?? .distantPast) > ($1.canvasUpdatedAt ?? .distantPast) }
        default:
            return raw.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    /// Every file at this level, sorted but not filtered.
    private var sortedFiles: [FileNode] {
        let raw = children.filter { !$0.isFolder }
        switch sortMode {
        case .name:
            return raw.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .dateModified:
            return raw.sorted { ($0.canvasUpdatedAt ?? .distantPast) > ($1.canvasUpdatedAt ?? .distantPast) }
        case .size:
            return raw.sorted { $0.sizeBytes > $1.sizeBytes }
        case .kind:
            return raw.sorted {
                let a = FileKind.of($0), b = FileKind.of($1)
                if a != b { return a.order < b.order }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    private var availableKinds: [FileKind] {
        let present = Set(sortedFiles.map(FileKind.of))
        return FileKind.allCases.filter(present.contains)
    }

    private var visibleFiles: [FileNode] {
        guard !activeKinds.isEmpty else { return sortedFiles }
        return sortedFiles.filter { activeKinds.contains(FileKind.of($0)) }
    }

    var body: some View {
        Group {
            if children.isEmpty {
                EmptyStateView(title: "Empty Folder",
                               message: "Nothing here, or files haven't been synced.",
                               systemImage: "folder")
            } else {
                VStack(spacing: 0) {
                    if availableKinds.count > 1 {
                        kindFilterBar
                    }
                    fileList
                }
            }
        }
        .navigationTitle(title)
        .toolbar { sortMenu }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var fileList: some View {
        List(selection: $selectedFileID) {
            if !folders.isEmpty {
                Section("Folders") {
                    ForEach(folders) { folder in
                        NavigationLink {
                            FileFolderView(folderCanvasID: folder.canvasID,
                                           title: folder.name,
                                           nodes: nodes)
                        } label: {
                            FileRow(node: folder)
                        }
                    }
                }
            }
            if !visibleFiles.isEmpty {
                Section(filesSectionTitle) {
                    ForEach(visibleFiles) { file in
                        fileRow(file)
                    }
                }
            } else if !sortedFiles.isEmpty {
                Section("Files") {
                    Text("No files match the selected kinds.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        #if os(macOS)
        .onKeyPress(.space) {
            quickLookSelection() ? .handled : .ignored
        }
        #endif
    }

    @ViewBuilder private func fileRow(_ file: FileNode) -> some View {
        Group {
            if let asset = file.asset {
                AssetLinkButton(asset: asset, label: file.name)
            } else {
                FileRow(node: file)
            }
        }
        #if os(macOS)
        .tag(file.persistentModelID)
        .contextMenu {
            if canQuickLook(file) {
                Button {
                    quickLook(file)
                } label: {
                    Label("Quick Look", systemImage: "eye")
                }
            }
        }
        #endif
    }

    #if os(macOS)
    /// Local URLs for every previewable file at this level, in display order.
    private func quickLookURLs() -> [URL] {
        visibleFiles
            .compactMap { $0.asset?.relativePath }
            .compactMap { env.url(forRelativePath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func canQuickLook(_ file: FileNode) -> Bool {
        guard let rel = file.asset?.relativePath,
              let url = env.url(forRelativePath: rel) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func quickLook(_ file: FileNode) {
        guard let rel = file.asset?.relativePath,
              let url = env.url(forRelativePath: rel) else { return }
        let urls = quickLookURLs()
        FilesQuickLookController.shared.present(urls, startingAt: urls.firstIndex(of: url) ?? 0)
    }

    /// Space-bar handler: toggles Quick Look for the selected file row.
    private func quickLookSelection() -> Bool {
        guard let id = selectedFileID,
              let file = visibleFiles.first(where: { $0.persistentModelID == id }),
              let rel = file.asset?.relativePath,
              let url = env.url(forRelativePath: rel),
              FileManager.default.fileExists(atPath: url.path) else { return false }
        let urls = quickLookURLs()
        FilesQuickLookController.shared.toggle(urls, startingAt: urls.firstIndex(of: url) ?? 0)
        return true
    }
    #endif

    private var filesSectionTitle: String {
        activeKinds.isEmpty
            ? "Files"
            : "Files · \(visibleFiles.count) of \(sortedFiles.count)"
    }

    // MARK: Sort menu

    @ToolbarContentBuilder private var sortMenu: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            Menu {
                Picker("Sort By", selection: $sortRaw) {
                    ForEach(FileSortMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.systemImage).tag(mode.rawValue)
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down.circle")
            }
            .disabled(sortedFiles.isEmpty)
        }
    }

    // MARK: Kind filter chips

    private var kindFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                KindChip(label: "All",
                         systemImage: "square.grid.2x2",
                         isOn: activeKinds.isEmpty) {
                    activeKinds.removeAll()
                }
                ForEach(availableKinds) { kind in
                    KindChip(label: kind.label,
                             systemImage: kind.systemImage,
                             isOn: activeKinds.contains(kind)) {
                        if activeKinds.contains(kind) { activeKinds.remove(kind) }
                        else { activeKinds.insert(kind) }
                    }
                }
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.s)
        }
    }
}

// MARK: - Filter chip

private struct KindChip: View {
    let label: String
    let systemImage: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: systemImage)
                Text(label)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xxs)
            .foregroundStyle(isOn ? Color.white : Palette.info)
            .background(isOn ? Palette.info : Palette.info.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Row

private struct FileRow: View {
    let node: FileNode

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: node.isFolder ? "folder.fill" : "doc")
                .foregroundStyle(node.isFolder ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name).lineLimit(1)
                if !node.isFolder {
                    HStack(spacing: Spacing.xs) {
                        if node.sizeBytes > 0 {
                            Text(Format.bytes(node.sizeBytes))
                        }
                        if node.sizeBytes > 0, node.canvasUpdatedAt != nil {
                            Text("·")
                        }
                        if let modified = node.canvasUpdatedAt {
                            Text(modified.formatted(date: .abbreviated, time: .omitted))
                        }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if node.lockedForUser {
                Image(systemName: "lock.fill").font(.caption).foregroundStyle(Palette.warn)
            }
            if node.hiddenForUser {
                Image(systemName: "eye.slash").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
