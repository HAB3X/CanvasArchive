//
//  PageDetailView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct PageDetailView: View {
    let pageID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env

    private var page: Page? { modelContext.model(for: pageID) as? Page }

    var body: some View {
        Group {
            if let page {
                VStack(alignment: .leading, spacing: 0) {
                    if page.lockStatus?.lockedForUser == true {
                        Label(page.lockStatus?.lockExplanation ?? "This page is locked on Canvas.",
                              systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(Palette.warn)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Spacing.s)
                            .background(Palette.warn.opacity(0.12))
                    }
                    content(page)
                }
            } else {
                EmptyStateView(title: "Page Unavailable", message: "", systemImage: "doc.richtext")
            }
        }
        .navigationTitle(page?.title ?? "Page")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder private func content(_ page: Page) -> some View {
        if let local = page.localPath, let url = env.url(forRelativePath: local) {
            LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
        } else if let html = page.bodyHTML, !html.isEmpty {
            LocalHTMLView(source: .inline(html: html), readAccessRoot: env.archiveRoot)
        } else {
            LocalHTMLView(source: .none)
        }
    }
}
