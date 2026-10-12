//
//  ICSExporter.swift
//  CanvasArchiveApp
//
//  Pure iCalendar (RFC 5545) generation for assignment due / lock dates.
//  Deliberately free of global mutable state and `Date.now` at module scope —
//  every timestamp it needs is passed in — so the string output is trivial to
//  unit-test.
//
//  RFC 5545 basics covered here:
//   * BEGIN:VCALENDAR / VERSION:2.0 / PRODID
//   * CRLF (\r\n) line endings, trailing CRLF
//   * UTC "basic" DATE-TIME form — DTSTART:20260215T140000Z
//   * TEXT escaping of backslash, comma, semicolon and newline (§3.3.11)
//   * 75-octet content-line folding (§3.1)
//   * one VEVENT per due date, with a VALARM one day before
//

import Foundation

struct ICSExporter {

    /// A single calendar entry. `start`/`end` are wall-clock instants; they are
    /// written in UTC.
    struct Event {
        var uid: String
        var summary: String
        var start: Date
        var end: Date
        /// Minutes before `start` to raise a `VALARM`. `nil` = no alarm.
        var alarmLeadMinutes: Int? = nil
        var description: String? = nil
    }

    /// Written verbatim into `PRODID`.
    var prodID: String = "-//CanvasArchive//Due Dates//EN"

    // MARK: Generic document builder

    /// Assemble a complete `VCALENDAR` from arbitrary events.
    /// - Parameter dtStamp: the `DTSTAMP` stamped on every `VEVENT`. Tests pass a
    ///   fixed date; the app passes the moment of export.
    func calendar(events: [Event], dtStamp: Date) -> String {
        var lines: [String] = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:\(Self.escape(prodID))",
            "CALSCALE:GREGORIAN",
            "METHOD:PUBLISH",
        ]

        let stamp = Self.utcTimestamp(dtStamp)
        for event in events {
            lines.append("BEGIN:VEVENT")
            lines.append("UID:\(Self.escape(event.uid))")
            lines.append("DTSTAMP:\(stamp)")
            lines.append("DTSTART:\(Self.utcTimestamp(event.start))")
            lines.append("DTEND:\(Self.utcTimestamp(event.end))")
            lines.append("SUMMARY:\(Self.escape(event.summary))")
            if let description = event.description, !description.isEmpty {
                lines.append("DESCRIPTION:\(Self.escape(description))")
            }
            if let lead = event.alarmLeadMinutes {
                lines.append("BEGIN:VALARM")
                lines.append("ACTION:DISPLAY")
                lines.append("DESCRIPTION:\(Self.escape(event.summary))")
                lines.append("TRIGGER:-PT\(lead)M")
                lines.append("END:VALARM")
            }
            lines.append("END:VEVENT")
        }

        lines.append("END:VCALENDAR")
        return lines.map(Self.fold).joined(separator: "\r\n") + "\r\n"
    }

    // MARK: Assignment convenience

    /// The bits of an assignment this exporter needs. Kept as a plain value type
    /// so callers (and tests) don't have to hand over a SwiftData model.
    struct DueItem {
        var assignmentID: Int
        var courseCode: String
        var assignmentName: String
        var dueAt: Date?
        var lockAt: Date?
    }

    /// One `VEVENT` per assignment that has a due date — `SUMMARY` is
    /// "<course code> — <assignment>", with a `VALARM` one day before — plus,
    /// when `includeLockDates` is set, one `VEVENT` per assignment lock date.
    func calendar(items: [DueItem], includeLockDates: Bool, dtStamp: Date) -> String {
        var events: [Event] = []
        for item in items {
            if let due = item.dueAt {
                events.append(Event(
                    uid: "canvasarchive-assignment-\(item.assignmentID)-due",
                    summary: "\(item.courseCode) — \(item.assignmentName)",
                    start: due,
                    end: due,
                    alarmLeadMinutes: 24 * 60,
                    description: "Assignment due date (exported from CanvasArchive)."))
            }
            if includeLockDates, let lock = item.lockAt {
                events.append(Event(
                    uid: "canvasarchive-assignment-\(item.assignmentID)-lock",
                    summary: "Locks — \(item.courseCode) — \(item.assignmentName)",
                    start: lock,
                    end: lock,
                    alarmLeadMinutes: nil,
                    description: "Assignment locks; no further submissions after this."))
            }
        }
        events.sort { $0.start < $1.start }
        return calendar(events: events, dtStamp: dtStamp)
    }

    // MARK: Formatting helpers

    /// `20260215T140000Z` — UTC basic DATE-TIME.
    static func utcTimestamp(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// Escape TEXT per RFC 5545 §3.3.11 — backslash first, then newline, comma,
    /// semicolon. Bare CR is dropped.
    static func escape(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "\\\\")
        s = s.replacingOccurrences(of: "\r\n", with: "\\n")
        s = s.replacingOccurrences(of: "\n", with: "\\n")
        s = s.replacingOccurrences(of: "\r", with: "\\n")
        s = s.replacingOccurrences(of: ",", with: "\\,")
        s = s.replacingOccurrences(of: ";", with: "\\;")
        return s
    }

    /// Fold a content line at 75 octets (§3.1). Continuation lines begin with a
    /// single space; the fold points are joined with CRLF.
    static func fold(_ line: String) -> String {
        let maxOctets = 75
        guard line.utf8.count > maxOctets else { return line }

        var pieces: [String] = []
        var current = ""
        var currentOctets = 0
        // A continuation line is introduced by one space, which counts toward
        // the 75-octet limit, so it carries 74 octets of content.
        var limit = maxOctets
        for char in line {
            let charOctets = String(char).utf8.count
            if currentOctets + charOctets > limit {
                pieces.append(current)
                current = ""
                currentOctets = 0
                limit = maxOctets - 1
            }
            current.append(char)
            currentOctets += charOctets
        }
        pieces.append(current)
        return pieces.joined(separator: "\r\n ")
    }
}
