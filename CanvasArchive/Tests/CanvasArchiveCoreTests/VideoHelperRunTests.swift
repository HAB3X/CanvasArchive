#if os(macOS)
import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Running the yt-dlp helper")
struct VideoHelperRunTests {

    private func script(_ body: String) throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("fake-yt-dlp")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url, dir)
    }

    @Test("Output larger than a pipe's buffer doesn't stall the helper when nobody watches progress")
    func drainsOutputWithoutProgress() async throws {
        // ~400 KB of progress lines: an undrained pipe blocks the child at 64 KB.
        let (exe, dir) = try script(#"i=0; while [ $i -lt 8000 ]; do echo "[download]  $i.0% of ~10.00MiB at 1.00MiB/s ETA 00:05 padding-padding"; i=$((i+1)); done; echo done"#)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (status, lines) = try await YTDLPVideoLocalizer.run(executable: exe.path, arguments: [], workingDirectory: dir,
                                                                timeout: .seconds(20), onProgress: nil)
        #expect(status == 0)
        #expect(lines.last == "done")
    }

    @Test("A failing helper's own reason is kept")
    func keepsTheReason() async throws {
        let (exe, dir) = try script(#"echo "[youtube] x: Downloading webpage"; echo "ERROR: unable to download video data: HTTP Error 403: Forbidden" >&2; exit 1"#)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (status, lines) = try await YTDLPVideoLocalizer.run(executable: exe.path, arguments: [], workingDirectory: dir,
                                                                timeout: .seconds(20), onProgress: nil)
        #expect(status == 1)
        #expect(lines.contains("ERROR: unable to download video data: HTTP Error 403: Forbidden"))
    }
}
#endif
