//
//  PagesListView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct PagesListView: View {
    let courseCanvasID: Int

    @Query(sort: \Page.title) private var all: [Page]

    private var pages: [Page] {
        all.filter { $0.course?.canvasID == courseCanvasID }
            .sorted { lhs, rhs in
                if lhs.isFrontPage != rhs.isFrontPage { return lhs.isFrontPage }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
    }

    var body: some View {
        Group {
            if pages.isEmpty {
                EmptyStateView(title: "No Pages",
                               message: "This course has no wiki pages, or they haven't been synced.",
                               systemImage: "doc.richtext")
            } else {
                List(pages) { page in
                    NavigationLink {
                        PageDetailView(pageID: page.persistentModelID)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(page.title).font(.headline).lineLimit(2)
                                if let edited = page.editedAt {
                                    Text("Edited \(Format.relativeDate(edited))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if page.isFrontPage {
                                Badge(text: "Front", systemImage: "house", tint: Palette.info)
                            }
                            if page.lockStatus?.lockedForUser == true {
                                Image(systemName: "lock.fill").font(.caption).foregroundStyle(Palette.warn)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Pages")
    }
}
