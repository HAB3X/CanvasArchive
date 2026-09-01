//
//  SyncLogView.swift
//  CanvasArchiveApp
//
//  Every `SyncRun`, most recent first, with its per-item failure ledger
//  decoded and shown inline — previously the only way to see what a sync
//  actually failed on was querying the SQLite file directly.
//
//  Each run (and the whole log) can be copied to the clipboard or written to
//  Downloads as a plaintext report, so it can be shared when diagnosing why
//  content didn't download.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore
#if os(macOS)
import AppKit
#endif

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
    @State private var exportNote: String?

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
        .frame(minWidth: 460, minHeight: 420)
        .navigationTitle("Sync Log")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !runs.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            ReportExport.copy(Self.report(forAll: runs))
                            exportNote = "Whole log copied to the clipboard."
                        } label: { Label("Copy Whole Log", systemImage: "doc.on.doc") }
                        #if os(macOS)
                        Button {
                            if let url = ReportExport.saveToDownloads(Self.report(forAll: runs),
                                                                     filename: "canvasarchive-sync-log.txt") {
                                exportNote = "Saved to \(url.lastPathComponent) in Downloads."
                            } else {
                                exportNote = "Couldn't write to Downloads."
                            }
                        } label: { Label("Save Whole Log to Downloads", systemImage: "square.and.arrow.down") }
                        #endif
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .alert("Export", isPresented: Binding(get: { exportNote != nil },
                                              set: { if !$0 { exportNote = nil } })) {
            Button("OK", role: .cancel) { exportNote = nil }
        } message: { Text(exportNote ?? "") }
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

    // MARK: - Plaintext report

    fileprivate static func report(for run: SyncRun) -> String {
        var s = "CanvasArchive — Sync Run\n"
        s += "========================\n"
        s += "Started:    \(run.startedAt.formatted(date: .abbreviated, time: .standard))\n"
        if let finished = run.finishedAt {
            s += "Finished:   \(finished.formatted(date: .abbreviated, time: .standard))\n"
            s += "Duration:   \(String(format: "%.1f", finished.timeIntervalSince(run.startedAt))) s\n"
        } else {
            s += "Finished:   (did not finish)\n"
        }
        s += "Courses:    \(run.courseCanvasIDs.count) (\(run.courseCanvasIDs.map(String.init).joined(separator: ", ")))\n"
        s += "Discovered: \(run.itemsDiscovered)\n"
        s += "Updated:    \(run.itemsUpdated)\n"
        s += "Downloaded: \(Format.bytes(run.bytesDownloaded))\n"
        s += "Cancelled:  \(run.wasCancelled ? "yes" : "no")\n"

        let failures = decode(run.failureSummaryJSON)
        s += "\nFailures (\(failures.count)):\n"
        if failures.isEmpty {
            s += "  none\n"
        } else {
            for f in failures {
                s += "  • [\(f.kind)/\(f.phase)] \(f.canvasKey)\n"
                s += "      \(f.message)\n"
            }
        }
        if let raw = run.failureSummaryJSON, !raw.isEmpty {
            s += "\nRaw failure JSON:\n\(raw)\n"
        }
        return s
    }

    fileprivate static func report(forAll runs: [SyncRun]) -> String {
        runs.map(report(for:)).joined(separator: "\n\n----------------------------------------\n\n")
    }
}

// MARK: - Export helpers

private enum ReportExport {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }

    /// macOS: write a `.txt` into ~/Downloads (needs the downloads entitlement).
    @discardableResult
    static func saveToDownloads(_ text: String, filename: String) -> URL? {
        let fm = FileManager.default
        guard let dir = try? fm.url(for: .downloadsDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true) else { return nil }
        var dest = dir.appendingPathComponent(filename)
        var n = 2
        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(stem) \(n).\(ext)")
            n += 1
        }
        do { try text.data(using: .utf8)?.write(to: dest, options: .atomic); return dest }
        catch { return nil }
    }
}

private struct SyncRunDetailView: View {
    let run: SyncRun
    @State private var exportNote: String?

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

            Section {
                Text(SyncLogView.report(for: run))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } header: {
                Text("Full report (selectable)")
            }
        }
        .frame(minWidth: 460, minHeight: 420)
        .navigationTitle("Sync Run")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        ReportExport.copy(SyncLogView.report(for: run))
                        exportNote = "Copied to the clipboard."
                    } label: { Label("Copy Report", systemImage: "doc.on.doc") }
                    #if os(macOS)
                    Button {
                        if let url = ReportExport.saveToDownloads(SyncLogView.report(for: run),
                                                                 filename: "canvasarchive-sync-run.txt") {
                            exportNote = "Saved to \(url.lastPathComponent) in Downloads."
                        } else {
                            exportNote = "Couldn't write to Downloads."
                        }
                    } label: { Label("Save to Downloads", systemImage: "square.and.arrow.down") }
                    #endif
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }
        }
        .alert("Export", isPresented: Binding(get: { exportNote != nil },
                                              set: { if !$0 { exportNote = nil } })) {
            Button("OK", role: .cancel) { exportNote = nil }
        } message: { Text(exportNote ?? "") }
    }
}
