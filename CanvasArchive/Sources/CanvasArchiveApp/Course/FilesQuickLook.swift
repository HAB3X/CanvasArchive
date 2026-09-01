//
//  FilesQuickLook.swift
//  CanvasArchiveApp
//
//  Finder-style spacebar Quick Look for the files list. macOS only: selecting a
//  file row and pressing the space bar toggles a `QLPreviewPanel` over the
//  archive's local copy of the file. iOS already previews on tap, so nothing
//  here is compiled there.
//

#if os(macOS)
import AppKit
@preconcurrency import Quartz

/// Drives the shared `QLPreviewPanel` from an in-memory list of local file URLs.
/// A single shared instance is enough — only one Quick Look panel exists.
@MainActor
final class FilesQuickLookController: NSObject {
    static let shared = FilesQuickLookController()

    fileprivate var items: [URL] = []

    /// Show the panel for `urls` (missing files are dropped), positioned at
    /// `index`. If the panel is already up it just reloads.
    func present(_ urls: [URL], startingAt index: Int = 0) {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        items = existing
        panel.dataSource = self
        if panel.isVisible {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        panel.currentPreviewItemIndex = max(0, min(index, existing.count - 1))
    }

    /// Space-bar behaviour: open if closed, dismiss if already showing.
    func toggle(_ urls: [URL], startingAt index: Int = 0) {
        if let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
        } else {
            present(urls, startingAt: index)
        }
    }
}

extension FilesQuickLookController: QLPreviewPanelDataSource {
    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!,
                                  previewItemAt index: Int) -> QLPreviewItem! {
        let url: URL? = MainActor.assumeIsolated {
            items.indices.contains(index) ? items[index] : nil
        }
        return url.map { $0 as NSURL }
    }
}
#endif
