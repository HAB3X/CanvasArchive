//
//  CourseCardView.swift
//  CanvasArchiveApp
//

import SwiftUI
import CanvasArchiveCore

struct CourseCardView: View {
    let course: Course
    var style: Style = .card
    let onOpen: () -> Void

    enum Style { case card, row }

    @Environment(AppEnvironment.self) private var env
    @State private var showMediaOverride = false

    var body: some View {
        Group {
            switch style {
            case .card: cardBody
            case .row: rowBody
            }
        }
        .sheet(isPresented: $showMediaOverride) {
            CourseMediaOverrideView(courseID: course.persistentModelID)
        }
    }

    // MARK: Card

    private var cardBody: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(alignment: .top) {
                    Text(course.name)
                        .font(.cardTitle)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer()
                    menu
                }
                Text(subtitle)
                    .font(.cardCaption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: Spacing.s)
                HStack {
                    SyncStatusPill(state: course.syncMeta.state,
                                   lastSyncedAt: course.syncMeta.lastFetchedAt)
                    Spacer()
                    if course.isFavorite {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                    }
                }
            }
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
            .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.m))
            .overlay(RoundedRectangle(cornerRadius: Radius.m).stroke(Palette.cardStroke))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Row

    private var rowBody: some View {
        HStack(spacing: Spacing.m) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(course.name).font(.headline).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SyncStatusPill(state: course.syncMeta.state,
                           lastSyncedAt: course.syncMeta.lastFetchedAt,
                           showRelativeDate: false)
            menu
        }
        .padding(.vertical, Spacing.xs)
    }

    // MARK: Menu

    private var menu: some View {
        Menu {
            Button {
                env.sync?.quickSync(courseCanvasIDs: [course.canvasID])
            } label: {
                Label("Sync Now (this course)", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(env.sync?.isRunning == true)

            Button {
                showMediaOverride = true
            } label: {
                Label("Media Settings…", systemImage: "slider.horizontal.3")
            }

            Divider()
            Button {
                course.isFavorite.toggle()
            } label: {
                Label(course.isFavorite ? "Remove Favorite" : "Add Favorite",
                      systemImage: course.isFavorite ? "star.slash" : "star")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var subtitle: String {
        [course.courseCode, course.term ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
