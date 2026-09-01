//
//  AssetLinkButton.swift
//  CanvasArchiveApp
//
//  Resolves a `LocalAsset` to the right local viewer and presents it in a sheet.
//  Honors download state (disabled until `.complete`) and surfaces failures.
//

import SwiftUI
import CanvasArchiveCore

struct AssetLinkButton: View {
    let asset: LocalAsset
    var label: String?

    @Environment(AppEnvironment.self) private var env
    @State private var presented = false
    @State private var savedTo: URL?
    @State private var saveFailed = false

    var body: some View {
        Button { presented = true } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayName).lineLimit(1)
                    subtitle
                }
                Spacer(minLength: 0)
                if asset.downloadState != .complete {
                    Image(systemName: "arrow.down.circle.dotted").foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Always tappable — a not-yet-downloaded file opens the sheet and
        // explains why rather than being a dead click.
        .sheet(isPresented: $presented) {
            NavigationStack {
                viewer
                    .navigationTitle(displayName)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { presented = false }
                        }
                        if let url = fileURL {
                            #if os(macOS)
                            ToolbarItem(placement: .primaryAction) {
                                Button {
                                    _ = PlatformBridge.openInDefaultApp(url)
                                } label: { Label("Open in Preview", systemImage: "arrow.up.forward.app") }
                            }
                            #endif
                            ToolbarItem(placement: .primaryAction) {
                                Button {
                                    if let dest = PlatformBridge.saveToDownloads(url) { savedTo = dest }
                                    else { saveFailed = true }
                                } label: { Label("Save to Downloads", systemImage: "square.and.arrow.down") }
                            }
                            #if os(macOS)
                            ToolbarItem(placement: .automatic) {
                                Button {
                                    PlatformBridge.revealInFileBrowser(url)
                                } label: { Label("Reveal in Finder", systemImage: "folder") }
                            }
                            #endif
                        }
                    }
                    .alert("Saved to Downloads", isPresented: Binding(
                        get: { savedTo != nil }, set: { if !$0 { savedTo = nil } })) {
                        #if os(macOS)
                        Button("Show in Finder") { if let u = savedTo { PlatformBridge.revealInFileBrowser(u) }; savedTo = nil }
                        #endif
                        Button("OK", role: .cancel) { savedTo = nil }
                    } message: {
                        Text(savedTo?.lastPathComponent ?? "")
                    }
                    .alert("Couldn't Save", isPresented: $saveFailed) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text("The Downloads folder isn't writable. Grant Downloads access in the app's settings and try again.")
                    }
            }
        }
    }

    // MARK: Viewer routing

    @ViewBuilder private var viewer: some View {
        if let url = fileURL {
            switch kind {
            case .html:  LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
            case .video: MediaPlayerView(content: .localVideo(url))
            case .other: QuickLookPreview(url: url)
            }
        } else {
            EmptyStateView(title: "File Missing",
                           message: "The archive has no file at \(asset.relativePath).",
                           systemImage: "questionmark.folder")
        }
    }

    private enum Kind { case html, video, other }
    private var kind: Kind {
        if asset.role == .localizedVideo { return .video }
        switch fileExtension {
        case "html", "htm", "xhtml": return .html
        case "mp4", "mov", "m4v": return .video
        default: return .other
        }
    }

    // MARK: Derived

    private var fileURL: URL? { env.url(forRelativePath: asset.relativePath) }
    private var fileExtension: String {
        URL(filePath: asset.relativePath).pathExtension.lowercased()
    }
    private var displayName: String {
        label ?? URL(filePath: asset.relativePath).lastPathComponent
    }
    private var isOpenable: Bool { asset.downloadState == .complete && fileURL != nil }

    private var symbol: String {
        switch kind {
        case .html: "doc.richtext"
        case .video: "film"
        case .other:
            switch fileExtension {
            case "pdf": "doc.text"
            case "png", "jpg", "jpeg", "gif", "heic", "webp": "photo"
            case "zip": "doc.zipper"
            case "pptx", "ppt", "key": "rectangle.on.rectangle.angled"
            case "docx", "doc", "pages": "doc"
            case "xlsx", "xls", "numbers", "csv": "tablecells"
            default: "doc"
            }
        }
    }

    private var tint: Color {
        switch asset.downloadState {
        case .complete: Palette.info
        case .failed: Palette.bad
        case .skippedLocked: Palette.warn
        default: Palette.neutral
        }
    }

    @ViewBuilder private var subtitle: some View {
        switch asset.downloadState {
        case .complete:
            if asset.sizeBytes > 0 {
                Text(Format.bytes(asset.sizeBytes)).font(.caption2).foregroundStyle(.secondary)
            }
        case .failed:
            Text(asset.lastError ?? "Download failed").font(.caption2).foregroundStyle(Palette.bad)
        case .skippedLocked:
            Text("Locked on Canvas").font(.caption2).foregroundStyle(Palette.warn)
        case .skippedByPolicy:
            Text("Skipped by media settings").font(.caption2).foregroundStyle(.secondary)
        case .planned, .downloading:
            Text("Not downloaded yet").font(.caption2).foregroundStyle(.secondary)
        }
    }
}
