import Foundation

/// Tells real courses from "organisations": Canvas course shells for student
/// hubs, tutorials and services. Verified at Griffith (2026-10-29): these sit
/// in sub-accounts named "Organisations" or "GBS Student Hub Organisations", or
/// carry an `ORG_` course code (AccessPlus, under "Accessibility"), while
/// teaching courses sit under faculty sub-accounts ("Griffith Business School").
public enum CourseKind {
    public static func isOrganisation(accountName: String?, courseCode: String) -> Bool {
        let account = (accountName ?? "").lowercased()
        return account.contains("organisation") || account.contains("organization")
            || courseCode.uppercased().hasPrefix("ORG_")
    }
}

public extension Course {
    var isOrganisation: Bool { CourseKind.isOrganisation(accountName: accountName, courseCode: courseCode) }
}
