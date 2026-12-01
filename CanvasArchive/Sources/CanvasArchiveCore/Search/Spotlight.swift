// =============================================================================
// Search/Spotlight.swift
//
// An OPTIONAL, secondary ``FullTextIndexing`` conformer that pushes the same
// documents into Core Spotlight so archived material is findable from the OS
// search UI (Spotlight on macOS, the search field on iOS).
//
// It is deliberately not the primary index:
//   * `search(_:courseCanvasID:limit:)` returns `[]` — Spotlight surfaces hits
//     through the system UI and (on iOS) `NSUserActivity` continuation, not
//     through an app-owned query here. Callers that need in-app results use
//     ``FTS5Index``.
//   * indexing is best-effort: if Spotlight indexing is unavailable the calls
//     no-op rather than throw.
//
// Wrapped in `#if canImport(CoreSpotlight)` so the package still builds on
// platforms without it.
// =============================================================================

#if canImport(CoreSpotlight)

import Foundation
import CoreSpotlight

#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Mirrors ``IndexDocument``s into Core Spotlight. Value type, `Sendable`.
public struct CoreSpotlightIndexer: FullTextIndexing {

    /// Domain identifier grouping every item from one archive, so `rebuild()`
    /// can clear exactly this archive's entries.
    public let domainIdentifier: String

    /// - Parameter domainIdentifier: A stable per-archive string (e.g. the
    ///   `Archive.id` UUID string).
    public init(domainIdentifier: String = "app.canvasarchive.archive") {
        self.domainIdentifier = domainIdentifier
    }

    // MARK: FullTextIndexing

    public func upsert(_ documents: [IndexDocument]) async throws {
        guard CSSearchableIndex.isIndexingAvailable(), !documents.isEmpty else { return }

        let items: [CSSearchableItem] = documents.map { document in
            let attributes = Self.makeAttributeSet()
            attributes.title = document.title
            attributes.textContent = document.body
            attributes.contentDescription = String(document.body.prefix(400))
            // Archive-relative path to open on selection.
            attributes.relatedUniqueIdentifier = document.deepLinkPath
            attributes.keywords = [document.kind]

            return CSSearchableItem(
                uniqueIdentifier: document.id,
                domainIdentifier: domainIdentifier,
                attributeSet: attributes
            )
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            CSSearchableIndex.default().indexSearchableItems(items) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    public func delete(ids: [String]) async throws {
        guard CSSearchableIndex.isIndexingAvailable(), !ids.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: ids) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Always `[]` — see the file header.
    public func search(_ query: String, courseCanvasID: Int?, limit: Int) async throws -> [SearchHit] {
        []
    }

    /// Spotlight can't list what it holds. The sync engine uses `FTS5Index`;
    /// this says so instead of claiming an empty index.
    public func indexedIDs(withPrefix prefix: String) async throws -> Set<String> {
        throw CanvasAPIError.transport(underlying: "Spotlight can't list its entries")
    }

    public func rebuild() async throws {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domainIdentifier]) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Private

    private static func makeAttributeSet() -> CSSearchableItemAttributeSet {
        #if canImport(UniformTypeIdentifiers)
        return CSSearchableItemAttributeSet(contentType: .plainText)
        #else
        return CSSearchableItemAttributeSet(itemContentType: "public.plain-text")
        #endif
    }
}

#endif
