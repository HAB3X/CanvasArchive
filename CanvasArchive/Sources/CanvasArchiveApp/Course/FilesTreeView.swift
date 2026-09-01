//
//  FilesTreeView.swift
//  CanvasArchiveApp
//
//  Drill-in folder navigation over `FileNode`. Each folder screen lists its
//  sub-folders then its files, with size and locked / hidden badges. Files with a
//  downloaded `LocalAsset` open through `AssetLinkButton`.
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

// MARK: - One folder level

struct FileFolderView: View {
    let folderCanvasID: Int?
    let title: String
    let nodes: [FileNode]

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
        children.filter(\.isFolder).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var files: [FileNode] {
        children.filter { !$0.isFolder }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Group {
            if children.isEmpty {
                EmptyStateView(title: "Empty Folder",
                               message: "Nothing here, or files haven't been synced.",
                               systemImage: "folder")
            } else {
                List {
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
                    if !files.isEmpty {
                        Section("Files") {
                            ForEach(files) { file in
                                if let asset = file.asset {
                                    AssetLinkButton(asset: asset, label: file.name)
                                } else {
                                    FileRow(node: file)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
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
                if !node.isFolder, node.sizeBytes > 0 {
                    Text(Format.bytes(node.sizeBytes)).font(.caption2).foregroundStyle(.secondary)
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
