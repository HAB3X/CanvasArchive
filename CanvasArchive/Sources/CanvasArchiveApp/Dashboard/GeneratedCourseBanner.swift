//
//  GeneratedCourseBanner.swift
//  CanvasArchiveApp
//
//  Banner for a course with no Canvas course image: a gradient whose hue is
//  fixed per course, with the short course code (e.g. "2315AFE") on it.
//

import SwiftUI

struct GeneratedCourseBanner: View {
    let canvasID: Int
    let courseCode: String
    let name: String

    var body: some View {
        let hue = CourseBannerStyle.hue(for: canvasID)
        LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.62),
                                Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1),
                                      saturation: 0.65, brightness: 0.42)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(alignment: .bottomLeading) {
                Text(CourseBannerStyle.shortCode(courseCode: courseCode, name: name))
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(Spacing.m)
            }
            .accessibilityHidden(true)
    }
}

/// Plain functions behind the banner (no view, so no main-thread tie).
enum CourseBannerStyle {

    /// Spread course ids evenly around the colour wheel (golden-ratio stepping).
    static func hue(for canvasID: Int) -> Double {
        (Double(canvasID) * 0.618_033_988_75).truncatingRemainder(dividingBy: 1)
    }

    /// "2315AFE" from "Econometric Analysis (2315AFE_3255)"; otherwise the
    /// initials of the name ("Respect at Griffith" → "RAG").
    static func shortCode(courseCode: String, name: String) -> String {
        for text in [courseCode, name] {
            if let range = text.range(of: #"\d{4}[A-Z]{2,4}"#, options: .regularExpression) {
                return String(text[range])
            }
        }
        let initials = name.split(separator: " ").compactMap { $0.first }.filter(\.isLetter)
        return String(initials.prefix(4)).uppercased()
    }
}
