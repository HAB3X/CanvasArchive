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
        .disabled(!isOpenable)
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
                            ToolbarItem(placement: .primaryAction) {
                                Menu {
                                    Button {
                                        if !PlatformBridge.revealInFileBrowser(url) {
                                            PlatformBridge.openInBrowser(url)
                                        }
                                    } label: {
                                        #if os(macOS)
                                        Label("Reveal in Finder", systemImage: "folder")
                                        #else
                                        Label("Show File", systemImage: "folder")
                                        #endif
                                    }
                                    Button {
                                        PlatformBridge.openInBrowser(url)
                                    } label: {
                                        Label("Open in Default App", systemImage: "arrow.up.forward.app")
                                    }
                                } label: {
                                    Label("Export", systemImage: "square.and.arrow.up")
                                }
                            }
                        }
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
