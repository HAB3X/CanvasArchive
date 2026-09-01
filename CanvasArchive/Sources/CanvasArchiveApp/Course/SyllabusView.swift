//
//  SyllabusView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct SyllabusView: View {
    let courseID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env

    private var course: Course? { modelContext.model(for: courseID) as? Course }

    var body: some View {
        Group {
            if let course {
                if let local = course.syllabusBodyLocalPath,
                   let url = env.url(forRelativePath: local) {
                    LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
                } else if let html = course.syllabusBodyHTML, !html.isEmpty {
                    LocalHTMLView(source: .inline(html: html), readAccessRoot: env.archiveRoot)
                } else {
                    EmptyStateView(title: "No Syllabus",
                                   message: "This course has no syllabus body, or it hasn't been synced.",
                                   systemImage: "doc.text")
                }
            } else {
                EmptyStateView(title: "Course Unavailable", message: "", systemImage: "book.closed")
            }
        }
        .navigationTitle("Syllabus")
    }
}
