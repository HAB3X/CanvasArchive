import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("cookies.txt import")
struct CookiesFileTests {
    static let file = """
    # Netscape HTTP Cookie File
    #HttpOnly_lms.example.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsess-1
    .example.edu\tTRUE\t/\tTRUE\t1900000000\t_csrf_token\tcsrf%2B1
    .example.edu\tTRUE\t/\tTRUE\t1000\told_cookie\texpired
    other.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsomeone-else
    lms.example.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsess-2
    broken line
    """

    @Test("Keeps the Canvas host's unexpired cookies; the last copy of a name wins")
    func reads() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let got = CookiesFile.cookies(in: Self.file, for: "LMS.example.edu", now: now)
        #expect(got.map(\.name) == ["_csrf_token", "canvas_session"])
        #expect(got.map(\.value) == ["csrf%2B1", "sess-2"])
        #expect(CookiesFile.cookies(in: Self.file, for: "example.org", now: now).isEmpty)
    }
}
