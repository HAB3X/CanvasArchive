// =============================================================================
// Search/FTS5Index.swift
//
// The archive's full-text search, backed by SQLite FTS5 in its own database
// file (`<root>/search.sqlite`, i.e. ArchiveLayout.searchIndexURL) so it can be
// dropped and rebuilt without touching the relational store.
//
// TABLE
// -----
//   CREATE VIRTUAL TABLE docs USING fts5(
//       doc_id   UNINDEXED,   -- "page:slug" / "assignment:123" (IndexDocument.id)
//       course_id UNINDEXED,  -- Canvas course id, for the optional filter
//       kind     UNINDEXED,   -- "page" | "assignment" | "announcement" | ...
//       title,                -- indexed
//       body,                 -- indexed (plain text; caller strips HTML)
//       deeplink UNINDEXED,   -- archive-relative path to open on a hit
//       tokenize = 'porter unicode61 remove_diacritics 2'
//   );
//
// There is no external-content table: FTS5 stores the text itself, which keeps
// `upsert` a plain delete-then-insert and makes the file self-contained.
//
// RANKING: `bm25(docs)` (lower is better; surfaced verbatim as SearchHit.rank).
// SNIPPET: `snippet(docs, 4, '<b>', '</b>', '…', 12)` — column 4 is `body`.
// =============================================================================

import Foundation

// MARK: - FTS5Index

/// `actor` conformer to ``FullTextIndexing`` over a private FTS5 database.
public actor FTS5Index: FullTextIndexing {

    private let db: SQLiteConnection

    /// FTS5 column ordinal of `body`, used by `snippet()`.
    private static let bodyColumnIndex = 4

    private static let createTableSQL = """
    CREATE VIRTUAL TABLE IF NOT EXISTS docs USING fts5(
        doc_id UNINDEXED,
        course_id UNINDEXED,
        kind UNINDEXED,
        title,
        body,
        deeplink UNINDEXED,
        tokenize = 'porter unicode61 remove_diacritics 2'
    );
    """

    // MARK: Lifecycle

    /// Open (creating if needed) the FTS index at `url`.
    ///
    /// - Parameter url: Typically `ArchiveLayout.searchIndexURL`.
    public init(url: URL) async throws {
        self.db = try SQLiteConnection(path: url.path)
        try await db.execute(Self.createTableSQL)
    }

    /// In-memory index, for tests.
    public init(inMemory: Bool) async throws {
        precondition(inMemory)
        self.db = try SQLiteConnection(path: ":memory:")
        try await db.execute(Self.createTableSQL)
    }

    // MARK: FullTextIndexing

    /// Insert or replace `documents`, keyed by `doc_id`, in one transaction.
    public func upsert(_ documents: [IndexDocument]) async throws {
        guard !documents.isEmpty else { return }
        var statements: [SQLiteConnection.Statement] = []
        statements.reserveCapacity(documents.count * 2)
        for doc in documents {
            statements.append(.init(
                "DELETE FROM docs WHERE doc_id = ?;",
                [.text(doc.id)]
            ))
            statements.append(.init(
                """
                INSERT INTO docs (doc_id, course_id, kind, title, body, deeplink)
                VALUES (?, ?, ?, ?, ?, ?);
                """,
                [
                    .text(doc.id),
                    .integer(Int64(doc.courseCanvasID)),
                    .text(doc.kind),
                    .text(doc.title),
                    .text(doc.body),
                    .text(doc.deepLinkPath),
                ]
            ))
        }
        try await db.inTransaction(statements)
    }

    public func indexedIDs(withPrefix prefix: String) async throws -> Set<String> {
        let rows = try await db.query("SELECT doc_id FROM docs WHERE substr(doc_id, 1, ?) = ?;",
                                      [.integer(Int64(prefix.count)), .text(prefix)])
        return Set(rows.compactMap { $0.string(0) })
    }

    /// Delete rows by `doc_id`. Unknown ids are ignored.
    public func delete(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let statements = ids.map {
            SQLiteConnection.Statement("DELETE FROM docs WHERE doc_id = ?;", [.text($0)])
        }
        try await db.inTransaction(statements)
    }

    /// Full-text search.
    ///
    /// - Parameters:
    ///   - query: Raw user text. Each whitespace-separated term is quoted (so
    ///     FTS5 operators in the input are literal), `"quoted phrases"` are kept
    ///     as phrases, and a trailing `*` makes a term a prefix query.
    ///   - courseCanvasID: When non-nil, restrict to that course.
    ///   - limit: Maximum hits (`<= 0` yields an empty result).
    /// - Returns: Hits ordered best-first by `bm25`.
    public func search(_ query: String, courseCanvasID: Int?, limit: Int) async throws -> [SearchHit] {
        guard limit > 0 else { return [] }
        let match = Self.matchExpression(for: query)
        guard !match.isEmpty else { return [] }

        var sql = """
        SELECT doc_id,
               course_id,
               kind,
               title,
               snippet(docs, \(Self.bodyColumnIndex), '<b>', '</b>', '…', 12),
               deeplink,
               bm25(docs)
        FROM docs
        WHERE docs MATCH ?
        """
        var bindings: [SQLiteValue] = [.text(match)]

        if let courseCanvasID {
            sql += "\n  AND course_id = ?"
            bindings.append(.integer(Int64(courseCanvasID)))
        }
        sql += "\nORDER BY bm25(docs)\nLIMIT ?;"
        bindings.append(.integer(Int64(limit)))

        let rows = try await db.query(sql, bindings)
        return rows.map { row in
            SearchHit(
                id: row.string(0) ?? "",
                courseCanvasID: Int(row.int(1) ?? 0),
                kind: row.string(2) ?? "",
                title: row.string(3) ?? "",
                snippet: row.string(4) ?? "",
                rank: row.double(6) ?? 0,
                deepLinkPath: row.string(5) ?? ""
            )
        }
    }

    /// Drop and recreate the table — a clean slate for a full re-index.
    public func rebuild() async throws {
        try await db.execute("DROP TABLE IF EXISTS docs;")
        await db.flushStatementCache()
        try await db.execute(Self.createTableSQL)
    }

    // MARK: - Query building

    /// Turn raw user text into a safe FTS5 `MATCH` expression.
    ///
    /// Rules:
    ///   * `"…"` delimits a phrase, kept as a quoted FTS5 phrase.
    ///   * every other whitespace-separated run is one term, wrapped in double
    ///     quotes (inner `"` doubled) so any FTS5 syntax it contains is treated
    ///     as literal text — this is what makes the function injection-safe.
    ///   * a term ending in `*` becomes an FTS5 prefix query (`"term"*`).
    ///   * terms are joined with ` AND `.
    ///
    /// Returns `""` when the input has no usable terms (caller returns no hits).
    static func matchExpression(for raw: String) -> String {
        var terms: [String] = []
        let characters = Array(raw)
        var index = 0

        func quote(_ token: String) -> String {
            "\"" + token.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }

        while index < characters.count {
            let character = characters[index]

            if character == "\"" {
                // Phrase: consume to the next quote (or end of string).
                var cursor = index + 1
                var phrase = ""
                while cursor < characters.count, characters[cursor] != "\"" {
                    phrase.append(characters[cursor])
                    cursor += 1
                }
                let cleaned = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    terms.append(quote(cleaned))
                }
                index = cursor < characters.count ? cursor + 1 : cursor
            } else if character.isWhitespace {
                index += 1
            } else {
                var token = ""
                while index < characters.count,
                      !characters[index].isWhitespace,
                      characters[index] != "\"" {
                    token.append(characters[index])
                    index += 1
                }
                var prefix = false
                if token.hasSuffix("*") {
                    prefix = true
                    token.removeLast()
                }
                if !token.isEmpty {
                    terms.append(quote(token) + (prefix ? "*" : ""))
                }
            }
        }

        return terms.joined(separator: " AND ")
    }

    // MARK: - HTML → plain text

    /// Strip tags, `<script>`/`<style>`/comment blocks and HTML entities from
    /// `html`, collapsing whitespace. Callers use this to build
    /// ``IndexDocument/body``.
    nonisolated public func plainText(fromHTML html: String) -> String {
        Self.plainText(fromHTML: html)
    }

    /// Non-isolated static form of ``plainText(fromHTML:)``.
    nonisolated public static func plainText(fromHTML html: String) -> String {
        var text = html
        for pattern in [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?s)<!--.*?-->"#,
        ] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?s)<[^>]+>"#, with: " ", options: .regularExpression)
        text = decodeEntities(text)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let namedEntities: [String: String] = [
        "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'",
        "&nbsp;": " ", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…",
        "&rsquo;": "\u{2019}", "&lsquo;": "\u{2018}",
        "&ldquo;": "\u{201C}", "&rdquo;": "\u{201D}",
        "&times;": "×", "&amp;amp;": "&",
    ]

    private static func decodeEntities(_ input: String) -> String {
        var result = input
        for (entity, replacement) in namedEntities {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return decodeNumericEntities(result)
    }

    /// Replace `&#123;` and `&#x1F600;` character references.
    private static func decodeNumericEntities(_ input: String) -> String {
        guard input.contains("&#") else { return input }
        var output = ""
        var cursor = input.startIndex

        while cursor < input.endIndex {
            if input[cursor] == "&",
               let semicolon = input[cursor...].firstIndex(of: ";"),
               input.distance(from: cursor, to: semicolon) <= 12 {
                let inner = input[input.index(after: cursor)..<semicolon]
                if inner.first == "#" {
                    let digits = inner.dropFirst()
                    let scalarValue: UInt32?
                    if digits.first == "x" || digits.first == "X" {
                        scalarValue = UInt32(digits.dropFirst(), radix: 16)
                    } else {
                        scalarValue = UInt32(digits, radix: 10)
                    }
                    if let value = scalarValue, let scalar = Unicode.Scalar(value) {
                        output.unicodeScalars.append(scalar)
                        cursor = input.index(after: semicolon)
                        continue
                    }
                }
            }
            output.append(input[cursor])
            cursor = input.index(after: cursor)
        }
        return output
    }
}
