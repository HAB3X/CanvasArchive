//
//  VideoCompressionService.swift
//  CanvasArchiveApp
//
//  Runs `VideoCompressor.compressSavedVideos` in the background after a sync,
//  so a sync never waits on encoding, and publishes its progress for the
//  sidebar. One pass at a time; a sync finishing mid-pass queues one more.
//

import SwiftUI
import CanvasArchiveCore

@MainActor
@Observable
final class VideoCompressionService {

    private(set) var pass: VideoCompressionPass?
    private(set) var isRunning = false
    private var rerunRequested = false
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Compress the archive's saved lecture videos, now or after the pass in flight.
    func start(layout: any ArchiveLayoutProviding) {
        guard !isRunning else { rerunRequested = true; return }
        isRunning = true
        task = Task.detached(priority: .utility) { [weak self] in
            _ = await VideoCompressor.compressSavedVideos(in: layout) { progress in
                await MainActor.run { self?.pass = progress }
            }
            await MainActor.run {
                guard let self else { return }
                self.isRunning = false
                if self.rerunRequested, !Task.isCancelled {
                    self.rerunRequested = false
                    self.start(layout: layout)
                }
            }
        }
    }

    /// Stops after the video being encoded (an archive closing or switching).
    func cancel() {
        rerunRequested = false
        task?.cancel()
    }
}

/// Sidebar footer shown while compression runs.
struct VideoCompressionStatus: View {
    let service: VideoCompressionService

    var body: some View {
        if service.isRunning, let pass = service.pass, pass.total > 0 {
            VStack(alignment: .leading, spacing: 4) {
                Label("Compressing videos \(pass.done)/\(pass.total)", systemImage: "film.stack")
                    .font(.caption)
                ProgressView(value: Double(pass.done), total: Double(pass.total))
                if pass.savedBytes > 0 {
                    Text("\(Format.bytes(pass.savedBytes)) saved so far")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(Spacing.m)
            .accessibilityElement(children: .combine)
        }
    }
}
