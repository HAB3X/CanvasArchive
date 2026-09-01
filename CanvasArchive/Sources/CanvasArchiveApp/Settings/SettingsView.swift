//
//  SettingsView.swift
//  CanvasArchiveApp
//
//  Account / Archive / Sync / Media settings. Media preferences bind straight to
//  `Archive.mediaPreferences` (a JSON-backed computed property on the model).
//

import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import CanvasArchiveCore

struct SettingsView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if let archive = env.currentArchiveRecord() {
                SettingsForm(archive: archive)
            } else {
                EmptyStateView(title: "No Archive Open",
                               message: "Open or create an archive to change its settings.",
                               systemImage: "externaldrive")
            }
        }
        .navigationTitle("Settings")
    }
}

// MARK: - Form

private struct SettingsForm: View {
    @Bindable var archive: Archive

    @Environment(AppEnvironment.self) private var env

    @AppStorage("auth.requireBiometrics") private var requireBiometrics = false
    @AppStorage("sync.autoSync") private var autoSync = false
    @AppStorage("sync.maxConcurrentDownloads") private var maxConcurrentDownloads = 4

    @State private var showAuthSheet = false
    @State private var showHelperImporter = false
    @State private var storageUsed: Int64?

    var body: some View {
        Form {
            accountSection
            archiveSection
            syncSection
            mediaSection
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showAuthSheet) {
            AuthSheet(defaultBaseURL: env.canvasBaseURL,
                      requireBiometrics: $requireBiometrics)
        }
        .task(id: env.archiveRoot) { await recomputeStorage() }
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        Section("Account") {
            LabeledContent("Institution", value: archive.canvasBaseURL)
            LabeledContent("Signed in as", value: archive.accountLabel)
            HStack {
                Text("Token")
                Spacer()
                if env.isAuthenticated {
                    Label("Stored in Keychain", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Palette.ok).labelStyle(.titleAndIcon).font(.callout)
                } else {
                    Label("Not signed in", systemImage: "xmark.seal")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            Toggle("Require Touch ID / password to use token", isOn: $requireBiometrics)
                .help("Applied the next time you sign in.")
            Button(env.isAuthenticated ? "Re-authenticate…" : "Sign In…") { showAuthSheet = true }
            if env.isAuthenticated {
                Button("Sign Out", role: .destructive) { env.signOut() }
            }
        }
    }

    // MARK: Archive

    @ViewBuilder private var archiveSection: some View {
        Section("Archive") {
            LabeledContent("Location") {
                Text(env.archiveRoot?.path(percentEncoded: false) ?? "—")
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Portable bookmark",
                           value: archive.exportBookmark == nil ? "Not set" : "Saved")
            LabeledContent("Storage used",
                           value: storageUsed.map(Format.bytes) ?? "Calculating…")
            if let root = env.archiveRoot {
                Button {
                    if !PlatformBridge.revealInFileBrowser(root) {
                        PlatformBridge.openInBrowser(root)
                    }
                } label: {
                    #if os(macOS)
                    Label("Reveal in Finder", systemImage: "folder")
                    #else
                    Label("Show Location", systemImage: "folder")
                    #endif
                }
            }
        }
    }

    // MARK: Sync

    @ViewBuilder private var syncSection: some View {
        Section {
            Toggle("Automatic daily sync", isOn: $autoSync)
                .help("Placeholder — background scheduling is not wired up yet.")
            Toggle("Keep superseded file revisions",
                   isOn: $archive.mediaPreferences.keepSupersededRevisions)
            Stepper("Max concurrent downloads: \(maxConcurrentDownloads)",
                    value: $maxConcurrentDownloads, in: 1...12)
        } header: {
            Text("Sync")
        } footer: {
            Text("Superseded revisions are kept alongside the current file so older links in your notes keep resolving.")
        }
    }

    // MARK: Media

    @ViewBuilder private var mediaSection: some View {
        Section {
            MediaPreferencesControls(prefs: $archive.mediaPreferences)

            #if os(macOS)
            LabeledContent("yt-dlp helper") {
                HStack {
                    Text(archive.mediaPreferences.ytdlpHelperPath.map { URL(filePath: $0).lastPathComponent } ?? "Not set")
                        .foregroundStyle(.secondary)
                    Button("Choose…") { showHelperImporter = true }
                    if archive.mediaPreferences.ytdlpHelperPath != nil {
                        Button("Clear") { archive.mediaPreferences.ytdlpHelperPath = nil }
                    }
                }
            }
            #endif
        } header: {
            Text("Media")
        } footer: {
            #if os(macOS)
            Text("Downloading YouTube video needs a `yt-dlp` executable. Selecting one requires the `com.apple.security.files.user-selected.executable` entitlement; for a sandboxed release build, bundle a signed copy in `Contents/Helpers/` and point here at that path instead.")
            #else
            Text("YouTube localization runs on macOS only. On iOS, streamed video is always kept as a link.")
            #endif
        }
        #if os(macOS)
        .fileImporter(isPresented: $showHelperImporter,
                      allowedContentTypes: [.unixExecutable, .executable],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                archive.mediaPreferences.ytdlpHelperPath = url.path(percentEncoded: false)
            }
        }
        #endif
    }

    // MARK: Storage

    private func recomputeStorage() async {
        guard let root = env.archiveRoot else { return }
        let size = await Task.detached(priority: .utility) { () -> Int64 in
            var total: Int64 = 0
            let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
            guard let e = FileManager.default.enumerator(at: root,
                                                         includingPropertiesForKeys: Array(keys)) else { return 0 }
            // `DirectoryEnumerator`'s Sequence iterator is unavailable in async
            // contexts; step it manually with `nextObject()`.
            while let url = e.nextObject() as? URL {
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isRegularFile == true {
                    total += Int64(values?.totalFileAllocatedSize ?? 0)
                }
            }
            return total
        }.value
        storageUsed = size
    }
}

// MARK: - Reusable media controls

/// Bound editor for a `MediaPreferences` value. Used by Settings (archive
/// default) and `CourseMediaOverrideView` (per-course override).
struct MediaPreferencesControls: View {
    @Binding var prefs: MediaPreferences

    private let heights = [360, 480, 720, 1080, 1440, 2160]

    var body: some View {
        Picker("YouTube video", selection: $prefs.youtube) {
            Text("Embed / link only").tag(YouTubeStrategy.embedLinkOnly)
            Text("Download & localize").tag(YouTubeStrategy.downloadAndLocalize)
        }

        Picker("Max video height", selection: $prefs.maxVideoHeight) {
            ForEach(heights, id: \.self) { h in Text("\(h)p").tag(h) }
        }
        .disabled(prefs.youtube == .embedLinkOnly)

        Toggle("Download Canvas media comments", isOn: $prefs.downloadCanvasMediaComments)

        Picker("External tools (LTI)", selection: $prefs.externalTools) {
            Text("Placeholder card + shortcut").tag(ExternalToolStrategy.placeholderCard)
            Text("Placeholder card only").tag(ExternalToolStrategy.placeholderOnly)
        }
    }
}

// MARK: - Auth sheet

/// Collects a Canvas Personal Access Token + institution URL and hands them to
/// `AppEnvironment.signIn`. The token is written straight to the Keychain and is
/// never persisted anywhere else.
private struct AuthSheet: View {
    let defaultBaseURL: URL?
    @Binding var requireBiometrics: Bool

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var baseURLString = ""
    @State private var token = ""
    @State private var error: String?

    private var baseURL: URL? {
        let s = baseURLString.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: s), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Institution") {
                    TextField("https://canvas.school.edu", text: $baseURLString)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                }
                Section {
                    SecureField("Personal Access Token", text: $token)
                } header: {
                    Text("Access Token")
                } footer: {
                    Text("Create one in Canvas under Account → Settings → New Access Token. Paste it here; it is stored only in your Keychain.")
                }
                Section {
                    Toggle("Require Touch ID / password to use this token", isOn: $requireBiometrics)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Sign In")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(baseURL == nil || token.isEmpty)
                }
            }
            .onAppear {
                if baseURLString.isEmpty {
                    baseURLString = defaultBaseURL?.absoluteString ?? "https://"
                }
            }
        }
        .frame(minWidth: 440, minHeight: 340)
    }

    private func save() {
        guard let baseURL else { return }
        do {
            try env.signIn(token: token, baseURL: baseURL, requireBiometrics: requireBiometrics)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
