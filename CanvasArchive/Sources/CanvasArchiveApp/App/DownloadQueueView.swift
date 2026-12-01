//
//  DownloadQueueView.swift
//  CanvasArchiveApp
//
//  The download queue: the course(s) currently syncing, plus everything the
//  user has stacked up behind them. Queued entries can be dragged to reorder
//  or swiped away before they run. Fed entirely by `SyncCoordinator`
//  (`orderedPerCourse` for the active run, `queuedCourses` for what's waiting).
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct DownloadQueueView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Course.name) private var courses: [Course]

    private var coord: SyncCoordinator? { env.sync }

    var body: some View {
        NavigationStack {
            Group {
                if let coord {
                    content(coord)
                } else {
                    EmptyStateView(title: "No Active Downloads",
                                   message: "Start a sync and it'll show up here.",
                                   systemImage: "arrow.down.circle")
                }
            }
            .navigationTitle("Download Queue")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        coord?.syncAll(courseCanvasIDs: courses.map(\.canvasID))
                    } label: {
                        Label("Queue All Courses", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(courses.isEmpty || coord == nil || !env.isAuthenticated)
                }
                if coord?.isRunning == true || (coord?.queuedCourseCount ?? 0) > 0 {
                    ToolbarItem(placement: .automatic) {
                        Button { coord?.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                            .help("Stop after the current file; Resume carries on from there.")
                    }
                    ToolbarItem(placement: .destructiveAction) {
                        Button("Cancel All", role: .destructive) { coord?.cancel() }
                    }
                } else if let paused = coord?.pausedCourseIDs, !paused.isEmpty {
                    ToolbarItem(placement: .automatic) {
                        Button { coord?.resume() } label: {
                            Label("Resume \(paused.count) Course\(paused.count == 1 ? "" : "s")", systemImage: "play.fill")
                        }
                        .disabled(!env.isAuthenticated)
                    }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 420)
    }

    @ViewBuilder private func content(_ coord: SyncCoordinator) -> some View {
        let active = coord.orderedPerCourse.filter { $0.stage == .active || $0.stage == .done || $0.stage == .failed }
        if active.isEmpty && coord.queuedCourses.isEmpty {
            EmptyStateView(title: "Queue Empty",
                           message: "Nothing downloading and nothing waiting.",
                           systemImage: "checkmark.circle")
        } else {
            List {
                if !active.isEmpty {
                    Section("Now downloading") {
                        ForEach(active) { s in activeRow(s) }
                    }
                }
                if !coord.queuedCourses.isEmpty {
                    Section("Waiting (\(coord.queuedCourses.count)) — drag to reorder") {
                        ForEach(coord.queuedCourses) { s in
                            HStack {
                                Image(systemName: "clock").foregroundStyle(.secondary)
                                Text(s.courseName).lineLimit(1)
                                Spacer()
                                Button {
                                    coord.removeQueued(s.courseCanvasID)
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(Palette.bad)
                            }
                        }
                        .onMove { coord.moveQueued(fromOffsets: $0, toOffset: $1) }
                        .onDelete { idx in
                            idx.map { coord.queuedCourses[$0].courseCanvasID }.forEach(coord.removeQueued)
                        }
                    }
                }
            }
            #if os(macOS)
            .listStyle(.inset)
            #endif
        }
    }

    private func activeRow(_ s: CourseSyncStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                stageIcon(s.stage)
                Text(s.courseName).lineLimit(1)
                Spacer()
                Text(s.phase?.label ?? label(for: s.stage))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if s.stage == .active { ProgressView(value: s.fraction) }
            if !s.detail.isEmpty {
                Text(s.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func stageIcon(_ stage: CourseSyncStatus.Stage) -> some View {
        switch stage {
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .active:  ProgressView().controlSize(.small)
        case .done:    Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.ok)
        case .failed:  Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.bad)
        }
    }

    private func label(for stage: CourseSyncStatus.Stage) -> String {
        switch stage {
        case .waiting: "Waiting"
        case .active:  "Downloading"
        case .done:    "Done"
        case .failed:  "Failed"
        }
    }
}
