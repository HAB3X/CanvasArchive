//
//  SyncLogView.swift
//  CanvasArchiveApp
//
//  Every `SyncRun`, most recent first, with its per-item failure ledger
//  decoded and shown inline — previously the only way to see what a sync
//  actually failed on was querying the SQLite file directly.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

/// Mirrors `FailureEntry` (Core, `Sync/SyncErrors.swift`) — kept as a local
/// decode target so this view doesn't need `FailureEntry` exposed `public`
/// beyond what `SyncRun.failureSummaryJSON` already is.
private struct DecodedFailure: Codable, Identifiable {
    var kind: String
    var canvasKey: String
    var phase: String
    var message: String
    var occurredAt: Date

    var id: String { "\(kind)-\(canvasKey)-\(phase)-\(occurredAt.timeIntervalSince1970)" }
}

struct SyncLogView: View {
    @Query(sort: \SyncRun.startedAt, order: .reverse) private var runs: [SyncRun]

    var body: some View {
        Group {
            if runs.isEmpty {
                EmptyStateView(title: "No Syncs Yet",
                               message: "Run a sync and any failures will show up here.",
                               systemImage: "list.bullet.clipboard")
            } else {
                List(runs) { run in
                    NavigationLink {
                        SyncRunDetailView(run: run)
                    } label: {
                        row(for: run)
                    }
                }
            }
        }
        .navigationTitle("Sync Log")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func row(for run: SyncRun) -> some View {
        let failures = Self.decode(run.failureSummaryJSON)
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                Spacer()
                if run.wasCancelled {
                    Badge(text: "Cancelled", tint: Palette.warn)
                } else if !failures.isEmpty {
                    Badge(text: "\(failures.count) failure\(failures.count == 1 ? "" : "s")", tint: Palette.bad)
                } else if run.finishedAt != nil {
                    Badge(text: "Clean", tint: Palette.ok)
                }
            }
            Text("\(run.itemsDiscovered) discovered · \(run.itemsUpdated) updated · \(Format.bytes(run.bytesDownloaded))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    fileprivate static func decode(_ json: String?) -> [DecodedFailure] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([DecodedFailure].self, from: data)) ?? []
    }
}

private struct SyncRunDetailView: View {
    let run: SyncRun

    private var failures: [DecodedFailure] { SyncLogView.decode(run.failureSummaryJSON) }

    var body: some View {
        List {
            Section("Summary") {
                LabeledContent("Started", value: run.startedAt.formatted(date: .abbreviated, time: .standard))
                if let finished = run.finishedAt {
                    LabeledContent("Duration",
                                   value: finished.timeIntervalSince(run.startedAt)
                                    .formatted(.number.precision(.fractionLength(1))) + " s")
                }
                LabeledContent("Courses", value: "\(run.courseCanvasIDs.count)")
                LabeledContent("Items discovered", value: "\(run.itemsDiscovered)")
                LabeledContent("Items updated", value: "\(run.itemsUpdated)")
                LabeledContent("Downloaded", value: Format.bytes(run.bytesDownloaded))
                if run.wasCancelled {
                    Label("This run was cancelled", systemImage: "xmark.circle").foregroundStyle(Palette.warn)
                }
            }

            if failures.isEmpty {
                Section {
                    Label("No failures recorded.", systemImage: "checkmark.circle").foregroundStyle(Palette.ok)
                }
            } else {
                Section("Failures (\(failures.count))") {
                    ForEach(failures) { failure in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Badge(text: failure.kind, tint: Palette.info)
                                Text(failure.canvasKey).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text(failure.phase).font(.caption2).foregroundStyle(.secondary)
                            }
                            Text(failure.message).font(.callout).textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Sync Run")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
