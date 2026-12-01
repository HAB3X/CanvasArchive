//
//  ThroughputMeter.swift
//  CanvasArchiveApp
//
//  Live download speed and time left for the sync bar, from the last few
//  seconds of progress rather than the whole run, so a slow start or a long
//  metadata phase doesn't skew it.
//

import Foundation

struct ThroughputMeter {
    /// How far back the speed looks.
    static let window: TimeInterval = 15
    /// Less than this much history gives no figure rather than a wild one.
    static let minimumSpan: TimeInterval = 3

    private var samples: [(at: Date, bytes: Int64, fraction: Double)] = []

    mutating func reset() { samples.removeAll() }

    mutating func record(bytes: Int64, fraction: Double, at now: Date = .now) {
        samples.append((now, bytes, fraction))
        samples.removeAll { now.timeIntervalSince($0.at) > Self.window }
    }

    private var span: (first: (at: Date, bytes: Int64, fraction: Double),
                       last: (at: Date, bytes: Int64, fraction: Double), seconds: TimeInterval)? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let seconds = last.at.timeIntervalSince(first.at)
        return seconds >= Self.minimumSpan ? (first, last, seconds) : nil
    }

    /// Bytes per second, or nil while there's too little to go on.
    var bytesPerSecond: Double? {
        guard let s = span else { return nil }
        return Double(max(0, s.last.bytes - s.first.bytes)) / s.seconds
    }

    /// Seconds until the progress bar fills at the recent pace, or nil when
    /// the bar isn't moving.
    var secondsLeft: TimeInterval? {
        guard let s = span else { return nil }
        let rate = (s.last.fraction - s.first.fraction) / s.seconds
        guard rate > 0 else { return nil }
        return max(0, (1 - s.last.fraction) / rate)
    }

    /// "2.4 MB/s · about 3 min left", or nil when there's nothing to say yet.
    var label: String? {
        var parts: [String] = []
        if let speed = bytesPerSecond, speed >= 1024 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s")
        }
        if let left = secondsLeft {
            parts.append(Self.timeLeft(left))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func timeLeft(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "less than a minute left" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "about \(minutes) min left" }
        let hours = Double(minutes) / 60
        return String(format: "about %.1f h left", hours)
    }
}
