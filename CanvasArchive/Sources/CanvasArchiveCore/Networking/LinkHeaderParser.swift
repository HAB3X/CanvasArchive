import Foundation

// =============================================================================
// LinkHeaderParser.swift
//
// RFC 5988 / RFC 8288 `Link` response-header parser.
//
// Canvas paginates every list endpoint and drives the cursor entirely from the
// `Link` header, e.g.
//
//   Link: <https://x.instructure.com/api/v1/courses?page=2&per_page=100>; rel="next",
//         <https://x.instructure.com/api/v1/courses?page=1&per_page=100>; rel="first",
//         <https://x.instructure.com/api/v1/courses?page=9&per_page=100>; rel="last"
//
// The awkward bits this parser has to survive:
//   * commas *inside* the target URL query string (`state[]=a,b`) — only the
//     angle brackets delimit the URI-reference, never a comma,
//   * a `rel` whose value is a space-separated list (`rel="next last"`),
//   * arbitrary whitespace around `;` and `,`,
//   * quoted parameter values with backslash escapes,
//   * multiple parameters per link-value (`; rel="next"; title="Page 2"`).
//
// Pure value code: no Foundation networking, fully `Sendable`, unit-testable in
// isolation.
// =============================================================================

// MARK: - LinkHeaderParser

public enum LinkHeaderParser: Sendable {

    /// One parsed `Link` header entry: a target URL plus its parameters.
    public struct Link: Sendable, Equatable {
        public var url: URL
        /// Lower-cased parameter names → raw (unquoted, unescaped) values.
        public var parameters: [String: String]

        public init(url: URL, parameters: [String: String]) {
            self.url = url
            self.parameters = parameters
        }

        /// The `rel` parameter split into individual relation types.
        /// `rel="next last"` → `["next", "last"]`.
        public var relations: [String] {
            guard let raw = parameters["rel"] else { return [] }
            return raw
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map { $0.lowercased() }
        }
    }

    // MARK: Primary API

    /// Parse a `Link` header into a `rel` → `URL` map.
    ///
    /// When the same relation type appears more than once the **first**
    /// occurrence wins (RFC 8288 §3.3). Relations are compared case-insensitively
    /// and returned lower-cased, so callers look up `result["next"]`,
    /// `result["last"]`, `result["prev"]`, `result["first"]`.
    ///
    /// - Parameters:
    ///   - header: the raw header field value (one or more link-values, comma
    ///     separated). Passing multiple `Link` headers already joined by `", "`
    ///     — the way `URLSession` collapses repeated headers — works unchanged.
    ///   - base: resolves relative URI-references. Canvas always sends absolute
    ///     URLs, but a spec-compliant parser must handle the relative form.
    public static func parse(_ header: String, relativeTo base: URL? = nil) -> [String: URL] {
        var map: [String: URL] = [:]
        for link in parseLinks(header, relativeTo: base) {
            let rels = link.relations.isEmpty ? [""] : link.relations
            for rel in rels where map[rel] == nil {
                map[rel] = link.url
            }
        }
        return map
    }

    /// Parse a `Link` header into the full ordered list of entries, parameters
    /// intact. Use this when you need `title`, `type`, or other link-params;
    /// most Canvas code only needs ``parse(_:relativeTo:)``.
    public static func parseLinks(_ header: String, relativeTo base: URL? = nil) -> [Link] {
        var links: [Link] = []
        let scalars = Array(header.unicodeScalars)
        let n = scalars.count
        var i = 0

        func skipWhitespace() {
            while i < n {
                let s = scalars[i]
                if s == " " || s == "\t" || s == "\n" || s == "\r" { i += 1 } else { break }
            }
        }

        while i < n {
            skipWhitespace()
            guard i < n else { break }

            // A link-value MUST start with a bracketed URI-reference. Anything
            // else is malformed; resync at the next top-level comma so one bad
            // entry cannot swallow the rest of the header.
            guard scalars[i] == "<" else {
                while i < n, scalars[i] != "," { i += 1 }
                if i < n { i += 1 }
                continue
            }
            i += 1 // consume '<'

            var uri = String.UnicodeScalarView()
            while i < n, scalars[i] != ">" {
                uri.append(scalars[i])
                i += 1
            }
            if i < n { i += 1 } // consume '>'
            let uriString = String(uri).trimmingCharacters(in: .whitespacesAndNewlines)

            // Parameters: `*( OWS ";" OWS param )` up to the next top-level ','.
            var params: [String: String] = [:]
            skipWhitespace()
            while i < n, scalars[i] == ";" {
                i += 1 // consume ';'
                skipWhitespace()

                var nameView = String.UnicodeScalarView()
                while i < n {
                    let s = scalars[i]
                    if s == "=" || s == ";" || s == "," { break }
                    nameView.append(s)
                    i += 1
                }
                let name = String(nameView)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()

                var value = ""
                if i < n, scalars[i] == "=" {
                    i += 1 // consume '='
                    skipWhitespace()
                    if i < n, scalars[i] == "\"" {
                        i += 1 // consume opening quote
                        var v = String.UnicodeScalarView()
                        while i < n, scalars[i] != "\"" {
                            if scalars[i] == "\\", i + 1 < n {
                                i += 1
                                v.append(scalars[i])
                                i += 1
                            } else {
                                v.append(scalars[i])
                                i += 1
                            }
                        }
                        if i < n { i += 1 } // consume closing quote
                        value = String(v)
                    } else {
                        var v = String.UnicodeScalarView()
                        while i < n, scalars[i] != ";", scalars[i] != "," {
                            v.append(scalars[i])
                            i += 1
                        }
                        value = String(v).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }

                if !name.isEmpty, params[name] == nil {
                    params[name] = value
                }
                skipWhitespace()
            }

            if i < n, scalars[i] == "," { i += 1 } // consume the separating comma

            guard !uriString.isEmpty else { continue }
            let resolved: URL? = {
                if let base {
                    return URL(string: uriString, relativeTo: base)?.absoluteURL
                }
                return URL(string: uriString)
            }()
            if let resolved {
                links.append(Link(url: resolved, parameters: params))
            }
        }

        return links
    }

    // MARK: Convenience

    /// Pull just the `rel="next"` cursor, the value pagination loops care about.
    public static func nextURL(from header: String?, relativeTo base: URL? = nil) -> URL? {
        guard let header else { return nil }
        return parse(header, relativeTo: base)["next"]
    }
}
