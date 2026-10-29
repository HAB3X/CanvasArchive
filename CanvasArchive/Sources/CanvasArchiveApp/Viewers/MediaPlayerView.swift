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

    var body: some View {
        switch content {
        case .localVideo(let url):
            CaptionedVideoPlayer(url: url)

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

// MARK: - Local video with saved captions

/// Plays a saved video and, when captions were saved beside it
/// (`<video>.<lang>.vtt`), draws the current line over the picture. AVPlayer
/// can't load a side-car WebVTT file for a local `.mp4`, so the cues are
/// followed with a time observer instead.
private struct CaptionedVideoPlayer: View {
    let url: URL

    @State private var player: AVPlayer?
    @State private var cues: [Captions.Cue] = []
    @State private var currentLine: String?
    @State private var showCaptions = true
    @State private var observer: Any?

    var body: some View {
        VideoPlayer(player: player) {
            if showCaptions, let currentLine {
                VStack {
                    Spacer()
                    Text(currentLine)
                        .font(.title3.weight(.medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.xs)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: Radius.s))
                        .padding(.bottom, 56)   // clear of the playback controls
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !cues.isEmpty {
                Button { showCaptions.toggle() } label: {
                    Image(systemName: showCaptions ? "captions.bubble.fill" : "captions.bubble")
                        .font(.title3)
                        .padding(Spacing.s)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .help(showCaptions ? "Hide captions" : "Show captions")
                .accessibilityLabel(showCaptions ? "Hide captions" : "Show captions")
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .onAppear(perform: start)
        .onDisappear {
            player?.pause()
            if let observer { player?.removeTimeObserver(observer) }
            observer = nil
        }
    }

    private func start() {
        guard player == nil else { return }
        let player = AVPlayer(url: url)
        self.player = player
        guard let track = Captions.files(besideVideo: url).first,
              let text = try? String(contentsOf: track.url, encoding: .utf8) else { return }
        cues = Captions.cues(fromWebVTT: text)
        guard !cues.isEmpty else { return }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                                                  queue: .main) { time in
            let t = time.seconds
            MainActor.assumeIsolated {
                currentLine = cues.first { $0.start <= t && t < $0.end }?.text
            }
        }
    }
}
