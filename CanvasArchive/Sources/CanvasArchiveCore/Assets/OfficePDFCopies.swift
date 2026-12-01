import Foundation

// =============================================================================
// OfficePDFCopies.swift
//
// PDF copies of slides and Word files, so they open anywhere without Office.
// Made by LibreOffice when it is installed (free, libreoffice.org); without
// it nothing happens. The copy sits beside the original as `<name>.<ext>.pdf`
// ("Week 1.pptx.pdf"), so it never replaces a PDF the teacher uploaded, and is
// remade when the original changes. The Windows/Linux app's office_pdf.py
// does the same.
// =============================================================================

public enum OfficePDFCopies {
    public static let officeExtensions: Set<String> = ["ppt", "pptx", "pps", "ppsx", "doc", "docx", "odt", "odp", "rtf"]

    public static func findSOffice(fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        ["/Applications/LibreOffice.app/Contents/MacOS/soffice",
         "/opt/homebrew/bin/soffice", "/usr/local/bin/soffice"].first(where: fileExists)
    }

    public static func copyURL(for original: URL) -> URL {
        original.deletingLastPathComponent().appendingPathComponent(original.lastPathComponent + ".pdf")
    }

    static func needsCopy(_ original: URL) -> Bool {
        let copy = copyURL(for: original)
        guard let copied = (try? copy.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              let changed = (try? original.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return true }
        return copied < changed
    }

    /// Slides and Word files in every course's files folder.
    public static func officeFiles(coursesRoot: URL) -> [URL] {
        let fm = FileManager.default
        let courses = (try? fm.contentsOfDirectory(at: coursesRoot, includingPropertiesForKeys: nil)) ?? []
        var out: [URL] = []
        for course in courses {
            let files = course.appendingPathComponent("files")
            guard let walk = fm.enumerator(at: files, includingPropertiesForKeys: [.isRegularFileKey],
                                           options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walk
            where officeExtensions.contains(url.pathExtension.lowercased())
                && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                out.append(url)
            }
        }
        return out.sorted { $0.path < $1.path }
    }

    /// Runs LibreOffice for one file, writing into `outDir`.
    public typealias Converter = @Sendable (_ soffice: String, _ original: URL, _ outDir: URL) throws -> Void

    public static let libreOffice: Converter = { soffice, original, outDir in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: soffice)
        p.arguments = ["--headless", "--norestore", "--convert-to", "pdf", "--outdir", outDir.path, original.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(180)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if p.isRunning { p.terminate() }
    }

    /// Make the missing or stale copies; returns how many were made. A file
    /// LibreOffice can't convert is skipped (and tried again next time).
    @discardableResult
    public static func makeCopies(coursesRoot: URL, soffice: String, convert: Converter = libreOffice) -> Int {
        var made = 0
        let fm = FileManager.default
        for original in officeFiles(coursesRoot: coursesRoot) where needsCopy(original) {
            let out = fm.temporaryDirectory.appendingPathComponent("office-pdf-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: out) }
            guard (try? fm.createDirectory(at: out, withIntermediateDirectories: true)) != nil,
                  (try? convert(soffice, original, out)) != nil else { continue }
            let produced = out.appendingPathComponent(original.deletingPathExtension().lastPathComponent + ".pdf")
            guard fm.fileExists(atPath: produced.path) else { continue }
            let target = copyURL(for: original)
            try? fm.removeItem(at: target)
            if (try? fm.moveItem(at: produced, to: target)) != nil { made += 1 }
        }
        return made
    }
}
