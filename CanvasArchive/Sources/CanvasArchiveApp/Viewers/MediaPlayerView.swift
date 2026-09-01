//
//  MediaPlayerView.swift
//  CanvasArchiveApp
//
//  Plays a localized `.mp4`, or shows a fallback card for content that was kept
//  as a remote embed (`MediaRewriteOutcome.keptRemoteEmbed`) or an external LTI
//  placeholder (`ExternalPlaceholder`).
//

import SwiftUI
import AVKit
import CanvasArchiveCore

struct MediaPlayerView: View {

    /// Value-typed description of an `ExternalPlaceholder` so the view stays off
    /// the model graph.
    struct PlaceholderInfo: Equatable {
        var vendor: String
        var title: String
        var launchURL: URL?
        var weblocRelativePath: String?

        init(_ placeholder: ExternalPlaceholder) {
            vendor = placeholder.vendor.rawValue
            title = placeholder.title
            launchURL = URL(string: placeholder.launchURL)
            weblocRelativePath = placeholder.weblocRelativePath
        }

        init(vendor: String, title: String, launchURL: URL?, weblocRelativePath: String? = nil) {
            self.vendor = vendor; self.title = title
            self.launchURL = launchURL; self.weblocRelativePath = weblocRelativePath
        }
    }

    enum Content: Equatable {
        case localVideo(URL)
        case keptRemoteEmbed(URL)
        case placeholder(PlaceholderInfo)
    }

    let content: Content

    @Environment(AppEnvironment.self) private var env
    @State private var player: AVPlayer?

    var body: some View {
        switch content {
        case .localVideo(let url):
            VideoPlayer(player: player)
                .onAppear { if player == nil { player = AVPlayer(url: url) } }
                .onDisappear { player?.pause() }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)

        case .keptRemoteEmbed(let url):
            fallbackCard(icon: "play.rectangle.on.rectangle",
                         title: "Streamed video",
                         message: "This video was left as a remote embed by your media settings. Playback needs a network connection.",
                         primary: ("Open in Browser", { PlatformBridge.openInBrowser(url) }))

        case .placeholder(let info):
            placeholderCard(info)
        }
    }

    // MARK: Cards

    private func placeholderCard(_ info: MediaPlayerView.PlaceholderInfo) -> some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(info.title).font(.headline).multilineTextAlignment(.center)
            Badge(text: info.vendor.capitalized, systemImage: "link", tint: Palette.info)

            HStack {
                if let url = info.launchURL {
                    Button {
                        PlatformBridge.openInBrowser(url)
                    } label: { Label("Launch", systemImage: "arrow.up.right.square") }
                        .buttonStyle(.borderedProminent)
                }
                if let rel = info.weblocRelativePath, let fileURL = env.url(forRelativePath: rel) {
                    Button {
                        if !PlatformBridge.revealInFileBrowser(fileURL) {
                            PlatformBridge.openInBrowser(fileURL)
                        }
                    } label: { Label("Reveal Shortcut", systemImage: "folder") }
                }
            }
        }
        .padding(Spacing.xl)
        .frame(maxWidth: 420)
        .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.l))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fallbackCard(icon: String,
                              title: String,
                              message: String,
                              primary: (String, () -> Void)) -> some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(primary.0, action: primary.1)
                .buttonStyle(.borderedProminent)
        }
        .padding(Spacing.xl)
        .frame(maxWidth: 420)
        .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.l))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
