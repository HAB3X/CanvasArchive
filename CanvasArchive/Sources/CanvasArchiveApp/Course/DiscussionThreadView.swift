//
//  DiscussionThreadView.swift
//  CanvasArchiveApp
//
//  A discussion topic and its reply tree. `DiscussionEntry.parentID` (nil ==
//  top level) is rebuilt into a nested outline; each node shows author + dates
//  and any localized attachments.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

// MARK: - List of topics (no dedicated file in the brief — kept here)

struct DiscussionsListView: View {
    let courseCanvasID: Int

    @Query private var all: [DiscussionTopic]

    private var topics: [DiscussionTopic] {
        all.filter { $0.course?.canvasID == courseCanvasID }
            .sorted { ($0.postedAt ?? .distantPast) > ($1.postedAt ?? .distantPast) }
    }

    var body: some View {
        Group {
            if topics.isEmpty {
                EmptyStateView(title: "No Discussions",
                               message: "This course has no discussion topics, or they haven't been synced.",
                               systemImage: "bubble.left.and.bubble.right")
            } else {
                List(topics) { topic in
                    NavigationLink {
                        DiscussionThreadView(topicID: topic.persistentModelID)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(topic.title).font(.headline).lineLimit(2)
                                if topic.lockedForUser {
                                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(Palette.warn)
                                }
                            }
                            Text("\(topic.entries.count) replies · \(Format.mediumDate(topic.postedAt))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Discussions")
    }
}

// MARK: - Thread

struct DiscussionThreadView: View {
    let topicID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env

    private var topic: DiscussionTopic? { modelContext.model(for: topicID) as? DiscussionTopic }

    var body: some View {
        Group {
            if let topic {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        prompt(topic)
                        Divider()
                        if topic.entries.isEmpty {
                            Text("No replies.").foregroundStyle(.secondary)
                        } else {
                            ForEach(rootEntries(of: topic)) { entry in
                                DiscussionEntryNode(entry: entry,
                                                    childrenByParent: childrenByParent(topic))
                            }
                        }
                    }
                    .padding(Spacing.l)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                EmptyStateView(title: "Discussion Unavailable", message: "", systemImage: "bubble.left")
            }
        }
        .navigationTitle("Discussion")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func prompt(_ topic: DiscussionTopic) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(topic.title).font(.title2.bold())
            HStack(spacing: Spacing.s) {
                if let author = topic.authorName { Label(author, systemImage: "person.circle") }
                if let posted = topic.postedAt { Text(Format.mediumDate(posted)) }
            }
            .font(.caption).foregroundStyle(.secondary)

            if let local = topic.localPath, let url = env.url(forRelativePath: local) {
                LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
                    .frame(minHeight: 160)
            } else if let html = topic.messageHTML, !html.isEmpty {
                Text(html.plainTextFromHTML).textSelection(.enabled)
            }
        }
    }

    // MARK: Tree assembly

    private func childrenByParent(_ topic: DiscussionTopic) -> [Int: [DiscussionEntry]] {
        Dictionary(grouping: topic.entries.filter { $0.parentID != nil },
                   by: { $0.parentID! })
            .mapValues { $0.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) } }
    }

    private func rootEntries(of topic: DiscussionTopic) -> [DiscussionEntry] {
        topic.entries.filter { $0.parentID == nil }
            .sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
    }
}

// MARK: - Recursive node

private struct DiscussionEntryNode: View {
    let entry: DiscussionEntry
    let childrenByParent: [Int: [DiscussionEntry]]

    @Environment(AppEnvironment.self) private var env

    private var children: [DiscussionEntry] { childrenByParent[entry.canvasID] ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Image(systemName: "person.crop.circle.fill").foregroundStyle(.secondary)
                Text(entry.authorName ?? "Unknown").font(.subheadline.weight(.semibold))
                Spacer()
                if let created = entry.createdAt {
                    Text(Format.relativeDate(created)).font(.caption2).foregroundStyle(.secondary)
                }
            }

            if let html = entry.messageHTML, !html.isEmpty {
                // Rich-text (links, bold, italic, lists) without a web view per
                // entry — a deep reply tree stays cheap. Embedded images show as
                // "[image]" markers; the files themselves are in `entry.assets`.
                Text(html.attributedFromHTML)
                    .font(.body)
                    .textSelection(.enabled)
            }

            if !entry.assets.isEmpty {
                ForEach(entry.assets) { AssetLinkButton(asset: $0) }
            }

            if !children.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    ForEach(children) { child in
                        DiscussionEntryNode(entry: child, childrenByParent: childrenByParent)
                    }
                }
                .padding(.leading, Spacing.l)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Palette.cardStroke).frame(width: 1)
                }
            }
        }
        .padding(Spacing.m)
        .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.s))
    }
}
