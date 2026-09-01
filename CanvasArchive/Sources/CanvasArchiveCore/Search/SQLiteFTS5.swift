// =============================================================================
// Search/SQLiteFTS5.swift
//
// A minimal SQLite3 C-API wrapper, just enough to drive the FTS5 full-text
// index (see FTS5Index.swift). No ORM, no schema migration engine, no result
// mapping beyond a typed value enum.
//
// Design:
//   * `actor SQLiteConnection` owns the `sqlite3 *` handle. All access is
//     serialised by actor isolation, so the connection is opened
//     `SQLITE_OPEN_NOMUTEX` (SQLite's own mutex is redundant) and is `Sendable`
//     for free.
//   * Statements are prepared once and cached by SQL text, then `reset` +
//     `clear_bindings` on reuse.
//   * `busy_timeout` and WAL are set at open time so a concurrent reader (the
//     app) and writer (a sync run) do not trip over each other.
// =============================================================================

import Foundation
import SQLite3

// SQLite wants to know whether the bytes it is handed for a bound TEXT/BLOB may
// be freed after the call returns. `SQLITE_TRANSIENT` tells it to copy them.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Errors

/// A SQLite result code plus the connection's last error message.
public struct SQLiteError: Error, Sendable, CustomStringConvertible {
    public let code: Int32
    public let message: String

    public var description: String { "SQLite error \(code): \(message)" }
}

// MARK: - Value type

/// A single bindable / column value. Mirrors SQLite's five storage classes.
public enum SQLiteValue: Sendable, Equatable {
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
    case null

    // Ergonomic constructors.
    public init(_ value: Int)    { self = .integer(Int64(value)) }
    public init(_ value: Int64)  { self = .integer(value) }
    public init(_ value: Double) { self = .real(value) }
    public init(_ value: String) { self = .text(value) }
    public init(_ value: Data)   { self = .blob(value) }
    public init(_ value: Bool)   { self = .integer(value ? 1 : 0) }

    /// Optional-forwarding: `nil` becomes `.null`.
    public init(_ value: String?) { self = value.map(SQLiteValue.text) ?? .null }
    public init(_ value: Int?)    { self = value.map { .integer(Int64($0)) } ?? .null }

    // Loose readers — accept integer/real interchangeably where sensible.
    public var stringValue: String? { if case .text(let s) = self { return s }; return nil }
    public var int64Value: Int64? {
        switch self {
        case .integer(let i): return i
        case .real(let d):    return Int64(d)
        default:              return nil
        }
    }
    public var doubleValue: Double? {
        switch self {
        case .real(let d):    return d
        case .integer(let i): return Double(i)
        default:              return nil
        }
    }
    public var dataValue: Data? { if case .blob(let d) = self { return d }; return nil }
    public var isNull: Bool { self == .null }
}

// MARK: - Row

/// One result row: positional values plus typed accessors.
public struct SQLiteRow: Sendable {
    public let values: [SQLiteValue]

    public subscript(_ index: Int) -> SQLiteValue { values[index] }

    public func string(_ index: Int) -> String? { values[index].stringValue }
    public func int(_ index: Int) -> Int64?     { values[index].int64Value }
    public func double(_ index: Int) -> Double? { values[index].doubleValue }
    public func data(_ index: Int) -> Data?     { values[index].dataValue }
}

// MARK: - Connection

/// A serialised SQLite connection. One per database file.
public actor SQLiteConnection {

    /// A statement plus its positional bindings, for `inTransaction(_:)`.
    public struct Statement: Sendable {
        public let sql: String
        public let bindings: [SQLiteValue]
        public init(_ sql: String, _ bindings: [SQLiteValue] = []) {
            self.sql = sql
            self.bindings = bindings
        }
    }

    /// Owns the raw `sqlite3 *` and the prepared-statement cache. A reference
    /// type so its cleanup lives in a *plain* `deinit` (an actor's own
    /// `deinit` is nonisolated and may not touch non-`Sendable` isolated
    /// state under strict concurrency). `@unchecked Sendable` is sound: the box
    /// is `private let`, created in `init`, and every access is funnelled
    /// through `SQLiteConnection`'s actor isolation.
    private final class Handle: @unchecked Sendable {
        var db: OpaquePointer?
        var statementCache: [String: OpaquePointer] = [:]

        init(_ db: OpaquePointer?) { self.db = db }

        deinit {
            for (_, stmt) in statementCache {
                sqlite3_finalize(stmt)
            }
            if let db {
                sqlite3_close_v2(db)
            }
        }
    }

    private let handle: Handle

    /// The raw connection pointer (isolated access only).
    private var db: OpaquePointer? { handle.db }

    // MARK: Lifecycle

    /// Open (and by default create) the database at `path`.
    ///
    /// - Parameters:
    ///   - path: Filesystem path. Pass `":memory:"` for a scratch database.
    ///   - readOnly: Open `SQLITE_OPEN_READONLY` and skip the write pragmas.
    /// - Throws: ``SQLiteError`` if the handle cannot be opened.
    public init(path: String, readOnly: Bool = false) throws {
        var handle: OpaquePointer?
        var flags: Int32 = SQLITE_OPEN_NOMUTEX
        if readOnly {
            flags |= SQLITE_OPEN_READONLY
        } else {
            flags |= SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        }

        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            sqlite3_close_v2(handle)
            throw SQLiteError(code: rc, message: message)
        }
        self.handle = Handle(handle)

        sqlite3_busy_timeout(handle, 5_000)
        sqlite3_extended_result_codes(handle, 1)

        if !readOnly {
            // `init` runs in a nonisolated context, so it cannot call the
            // actor-isolated `execUnprepared`; use the static form on the raw
            // handle instead.
            do {
                try Self.exec(handle, "PRAGMA journal_mode=WAL;")
                try Self.exec(handle, "PRAGMA synchronous=NORMAL;")
                try Self.exec(handle, "PRAGMA foreign_keys=ON;")
                try Self.exec(handle, "PRAGMA temp_store=MEMORY;")
            } catch {
                sqlite3_close_v2(handle)
                self.handle.db = nil
                throw error
            }
        }
    }

    // MARK: Statement execution

    /// Run one or more semicolon-separated statements with no bindings and no
    /// result rows (DDL, PRAGMA, `BEGIN`/`COMMIT`).
    public func execute(_ sql: String) throws {
        try execUnprepared(sql)
    }

    /// Run a single parameterised statement that returns no rows.
    ///
    /// - Returns: `sqlite3_changes` — rows inserted/updated/deleted.
    @discardableResult
    public func run(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int {
        let stmt = try prepared(sql)
        try bind(stmt, bindings)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            let error = currentError(rc)
            sqlite3_reset(stmt)
            throw error
        }
        sqlite3_reset(stmt)
        return Int(sqlite3_changes(db))
    }

    /// Run a parameterised query and collect every row.
    public func query(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> [SQLiteRow] {
        let stmt = try prepared(sql)
        try bind(stmt, bindings)
        defer { sqlite3_reset(stmt) }

        let columnCount = Int(sqlite3_column_count(stmt))
        var rows: [SQLiteRow] = []

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var values: [SQLiteValue] = []
                values.reserveCapacity(columnCount)
                for column in 0..<Int32(columnCount) {
                    values.append(columnValue(stmt, column))
                }
                rows.append(SQLiteRow(values: values))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw currentError(rc)
            }
        }
        return rows
    }

    /// Run a parameterised query, invoking `handler` for each row as it is
    /// stepped (no full-result buffering).
    public func forEachRow(
        _ sql: String,
        _ bindings: [SQLiteValue] = [],
        _ handler: (SQLiteRow) -> Void
    ) throws {
        let stmt = try prepared(sql)
        try bind(stmt, bindings)
        defer { sqlite3_reset(stmt) }

        let columnCount = Int(sqlite3_column_count(stmt))
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var values: [SQLiteValue] = []
                values.reserveCapacity(columnCount)
                for column in 0..<Int32(columnCount) {
                    values.append(columnValue(stmt, column))
                }
                handler(SQLiteRow(values: values))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw currentError(rc)
            }
        }
    }

    /// Execute `statements` inside a single `BEGIN IMMEDIATE` … `COMMIT`.
    /// Rolls back and rethrows on the first failure.
    public func inTransaction(_ statements: [Statement]) throws {
        try execUnprepared("BEGIN IMMEDIATE;")
        do {
            for statement in statements {
                try run(statement.sql, statement.bindings)
            }
            try execUnprepared("COMMIT;")
        } catch {
            try? execUnprepared("ROLLBACK;")
            throw error
        }
    }

    /// `sqlite3_last_insert_rowid`.
    public var lastInsertRowID: Int64 {
        db.map { sqlite3_last_insert_rowid($0) } ?? 0
    }

    /// Drop every cached prepared statement (call after DDL that invalidates them,
    /// e.g. dropping and recreating a table).
    public func flushStatementCache() {
        for (_, stmt) in handle.statementCache {
            sqlite3_finalize(stmt)
        }
        handle.statementCache.removeAll(keepingCapacity: true)
    }

    // MARK: - Private

    private func execUnprepared(_ sql: String) throws {
        try Self.exec(db, sql)
    }

    /// Isolation-free `sqlite3_exec`, callable from `init` and from actor code.
    private static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        defer { sqlite3_free(errorPointer) }
        guard rc == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) }
                ?? (db.map { String(cString: sqlite3_errmsg($0)) } ?? "exec failed")
            throw SQLiteError(code: rc, message: message)
        }
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let cached = handle.statementCache[sql] {
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
            return cached
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw currentError(rc)
        }
        handle.statementCache[sql] = stmt
        return stmt
    }

    private func bind(_ stmt: OpaquePointer, _ values: [SQLiteValue]) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .integer(let n):
                rc = sqlite3_bind_int64(stmt, index, n)
            case .real(let d):
                rc = sqlite3_bind_double(stmt, index, d)
            case .text(let s):
                rc = sqlite3_bind_text(stmt, index, s, -1, SQLITE_TRANSIENT)
            case .blob(let data):
                rc = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
                }
            case .null:
                rc = sqlite3_bind_null(stmt, index)
            }
            guard rc == SQLITE_OK else { throw currentError(rc) }
        }
    }

    private func columnValue(_ stmt: OpaquePointer, _ column: Int32) -> SQLiteValue {
        switch sqlite3_column_type(stmt, column) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(stmt, column))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(stmt, column))
        case SQLITE_TEXT:
            if let cString = sqlite3_column_text(stmt, column) {
                return .text(String(cString: cString))
            }
            return .text("")
        case SQLITE_BLOB:
            if let bytes = sqlite3_column_blob(stmt, column) {
                let count = Int(sqlite3_column_bytes(stmt, column))
                return .blob(Data(bytes: bytes, count: count))
            }
            return .blob(Data())
        default:
            return .null
        }
    }

    private func currentError(_ rc: Int32) -> SQLiteError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
        return SQLiteError(code: rc, message: message)
    }
}
