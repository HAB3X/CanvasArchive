//
//  LocalFileViewer.swift
//  CanvasArchiveApp
//
//  One in-app viewer for any archived file, whether opened from a file list or
//  from a link inside a page: HTML in the offline web view, video in the
//  player, everything else (PDF, Word, PowerPoint, Excel, images …) in Quick
//  Look. Its toolbar saves a copy wherever the user chooses.
//

import SwiftUI
import CanvasArchiveCore

struct LocalFileViewer: View {
    let url: URL
    var title: String?
    /// Set when the archive already knows this file is a localized video.
    var isVideo = false

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var savedTo: URL?
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title ?? url.lastPathComponent)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) { saveButton }
                    #if os(macOS)
                    ToolbarItem(placement: .automatic) {
                        Button {
                            PlatformBridge.revealInFileBrowser(url)
                        } label: { Label("Reveal in Finder", systemImage: "folder") }
                    }
                    #endif
                }
                .alert("Saved", isPresented: Binding(
                    get: { savedTo != nil }, set: { if !$0 { savedTo = nil } })) {
                    #if os(macOS)
                    Button("Show in Finder") {
                        if let u = savedTo { PlatformBridge.revealInFileBrowser(u) }
                        savedTo = nil
                    }
                    #endif
                    Button("OK", role: .cancel) { savedTo = nil }
                } message: {
                    Text(savedTo?.path ?? "")
                }
                .alert("Couldn't Save", isPresented: Binding(
                    get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                    Button("OK", role: .cancel) { saveError = nil }
                } message: {
                    Text(saveError ?? "")
                }
        }
        .frame(minWidth: 720, minHeight: 520)
    }

    @ViewBuilder private var content: some View {
        if !FileManager.default.fileExists(atPath: url.path) {
            EmptyStateView(title: "File Missing",
                           message: "The archive has no file at \(url.lastPathComponent).",
                           systemImage: "questionmark.folder")
        } else {
            switch Self.kind(of: url, isVideo: isVideo) {
            case .html:  LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
            case .video: MediaPlayerView(content: .localVideo(url))
            case .other: QuickLookPreview(url: url)
            }
        }
    }

    @ViewBuilder private var saveButton: some View {
        #if os(macOS)
        Button {
            switch PlatformBridge.saveCopy(of: url) {
            case .success(let dest): savedTo = dest
            case .failure(let error): saveError = error.localizedDescription
            }
        } label: { Label("Save a Copy…", systemImage: "square.and.arrow.down") }
        #else
        ShareLink(item: url) { Label("Save a Copy…", systemImage: "square.and.arrow.up") }
        #endif
    }

    enum Kind { case html, video, other }

    static func kind(of url: URL, isVideo: Bool = false) -> Kind {
        if isVideo { return .video }
        switch url.pathExtension.lowercased() {
        case "html", "htm", "xhtml": return .html
        case "mp4", "mov", "m4v": return .video
        default: return .other
        }
    }
}

/// A local file to show in `LocalFileViewer`, usable with `.sheet(item:)`.
struct OpenedFile: Identifiable, Equatable {
    let url: URL
    var id: URL { url }
}
