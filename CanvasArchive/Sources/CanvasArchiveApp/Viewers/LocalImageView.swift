//
//  LocalImageView.swift
//  CanvasArchiveApp
//
//  Renders an image from a file already on disk in the archive (course
//  banners, anything else that isn't HTML). `Image(nsImage:)`/`Image(uiImage:)`
//  rather than `AsyncImage`, which only knows how to fetch `http(s)` URLs.
//

import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct LocalImageView: View {
    let url: URL?

    var body: some View {
        content
    }

    @ViewBuilder private var content: some View {
        #if os(macOS)
        if let url, let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable()
        } else {
            Color.clear
        }
        #else
        if let url, let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
            Image(uiImage: image).resizable()
        } else {
            Color.clear
        }
        #endif
    }
}
