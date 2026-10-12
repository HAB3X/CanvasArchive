import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Mojibake repair")
struct MojibakeRepairTests {

    /// Build a deterministic mojibake string without pasting raw bytes: take
    /// correct UTF-8 text, take its bytes, and decode those bytes as ISO-8859-1.
    /// That byte-for-byte misinterpretation is exactly the corruption
    /// `repairDoubleEncodedUTF8` exists to undo. ISO-8859-1 decoding never
    /// fails, so the force-unwrap is safe.
    private func latin1Mangled(_ correct: String) -> String {
        String(data: Data(correct.utf8), encoding: .isoLatin1)!
    }

    @Test("Re-decodes Latin-1-mangled smart quotes back to real curly quotes")
    func repairsSmartQuotes() {
        let correct = "\u{201C}2315AFE Final Exam\u{201D}"          // “2315AFE Final Exam”
        let mangled = latin1Mangled(correct)
        #expect(mangled != correct)                                // sanity: input really is corrupted
        #expect(mangled.contains("\u{00E2}"))                      // …and carries the tell-tale `â`

        let repaired = HTMLParsing.repairDoubleEncodedUTF8(mangled)
        #expect(repaired.contains(correct))
        #expect(!repaired.contains("\u{00E2}\u{20AC}"))            // no `â€`
        #expect(!repaired.contains("\u{00E2}\u{0080}"))            // no `â\u{80}`
    }

    @Test("Clean text with real curly quotes is returned byte-identical")
    func leavesCleanCurlyQuotes() {
        let clean = "\u{201C}hello\u{201D} \u{2014} world"          // “hello” — world
        #expect(HTMLParsing.repairDoubleEncodedUTF8(clean) == clean)
    }

    @Test("Plain ASCII is returned identical")
    func leavesASCII() {
        let s = "2315AFE Final Exam - room 4.201, bring a pencil"
        #expect(HTMLParsing.repairDoubleEncodedUTF8(s) == s)
    }

    @Test("Idempotent: repairing twice equals repairing once")
    func idempotent() {
        let mangled = latin1Mangled("caf\u{00E9} \u{2014} \u{201C}d\u{00E9}j\u{00E0} vu\u{201D} \u{2026}")
        let once = HTMLParsing.repairDoubleEncodedUTF8(mangled)
        let twice = HTMLParsing.repairDoubleEncodedUTF8(once)
        #expect(once == twice)
        #expect(once == "caf\u{00E9} \u{2014} \u{201C}d\u{00E9}j\u{00E0} vu\u{201D} \u{2026}")
    }

    @Test("A single incidental accented char is below threshold and untouched")
    func leavesIncidentalAccent() {
        let s = "meet at the caf\u{00E9}"                           // one real é, zero tell-tales
        #expect(HTMLParsing.repairDoubleEncodedUTF8(s) == s)
    }

    /// The form real Canvas content arrives in: bytes decoded as Windows-1252,
    /// so U+201C becomes the three characters `â€œ` (with a real euro sign).
    @Test("Repairs Windows-1252-mangled text (the € form), including undefined bytes")
    func repairsWindows1252Form() {
        let correct = "\u{201C}Hello\u{201D} \u{2014} caf\u{00E9}"
        var mangled = ""
        for byte in correct.utf8 {
            if let s = String(data: Data([byte]), encoding: .windowsCP1252) {
                mangled += s
            } else {
                mangled += String(UnicodeScalar(byte))     // undefined in cp1252 -> C1 control
            }
        }
        #expect(mangled.contains("\u{20AC}"))
        #expect(HTMLParsing.repairDoubleEncodedUTF8(mangled) == correct)
    }
}
