//
//  AnnouncementsListView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct AnnouncementsListView: View {
    let courseCanvasID: Int

    @Query(sort: \Announcement.postedAt, order: .reverse) private var all: [Announcement]

    private var announcements: [Announcement] {
        all.filter { $0.course?.canvasID == courseCanvasID }
    }

    var body: some View {
        Group {
            if announcements.isEmpty {
                EmptyStateView(title: "No Announcements",
                               message: "Nothing has been posted, or announcements haven't been synced.",
                               systemImage: "megaphone")
            } else {
                List(announcements) { announcement in
                    NavigationLink {
                        AnnouncementDetailView(announcementID: announcement.persistentModelID)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(announcement.title).font(.headline).lineLimit(2)
                            Text(metaLine(announcement))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Announcements")
    }

    private func metaLine(_ a: Announcement) -> String {
        [a.authorName, Format.mediumDate(a.postedAt)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
