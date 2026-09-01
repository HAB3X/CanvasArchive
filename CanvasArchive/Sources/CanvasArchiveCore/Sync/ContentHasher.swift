//
//  ContentHasher.swift
//  CanvasArchiveCore
//
//  Stable content fingerprinting for the incremental-sync diff.
//
//  Canvas bumps `updated_at` on events that never touch the body a student
//  reads — grade postings, publish toggles, permission edits, course-level
//  churn on the syllabus. Diffing on timestamps alone therefore produces
//  "phantom updates" that re-download and re-localize unchanged material on
//  every run. The Python reference (`core/sync_manager.py::_is_canvas_newer`,
//  `secondary_content_sig`) solves this with a signature taken over the *raw
//  Canvas source fields*, computed once and compared on the next pass.
//
//  `ContentHasher` is the Swift equivalent. It canonicalizes a value so that
//  two representations that are *semantically* identical hash identically:
//
//    * URLs are stripped of Canvas session noise (`?verifier=`, `wrap=1`,
//      `access_token=`) and of absolute scheme+host prefixes, so the same
//      asset referenced through a signed URL one run and a bare path the next
//      still collapses to one hash.
//    * `data-api-endpoint` / `data-api-returntype` attributes that the Canvas
//      RCE sprays onto every link are removed.
//    * Whitespace is normalized (trailing run per line, collapsed interior
//      runs, unified newlines) so a reflowed-but-unchanged body is stable.
//
//  Everything here is pure and `Sendable`: no I/O, no shared mutable state,
//  deterministic output for a given input.
//

import Foundation
import CryptoKit

// MARK: - ContentHasher

/// Canonicalize + SHA-256 a JSON value or an HTML body so hashes stay stable
/// across syncs whenever the content is semantically unchanged.
public enum ContentHasher: Sendable {

    /// Unit separator woven between fields so `("ab", "c")` never collides with
    /// `("a", "bc")`. Matches the `\x1f` separator used by the Python
    /// `secondary_content_sig`.
    private static let fieldSeparator = "\u{1F}"

    // MARK: Entity field signature

    /// Signature over an ordered list of raw Canvas-side fields for a
    /// "secondary" entity (page, assignment, announcement, discussion, module
    /// item …). Feed it *source* values only — never locally rendered output —
    /// so the signature is independent of the HTML template, the viewer chrome
    /// version and any post-processing. `nil` and missing values normalize to
    /// the empty string so an absent field hashes stably.
    public static func signature(fields: [String?]) -> String {
        var hasher = SHA256()
        for field in fields {
            let normalized = normalizeScalar(field ?? "")
            hasher.update(data: Data(normalized.utf8))
            hasher.update(data: Data(fieldSeparator.utf8))
        }
        return Self.hexDigest(hasher.finalize())
    }

    /// Convenience overload for the common "some strings, some other Codable
    /// scalars" call site.
    public static func signature(_ parts: (any CustomStringConvertible)?...) -> String {
        signature(fields: parts.map { $0.map { String(describing: $0) } })
    }

    // MARK: HTML body hash

    /// SHA-256 of a normalized HTML body. Volatile Canvas decoration is removed
    /// first (see file header) so a body that only differs by a re-signed
    /// verifier token or an RCE attribute reshuffle hashes identically.
    public static func hashHTML(_ html: String) -> String {
        let canonical = canonicalizeHTML(html)
        return sha256Hex(canonical)
    }

    // MARK: JSON value hash

    /// SHA-256 of a canonicalized JSON payload: object keys sorted, arrays kept
    /// in order, scalars normalized, string values run through the same URL /
    /// whitespace scrubbing as HTML. Use for endpoints where no obvious set of
    /// "content fields" exists and the whole representation is the content.
    ///
    /// Returns a hash of the empty canonical form when the bytes are not valid
    /// JSON, so a malformed payload is at least self-consistent run to run.
    public static func hashJSON(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(
            with: data, options: [.fragmentsAllowed]
        ) else {
            return sha256Hex("")
        }
        return sha256Hex(canonicalJSONString(object))
    }

    /// As ``hashJSON(_:)`` but takes an already-parsed Foundation JSON value
    /// (`[String: Any]`, `[Any]`, `String`, `NSNumber`, `NSNull`).
    public static func hashJSONValue(_ object: Any) -> String {
        sha256Hex(canonicalJSONString(object))
    }

    // MARK: - Canonicalization primitives

    /// Public so callers can compare "what would be written" without hashing.
    public static func canonicalizeHTML(_ html: String) -> String {
        var s = html

        // 1. Drop absolute scheme+host prefixes: `https://x.instructure.com/`
        //    -> `/`. Keeps protocol-relative and already-relative links intact.
        s = replace(#"https?://[^/\s"'()<>]+/"#, in: s, with: "/")

        // 2. Strip Canvas session / rendering query noise from any URL-ish token.
        for pattern in volatileQueryPatterns {
            s = replace(pattern, in: s, with: "")
        }
        // A query string emptied to a bare "?" or left with a dangling
        // separator is itself noise.
        s = replace(#"\?(&|;)"#, in: s, with: "?")
        s = replace(#"\?(["'\s>])"#, in: s, with: "$1")

        // 3. Remove the Canvas RCE data-api-* attributes entirely.
        s = replace(#"\s+data-api-(returntype|endpoint)\s*=\s*("[^"]*"|'[^']*')"#, in: s, with: "")

        // 4. Normalize newlines, trailing whitespace per line, collapse blank
        //    runs and interior whitespace runs.
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
             .replacingOccurrences(of: "\r", with: "\n")
        s = replace(#"[ \t]+\n"#, in: s, with: "\n")
        s = replace(#"\n{3,}"#, in: s, with: "\n\n")
        s = replace(#"[ \t]{2,}"#, in: s, with: " ")

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Scalar normalization shared by ``signature(fields:)`` and JSON string
    /// values: same URL scrubbing as HTML, plus whitespace trimming.
    private static func normalizeScalar(_ value: String) -> String {
        var s = value
        s = replace(#"https?://[^/\s"'()<>]+/"#, in: s, with: "/")
        for pattern in volatileQueryPatterns {
            s = replace(pattern, in: s, with: "")
        }
        s = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        s = replace(#"[ \t]{2,}"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Deterministic string form of a Foundation JSON value.
    private static func canonicalJSONString(_ object: Any) -> String {
        switch object {
        case let dict as [String: Any]:
            let inner = dict.keys.sorted().map { key in
                "\(jsonQuote(key)):\(canonicalJSONString(dict[key]!))"
            }.joined(separator: ",")
            return "{\(inner)}"
        case let array as [Any]:
            return "[\(array.map(canonicalJSONString).joined(separator: ","))]"
        case is NSNull:
            return "null"
        case let number as NSNumber:
            return canonicalNumber(number)
        case let string as String:
            return jsonQuote(normalizeScalar(string))
        case let bool as Bool:
            return bool ? "true" : "false"
        default:
            return jsonQuote(normalizeScalar(String(describing: object)))
        }
    }

    /// `NSNumber` prints `1` as `1` and `1.0` as `1`; booleans come through as
    /// `0`/`1`. Disambiguate the boolean case and render integers without a
    /// trailing `.0` so `5` and `5.0` hash alike.
    private static func canonicalNumber(_ n: NSNumber) -> String {
        if CFGetTypeID(n) == CFBooleanGetTypeID() {
            return n.boolValue ? "true" : "false"
        }
        if n == n.intValue as NSNumber || floor(n.doubleValue) == n.doubleValue {
            return String(n.int64Value)
        }
        return String(n.doubleValue)
    }

    private static func jsonQuote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    // MARK: - Hash helpers

    private static func sha256Hex(_ string: String) -> String {
        hexDigest(SHA256.hash(data: Data(string.utf8)))
    }

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Regex helpers

    /// Canvas session / rendering parameters that change run to run without the
    /// underlying resource changing.
    private static let volatileQueryPatterns: [String] = [
        #"([?&])verifier=[^&"'\s>]*"#,
        #"([?&])wrap=1\b"#,
        #"([?&])access_token=[^&"'\s>]*"#,
        #"([?&])instfs_[^=]*=[^&"'\s>]*"#,
        #"([?&])download_frd=[01]\b"#,
        #"([?&])fd_cookie_set=[^&"'\s>]*"#,
        #"([?&])no_cache=[^&"'\s>]*"#
    ]

    /// `NSRegularExpression` wrapper. Patterns here are compile-time constants;
    /// a malformed one is a programmer error, so on the (impossible) failure we
    /// return the input unchanged rather than trap.
    private static func replace(_ pattern: String, in input: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}
