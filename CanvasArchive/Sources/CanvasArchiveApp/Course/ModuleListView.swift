//
//  ModuleListView.swift
//  CanvasArchiveApp
//
//  Canvas-style module outline: `Module` sections containing indented
//  `ModuleItem` rows, with completion ticks and lock badges. Tapping a row routes
//  to the viewer that matches `ModuleItem.Kind`.
//
//  NOTE: filtering is done in memory against `courseCanvasID` rather than in the
//  `@Query` predicate — SwiftData predicate support for optional relationship
//  traversal (`$0.course?.canvasID == cid`) is uneven across OS builds. TODO:
//  push this into the predicate once verified on the deployment targets.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct ModuleListView: View {
    let courseCanvasID: Int

    @Query(sort: \Module.position) private var allModules: [Module]
    @Query private var allCourses: [Course]

    private var modules: [Module] {
        allModules.filter { $0.course?.canvasID == courseCanvasID }
    }
    private var course: Course? {
        allCourses.first { $0.canvasID == courseCanvasID }
    }

    var body: some View {
        if modules.isEmpty {
            EmptyStateView(title: "No Modules",
                           message: "This course has no modules, or they haven't been synced yet.",
                           systemImage: "square.stack.3d.up.slash")
        } else {
            List {
                ForEach(modules) { module in
                    Section {
                        ForEach(module.items.sorted { $0.position < $1.position }) { item in
                            ModuleItemRow(item: item, course: course)
                        }
                    } header: {
                        ModuleHeader(module: module)
                    }
                }
            }
            .navigationTitle("Modules")
        }
    }
}

// MARK: - Header

private struct ModuleHeader: View {
    let module: Module

    var body: some View {
        HStack(spacing: Spacing.s) {
            Text(module.name).font(.sectionHeader)
            if !module.publishedState {
                Badge(text: "Unpublished", tint: Palette.neutral)
            }
            if let unlock = module.unlockAt, unlock > .now {
                Badge(text: "Unlocks \(Format.relativeDate(unlock))",
                      systemImage: "lock", tint: Palette.warn)
            }
            Spacer()
            if let completed = module.completedState {
                Text(completed.capitalized).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Row

private struct ModuleItemRow: View {
    let item: ModuleItem
    let course: Course?

    var body: some View {
        Group {
            if item.kind == .subHeader {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                NavigationLink {
                    ModuleItemDestination(item: item, course: course)
                } label: {
                    rowLabel
                }
                .disabled(isLocked && item.kind != .externalURL)
            }
        }
        .padding(.leading, CGFloat(item.indent) * Spacing.l)
    }

    private var rowLabel: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(item.title).lineLimit(2)
            Spacer(minLength: Spacing.s)

            if isLocked {
                if let unlockAt = item.lockStatus?.unlockAt, unlockAt > .now {
                    Text(unlockAt, style: .relative)
                        .font(.caption2).foregroundStyle(Palette.warn)
                }
                Image(systemName: "lock.fill").foregroundStyle(Palette.warn).font(.caption)
            } else if item.completed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.ok).font(.caption)
            } else if let req = item.completionRequirement {
                Text(requirementLabel(req)).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var isLocked: Bool { item.lockStatus?.lockedForUser ?? false }

    private var icon: String {
        switch item.kind {
        case .page: "doc.richtext"
        case .assignment: "square.and.pencil"
        case .quiz: "checklist"
        case .file: "paperclip"
        case .discussion: "bubble.left.and.bubble.right"
        case .subHeader: "text.alignleft"
        case .externalURL: "link"
        case .externalTool: "puzzlepiece.extension"
        }
    }

    private func requirementLabel(_ raw: String) -> String {
        switch raw {
        case "must_view": "View"
        case "must_submit": "Submit"
        case "must_contribute": "Contribute"
        case "must_mark_done": "Mark done"
        case "min_score": "Score"
        default: raw
        }
    }
}

// MARK: - Destination routing

struct ModuleItemDestination: View {
    let item: ModuleItem
    let course: Course?

    @Environment(AppEnvironment.self) private var env

    var body: some View {
        switch item.kind {
        case .page:
            if let page = resolvedPage {
                PageDetailView(pageID: page.persistentModelID)
            } else { missing("page") }

        case .assignment:
            if let cid = item.contentID,
               let assignment = course?.assignments.first(where: { $0.canvasID == cid }) {
                AssignmentDetailView(assignmentID: assignment.persistentModelID)
            } else { missing("assignment") }

        case .discussion:
            if let cid = item.contentID,
               let topic = course?.discussions.first(where: { $0.canvasID == cid }) {
                DiscussionThreadView(topicID: topic.persistentModelID)
            } else { missing("discussion") }

        case .file:
            if let node = course?.fileTree.first(where: { $0.canvasID == item.contentID }),
               let asset = node.asset {
                AssetLinkButton(asset: asset, label: node.name)
                    .padding()
            } else { missing("file") }

        case .externalURL:
            ExternalURLView(title: item.title, urlString: item.externalURL)

        case .externalTool:
            if let placeholder = course?.placeholders.first(where: { $0.canvasID == String(item.canvasID) }) {
                MediaPlayerView(content: .placeholder(.init(placeholder)))
            } else {
                ExternalURLView(title: item.title, urlString: item.externalURL)
            }

        case .quiz:
            EmptyStateView(title: "Quiz Not Archived",
                           message: "Quiz questions and attempts are outside the scope of the offline archive.",
                           systemImage: "checklist")

        case .subHeader:
            EmptyView()
        }
    }

    private var resolvedPage: Page? {
        guard let pages = course?.pages else { return nil }
        if let slug = item.pageURLSlug, let hit = pages.first(where: { $0.urlSlug == slug }) { return hit }
        return pages.first { $0.canvasID == item.contentID }
    }

    private func missing(_ kind: String) -> some View {
        EmptyStateView(title: "Linked \(kind.capitalized) Missing",
                       message: "The module points at a \(kind) that isn't in the archive yet. Run a sync.",
                       systemImage: "questionmark.folder")
    }
}

// MARK: - External URL

struct ExternalURLView: View {
    let title: String
    let urlString: String?

    var body: some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: "link").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(title).font(.headline).multilineTextAlignment(.center)
            if let urlString, let url = URL(string: urlString) {
                Text(urlString).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                Button {
                    PlatformBridge.openInBrowser(url)
                } label: {
                    Label("Open in Browser", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text("No link recorded for this item.").foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
