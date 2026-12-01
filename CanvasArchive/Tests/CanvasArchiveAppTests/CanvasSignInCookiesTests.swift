import Foundation
import Testing
@testable import CanvasArchiveApp

@Suite("Signing in to Canvas in a window")
struct CanvasSignInCookiesTests {

    private let host = "lms.school.edu"

    private func cookie(_ name: String, _ value: String, _ domain: String) -> HTTPCookie {
        HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"])!
    }

    @Test("Only a Canvas page past the login counts as signed in")
    func signedInPage() {
        #expect(!CanvasSignInCookies.isSignedInPage(URL(string: "https://lms.school.edu/login/saml"), canvasHost: host))
        #expect(!CanvasSignInCookies.isSignedInPage(URL(string: "https://login.microsoftonline.com/x"), canvasHost: host))
        #expect(!CanvasSignInCookies.isSignedInPage(nil, canvasHost: host))
        #expect(CanvasSignInCookies.isSignedInPage(URL(string: "https://LMS.school.edu/?login_success=1"), canvasHost: host))
    }

    @Test("The header carries the cookies Canvas would receive, and only those")
    func header() {
        let cookies = [cookie("canvas_session", "S", host), cookie("_csrf_token", "C", host),
                       cookie("ESTSAUTH", "sso", "login.microsoftonline.com"), cookie("lb", "x", ".school.edu")]
        #expect(CanvasSignInCookies.cookieHeader(from: cookies, canvasHost: host)
                == "_csrf_token=C; canvas_session=S; lb=x")
    }

    @Test("No header until Canvas has set its session cookie")
    func waitsForSession() {
        #expect(CanvasSignInCookies.cookieHeader(from: [cookie("_csrf_token", "C", host)], canvasHost: host) == nil)
    }
}
