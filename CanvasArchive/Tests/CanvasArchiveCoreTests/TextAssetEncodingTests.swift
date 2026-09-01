import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Text asset encoding normalisation")
struct TextAssetEncodingTests {

    // A .vtt caption that a course served as Windows-1252.
    private var cp1252VTT: Data {
        let text = "WEBVTT\n\n00:00.000 --> 00:02.000\n\u{201C}Don\u{2019}t\u{201D} panic \u{2014} it\u{2019}s fine"
        return text.data(using: .windowsCP1252)!
    }

    @Test("A CP1252 .vtt is re-encoded to valid UTF-8")
    func vttTranscoded() throws {
        let out = AssetPipeline.normalizedTextData(cp1252VTT, ext: "vtt", contentType: "text/vtt")
        let s = try #require(String(data: out, encoding: .utf8))
        #expect(s.contains("\u{201C}Don\u{2019}t\u{201D}"))
        #expect(s.contains("\u{2014}"))
    }

    @Test("Already-UTF-8 text passes through unchanged (BOM stripped)")
    func utf8Passthrough() {
        let clean = "hello \u{2014} world".data(using: .utf8)!
        #expect(AssetPipeline.normalizedTextData(clean, ext: "txt", contentType: nil) == clean)

        let bommed = Data([0xEF, 0xBB, 0xBF]) + clean
        #expect(AssetPipeline.normalizedTextData(bommed, ext: "txt", contentType: nil) == clean)
    }

    @Test("Binary data (or a non-text extension) is never touched")
    func binaryUntouched() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF, 0xD8, 0xC3])
        #expect(AssetPipeline.normalizedTextData(png, ext: "png", contentType: "image/png") == png)
        #expect(AssetPipeline.normalizedTextData(png, ext: "bin", contentType: nil) == png)
    }
}
