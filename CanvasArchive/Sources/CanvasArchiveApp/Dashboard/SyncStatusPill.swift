//
//  SyncStatusPill.swift
//  CanvasArchiveApp
//

import SwiftUI
import CanvasArchiveCore

/// Compact sync-state indicator: `SyncMeta.State` colour + icon, plus an
/// optional "x ago" timestamp.
struct SyncStatusPill: View {
    let state: SyncMeta.State
    var lastSyncedAt: Date?
    var showRelativeDate = true

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: state.symbolName)
            Text(label)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, 3)
        .foregroundStyle(state.tint)
        .background(state.tint.opacity(0.15), in: Capsule())
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
        .accessibilityLabel("Sync status: \(label)")
    }

    private var label: String {
        guard showRelativeDate, let lastSyncedAt else { return state.label }
        return "\(state.label) · \(Format.relativeDate(lastSyncedAt))"
    }
}
