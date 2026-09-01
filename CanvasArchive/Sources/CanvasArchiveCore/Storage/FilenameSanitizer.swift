// =============================================================================
// Storage/FilenameSanitizer.swift
//
// Deterministic, cross-platform filename hardening for the on-disk archive.
//
// Every path component that reaches the filesystem is derived from Canvas data
// (course codes, page titles, uploaded file names, teacher-curated folder
// paths). Those strings routinely contain characters that are illegal or
// hostile on one of the three filesystems the archive has to survive on:
//
//   * POSIX (APFS / ext4 / …) forbids only `/` and NUL, but tolerates a lot of
//     material that later breaks tooling.
//   * HFS+ historically treated `:` as the path separator.
//   * Windows / NTFS / exFAT (the archive is a portable folder — it gets
//     copied to USB sticks and network shares) forbids `\ / : ? * | " < >`,
//     control characters, trailing dots and spaces, and a set of reserved
//     device names (CON, PRN, …) in ANY directory.
//
// This type is the ONE place that knowledge lives. It is a pure, caseless
// `enum` used as a namespace: no state, `Sendable`, and every function is a
// deterministic mapping from input string to output string. The same input
// always yields the same output, on every platform, so an archive produced on
// macOS resolves to the identical layout when re-opened on Windows.
//
// Truncation is measured in UTF-8 **bytes** (the ceiling ext4 imposes, 255),
// never Swift `Character`s, and never splits a grapheme cluster. When a name is
// shortened, the first 8 hex digits of the SHA-256 of the *original* string are
// appended so two long names that share a 255-byte prefix stay distinct.
// =============================================================================

import Foundation
import CryptoKit

/// Namespace of pure, deterministic filename-sanitisation helpers.
///
/// - Important: All members are `static`; there is nothing to instantiate.
/// - Note: Sanitisation is idempotent — `sanitizeComponent(sanitizeComponent(x))`
///   equals `sanitizeComponent(x)` for every `x`.
public enum FilenameSanitizer: Sendable {

    // MARK: - Tunables

    /// Hard ceiling for a single path component, in UTF-8 bytes.
    ///
    /// 255 is the `NAME_MAX` of every filesystem the archive targets (APFS,
    /// HFS+, ext4, NTFS, exFAT). NTFS/APFS actually count UTF-16 code units,
    /// but 255 **bytes** is a strict subset of 255 UTF-16 code units for any
    /// string, so a byte budget is safe on all of them.
    public static let maxComponentBytes = 255

    /// Substituted for a component that sanitises down to nothing.
    public static let emptyReplacement = "untitled"

    /// Length in bytes of the disambiguating suffix `-<8 hex>` added on truncation.
    private static let hashSuffixByteCount = 9   // "-" + 8 hex chars

    // MARK: - Character tables

    /// Characters replaced with `_`: POSIX, HFS and Windows path-reserved punctuation.
    private static let reservedScalars: Set<Unicode.Scalar> =
        Set("/\\:?*|\"<>".unicodeScalars)

    /// Windows reserved device names (case-insensitive, with or without an extension).
    private static let reservedDeviceNames: Set<String> = {
        var names: Set<String> = ["CON", "PRN", "AUX", "NUL"]
        for n in 1...9 {
            names.insert("COM\(n)")
            names.insert("LPT\(n)")
        }
        return names
    }()

    // MARK: - Public API

    /// Sanitise a single path component (no `/` or `\` — those are treated as
    /// literal reserved characters and replaced, not as separators).
    ///
    /// Pipeline (each step is deterministic):
    /// 1. NFC normalisation, so visually identical names hash and compare equal.
    /// 2. Unicode whitespace (tab, NBSP, line separators, …) folded to a plain
    ///    ASCII space; other control characters `U+0000…U+001F` and `U+007F`
    ///    are dropped.
    /// 3. Path-reserved punctuation `/ \ : ? * | " < >` replaced with `_`.
    /// 4. Runs of spaces collapsed to one; leading/trailing spaces removed.
    /// 5. Leading and trailing `.` removed (Windows-hostile, and `.`/`..` are
    ///    filesystem-significant).
    /// 6. Reserved device names (`CON`, `COM3`, `NUL.txt`, …) get a `_`
    ///    appended to their stem.
    /// 7. If the result exceeds `maxComponentBytes` UTF-8 bytes it is truncated
    ///    on a grapheme boundary, the extension is preserved, and `-<8 hex of
    ///    SHA-256(original)>` is inserted before the extension.
    ///
    /// - Parameter raw: The untrusted component string.
    /// - Returns: A component that is safe to `mkdir`/`create` on APFS, HFS+,
    ///   ext4, NTFS and exFAT. Never empty.
    public static func sanitizeComponent(_ raw: String) -> String {
        // 1. Canonical composition.
        let normalized = raw.precomposedStringWithCanonicalMapping

        // 2 + 3. Scalar-level scrub.
        var scrubbed = String.UnicodeScalarView()
        scrubbed.reserveCapacity(normalized.unicodeScalars.count)
        for u in normalized.unicodeScalars {
            if u.properties.isWhitespace {
                scrubbed.append(" ")
            } else if u.value < 0x20 || u.value == 0x7F {
                continue                         // strip remaining control chars
            } else if reservedScalars.contains(u) {
                scrubbed.append("_")
            } else {
                scrubbed.append(u)
            }
        }

        // 4. Collapse + trim spaces.
        var result = String(String(scrubbed)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " "))

        // 5. Strip leading/trailing dots (and any space a dot-strip re-exposes).
        while let f = result.first, f == "." { result.removeFirst() }
        while let l = result.last, l == "." || l == " " { result.removeLast() }

        // Empty after scrubbing → deterministic fallback.
        if result.isEmpty {
            result = emptyReplacement
        }

        // 6. Reserved device names.
        let (stem, ext) = splitExtension(result)
        if reservedDeviceNames.contains(stem.uppercased()) {
            result = stem + "_" + ext
        }

        // 7. Byte-budget truncation, extension- and grapheme-preserving.
        if result.utf8.count > maxComponentBytes {
            result = truncate(result, toBytes: maxComponentBytes, hashingOriginal: raw)
        }

        return result
    }

    /// Sanitise a `/`- or `\`-separated relative path, component by component.
    ///
    /// `.` and `..` segments are **dropped**, never emitted — this function can
    /// only ever produce a path that stays at or below its notional root, so it
    /// is safe to join onto the archive root. The result is always
    /// POSIX-separated (`/`) and never absolute (no leading `/`).
    ///
    /// - Parameter raw: A relative path such as `"Lectures/Week 3/notes.pdf"` or
    ///   a Windows-style `"Lectures\\Week 3\\notes.pdf"`.
    /// - Returns: A `/`-joined, per-component-sanitised relative path. May be
    ///   empty if `raw` contained no usable segments.
    public static func sanitizePath(_ raw: String) -> String {
        raw.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }
            .map(sanitizeComponent)
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    /// Resolve a desired component against a set of names already claimed in the
    /// same directory, appending ` (2)`, ` (3)`, … until it is unique.
    ///
    /// Comparison is case-insensitive because the archive must behave the same
    /// on case-insensitive volumes (default APFS, NTFS) as on case-sensitive
    /// ones. The disambiguated candidate is re-checked against
    /// `maxComponentBytes`; if adding the suffix would overflow, the stem is
    /// trimmed on a grapheme boundary first.
    ///
    /// - Parameters:
    ///   - desired: The wanted component (sanitised internally, so callers may
    ///     pass a raw string).
    ///   - taken: The set of components already present in the target directory.
    /// - Returns: A sanitised component not present (case-insensitively) in
    ///   `taken`.
    public static func uniqueName(_ desired: String, in taken: Set<String>) -> String {
        let base = sanitizeComponent(desired)
        let takenLower = Set(taken.map { $0.lowercased() })
        if !takenLower.contains(base.lowercased()) { return base }

        let (stem, ext) = splitExtension(base)
        var counter = 2
        while true {
            let suffix = " (\(counter))"
            var candidateStem = stem
            var candidate = candidateStem + suffix + ext
            if candidate.utf8.count > maxComponentBytes {
                let budget = maxComponentBytes - ext.utf8.count - suffix.utf8.count
                candidateStem = clamp(stem, toBytes: max(1, budget))
                candidate = candidateStem + suffix + ext
            }
            if !takenLower.contains(candidate.lowercased()) { return candidate }
            counter += 1
            if counter > 100_000 {
                // Pathological: fall back to a hash so the loop always terminates.
                return candidateStem + "-" + shortHash(of: desired + "#\(counter)") + ext
            }
        }
    }

    // MARK: - Internals

    /// Split a component into `(stem, extension)` where `extension` includes its
    /// leading dot, or `("", "")`-style `(component, "")` when there is no
    /// plausible extension.
    ///
    /// A dot only counts as an extension delimiter when it is not the first
    /// character and the trailing segment is 1…20 characters with no spaces —
    /// enough for `.tar.gz`-style compound suffixes to lose only the last part,
    /// while `"Dr. Smith notes"` keeps its whole name.
    static func splitExtension(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return (name, "")
        }
        let extBody = name[name.index(after: dot)...]
        if (1...20).contains(extBody.count) && !extBody.contains(" ") {
            return (String(name[..<dot]), String(name[dot...]))
        }
        return (name, "")
    }

    /// Truncate `name` to at most `limit` UTF-8 bytes, preserving the extension,
    /// never splitting a grapheme cluster, and inserting `-<8 hex>` (derived
    /// from `original`) before the extension so the result stays unique.
    static func truncate(_ name: String, toBytes limit: Int, hashingOriginal original: String) -> String {
        let hash = "-" + shortHash(of: original)                 // hashSuffixByteCount bytes
        let (stem, ext) = splitExtension(name)
        let extBytes = ext.utf8.count

        // Room for the stem once the extension and hash are accounted for.
        let stemBudget = limit - extBytes - hash.utf8.count
        if stemBudget >= 1 {
            var trimmed = clamp(stem, toBytes: stemBudget)
            while let last = trimmed.last, last == " " || last == "." { trimmed.removeLast() }
            return trimmed + hash + ext
        }

        // Extension alone is too large to keep — treat the whole thing as a
        // stem and just fit `<clamped><hash>`.
        let wholeBudget = max(1, limit - hash.utf8.count)
        return clamp(name, toBytes: wholeBudget) + hash
    }

    /// Longest grapheme-boundary prefix of `s` whose UTF-8 encoding is `<= limit`
    /// bytes.
    static func clamp(_ s: String, toBytes limit: Int) -> String {
        if s.utf8.count <= limit { return s }
        var out = ""
        var used = 0
        for character in s {
            let size = String(character).utf8.count
            if used + size > limit { break }
            out.append(character)
            used += size
        }
        return out
    }

    /// First 8 hex characters of `SHA-256(utf8(value))`. Deterministic and
    /// stable across platforms and Swift versions.
    static func shortHash(of value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        var hex = ""
        hex.reserveCapacity(16)
        for byte in digest.prefix(4) {
            hex.append(String(format: "%02x", byte))
        }
        return hex
    }
}
