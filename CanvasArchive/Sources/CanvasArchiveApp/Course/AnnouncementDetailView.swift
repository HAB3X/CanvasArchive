//
//  AnnouncementDetailView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct AnnouncementDetailView: View {
    let announcementID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env

    private var announcement: Announcement? {
        modelContext.model(for: announcementID) as? Announcement
    }

    var body: some View {
        Group {
            if let announcement {
                VStack(alignment: .leading, spacing: 0) {
                    header(announcement)
                    Divider()
                    bodyContent(announcement)
                    if !announcement.assets.isEmpty {
                        Divider()
                        AttachmentStrip(assets: announcement.assets)
                    }
                }
            } else {
                EmptyStateView(title: "Announcement Unavailable", message: "", systemImage: "megaphone")
            }
        }
        .navigationTitle("Announcement")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func header(_ a: Announcement) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(a.title).font(.title2.bold())
            HStack(spacing: Spacing.s) {
                if let author = a.authorName { Label(author, systemImage: "person.circle") }
                if let posted = a.postedAt {
                    Text(posted.formatted(date: .long, time: .shortened))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.l)
    }

    @ViewBuilder private func bodyContent(_ a: Announcement) -> some View {
        if let local = a.localPath, let url = env.url(forRelativePath: local) {
            LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
        } else if let html = a.messageHTML, !html.isEmpty {
            LocalHTMLView(source: .inline(html: html), readAccessRoot: env.archiveRoot)
        } else {
            LocalHTMLView(source: .none)
        }
    }
}

// MARK: - Shared attachment strip

/// Horizontal list of `LocalAsset`s attached to a body (announcement, discussion
/// entry, …). Reused across the course detail screens.
struct AttachmentStrip: View {
    let assets: [LocalAsset]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SectionHeader("Attachments")
            ForEach(assets) { asset in
                AssetLinkButton(asset: asset)
            }
        }
        .padding(Spacing.l)
    }
}
