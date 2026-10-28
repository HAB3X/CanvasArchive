import Foundation

/// Turns what a student types as their Canvas address into the institution's
/// base URL, or says why it can't. Shared by every place that asks for the
/// address (new-archive sheet, sign-in sheet, CLI `login`) so they accept the
/// same input and explain a refusal the same way.
public enum CanvasInstanceURL {

    public enum Problem: Error, Equatable, Sendable {
        case empty
        case notHTTPS
        /// Text with no domain, e.g. just the institution's name.
        case notAnAddress

        public var message: String {
            switch self {
            case .empty: "Enter your Canvas address."
            case .notHTTPS: "The Canvas address must start with https://."
            case .notAnAddress: "Enter the full address you use to open Canvas, e.g. lms.griffith.edu.au — not just the institution's name."
            }
        }
    }

    /// Accepts `canvas.school.edu` or `https://canvas.school.edu/...` and
    /// returns `https://canvas.school.edu`: API paths are appended to the
    /// origin, so a pasted course link must not carry its path along.
    public static func parse(_ text: String) -> Result<URL, Problem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "https://" else { return .failure(.empty) }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let components = URLComponents(string: withScheme) else { return .failure(.notAnAddress) }
        guard components.scheme?.lowercased() == "https" else { return .failure(.notHTTPS) }
        guard let host = components.host, !host.isEmpty else { return .failure(.empty) }
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return .failure(.notAnAddress) }

        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host.lowercased()
        origin.port = components.port
        guard let url = origin.url else { return .failure(.notAnAddress) }
        return .success(url)
    }
}
