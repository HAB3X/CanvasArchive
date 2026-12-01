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
#if os(macOS)
import AppKit
#endif

struct SettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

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
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

// MARK: - Form

private struct SettingsForm: View {
    @Bindable var archive: Archive

    @Environment(AppEnvironment.self) private var env

    @AppStorage("auth.requireBiometrics") private var requireBiometrics = false
    @AppStorage(DailySyncSchedule.enabledKey) private var autoSync = false
    @AppStorage(DailySyncSchedule.hourKey) private var dailySyncHour = 7
    @State private var dailySyncProblem: String?
    @AppStorage("sync.maxConcurrentDownloads") private var maxConcurrentDownloads = 4

    @State private var showAuthSheet = false
    @State private var showHelperImporter = false
    @State private var storageUsed: Int64?
    #if os(macOS)
    @State private var isExporting = false
    @State private var exportError: String?
    #endif

    #if os(macOS)
    @AppStorage(MenuBarPreference.key) private var showMenuBarIcon = false
    #endif
    @AppStorage("app.appearance") private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(GradeCountryPreference.key) private var gradeCountryRaw = GradeCountry.australia.rawValue
    @AppStorage(TermSystemPreference.systemKey) private var termSystemRaw = TermSystem.trimester.rawValue
    @AppStorage(TermSystemPreference.weeksKey) private var termWeeks = TermSystem.trimester.defaultWeeks
    @AppStorage(TermSystemPreference.advancedKey) private var advancedTermMode = false

    var body: some View {
        Form {
            appearanceSection
            termsSection
            accountSection
            archiveSection
            syncSection
            mediaSection
            SyncSetupsSection(archive: archive)
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showAuthSheet) {
            AuthSheet(defaultBaseURL: env.canvasBaseURL,
                      requireBiometrics: $requireBiometrics)
        }
        .task(id: env.archiveRoot) { await recomputeStorage() }
    }

    // MARK: Appearance

    @ViewBuilder private var appearanceSection: some View {
        Section("Appearance") {
            Picker("Theme", selection: $appearanceRaw) {
                ForEach(AppAppearance.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            #if os(macOS)
            Toggle("Show in the menu bar", isOn: $showMenuBarIcon)
                .help("Sync progress, Sync Now and Open CanvasArchive from the menu bar.")
            #endif
        }

        Section {
            Picker("Grading scale", selection: $gradeCountryRaw) {
                ForEach(GradeCountry.allCases) { Text($0.displayName).tag($0.rawValue) }
            }
        } header: {
            Text("Grades")
        } footer: {
            Text("Controls how course/GPA/WAM percentages are converted to a letter grade or classification everywhere in the app. These conversions are estimates — every institution tweaks its own bands, so treat this as a guide, not your official transcript figure.")
        }
    }

    // MARK: Terms

    @ViewBuilder private var termsSection: some View {
        Section {
            Picker("Term system", selection: $termSystemRaw) {
                ForEach(TermSystem.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .onChange(of: termSystemRaw) { _, newValue in
                if let system = TermSystem(rawValue: newValue) { termWeeks = system.defaultWeeks }
            }
            Stepper(value: $termWeeks, in: 4...26) {
                LabeledContent("Length") { Text("\(termWeeks) weeks") }
            }
            Toggle("Advanced: exact dates per term/course", isOn: $advancedTermMode)
            if advancedTermMode {
                NavigationLink {
                    TermDatesView()
                } label: {
                    Label("Manage Term Dates", systemImage: "calendar.badge.clock")
                }
            }
        } header: {
            Text("Academic Terms")
        } footer: {
            Text("Used to work out when a course has finished, since Canvas often doesn't set a course end date itself. Without Advanced mode, a course's end is estimated as its start date plus this length. Turn on Advanced mode to set exact dates instead — per term here, or per individual course from its ••• menu.")
        }
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        Section("Account") {
            Button(env.isAuthenticated ? "Re-authenticate…" : "Sign In…") { showAuthSheet = true }
                .font(.body.weight(.semibold))
            LabeledContent("Institution", value: archive.canvasBaseURL)
            LabeledContent("Signed in as", value: archive.accountLabel)
            HStack {
                Text("Credential")
                Spacer()
                if env.isAuthenticated {
                    Label("Stored in Keychain", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Palette.ok).labelStyle(.titleAndIcon).font(.callout)
                } else {
                    Label("Not signed in", systemImage: "xmark.seal")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            if env.isAuthenticated, let until = env.longSignInExpiry?.prefix(10) {
                LabeledContent("Signed in until", value: String(until))
                    .help("CanvasArchive made itself a Canvas access token when you signed in. It's listed in Canvas under Account > Settings > Approved Integrations, and Sign Out removes it.")
            }
            Toggle("Require Touch ID / password to use it", isOn: $requireBiometrics)
                .help("Applied the next time you sign in.")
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
            NavigationLink {
                SyncLogView()
            } label: {
                Label("Sync Log", systemImage: "list.bullet.clipboard")
            }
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
            #if os(macOS)
            Button {
                exportArchive()
            } label: {
                if isExporting {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text("Exporting…")
                    }
                } else {
                    Label("Export Archive as ZIP…", systemImage: "square.and.arrow.up.on.square")
                }
            }
            .disabled(isExporting || env.archiveRoot == nil)
            if let exportError {
                Label(exportError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).font(.caption)
            }
            #endif

            if let sync = env.sync {
                Button {
                    sync.verifyArchive()
                } label: {
                    if sync.isVerifying {
                        HStack(spacing: Spacing.s) {
                            ProgressView().controlSize(.small)
                            Text("Verifying…")
                        }
                    } else {
                        Label("Verify Archive Integrity", systemImage: "checkmark.shield")
                    }
                }
                .disabled(sync.isVerifying || sync.isRunning)
                .help("Checks every downloaded file is actually still on disk, without contacting Canvas. Anything missing is queued for the next sync to re-fetch.")

                if let count = sync.lastVerifyResetCount {
                    Label(count == 0 ? "Everything checked out." : "\(count) file(s) were missing — queued to re-download on the next sync.",
                          systemImage: count == 0 ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(count == 0 ? Palette.ok : Palette.warn)
                }
                if let error = sync.lastVerifyError {
                    Label(error, systemImage: "xmark.circle").font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    #if os(macOS)
    private func exportArchive() {
        guard let root = env.archiveRoot else { return }
        let panel = NSSavePanel()
        panel.title = "Export Archive"
        panel.nameFieldStringValue = "\(archive.title.isEmpty ? "CanvasArchive" : archive.title).zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        exportError = nil
        isExporting = true
        Task {
            do {
                try await ArchiveExporter.exportZip(archiveRoot: root, to: destination)
                isExporting = false
                PlatformBridge.revealInFileBrowser(destination)
            } catch {
                isExporting = false
                exportError = error.localizedDescription
            }
        }
    }
    #endif

    // MARK: Sync

    @ViewBuilder private var syncSection: some View {
        Section {
            Toggle("Automatic daily sync", isOn: $autoSync)
                .help("Syncs the courses ticked for sync once a day, also while the app is closed, and tells you what's new.")
            #if os(macOS)
            if autoSync {
                Picker("Sync at", selection: $dailySyncHour) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text(Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now)
                                .map { $0.formatted(date: .omitted, time: .shortened) } ?? "\(hour):00")
                            .tag(hour)
                    }
                }
            }
            if let dailySyncProblem {
                Text(dailySyncProblem).foregroundStyle(.red).font(.callout)
            }
            #endif
            Toggle("Keep superseded file revisions",
                   isOn: $archive.mediaPreferences.keepSupersededRevisions)
            Stepper("Max concurrent downloads: \(maxConcurrentDownloads)",
                    value: $maxConcurrentDownloads, in: 1...12)
        } header: {
            Text("Sync")
        } footer: {
            Text("Superseded revisions are kept alongside the current file so older links in your notes keep resolving.")
        }
        #if os(macOS)
        .onChange(of: autoSync) { _, _ in scheduleDailySync() }
        .onChange(of: dailySyncHour) { _, _ in scheduleDailySync() }
        #endif
    }

    #if os(macOS)
    /// Install or remove the job that syncs while the app is closed.
    private func scheduleDailySync() {
        guard autoSync else {
            DailySyncJob.remove()
            dailySyncProblem = nil
            return
        }
        do {
            try DailySyncJob.install(hour: dailySyncHour, minute: 0)
            dailySyncProblem = nil
            Task { await SyncNotifier.requestPermission() }
        } catch {
            dailySyncProblem = "Syncs only while the app is open: \(error.localizedDescription)"
        }
    }
    #endif

    // MARK: Media

    @ViewBuilder private var mediaSection: some View {
        Section {
            MediaPreferencesControls(prefs: $archive.mediaPreferences)

            #if os(macOS)
            LabeledContent("yt-dlp helper") {
                HStack {
                    Text(archive.mediaPreferences.ytdlpHelperPath.map { URL(filePath: $0).lastPathComponent }
                         ?? (YTDLPVideoLocalizer.installedHelper() != nil ? "yt-dlp (found on this Mac)" : "Not installed"))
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
            Text("Downloading YouTube video uses `yt-dlp` (and `ffmpeg` to join sound and picture). One installed with Homebrew or pip is found automatically; choose a different copy here if you need to.")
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

/// The video qualities offered when downloading. Studio keeps 360p–1080p
/// renditions; sizes are from a measured Griffith lecture (2026-10-28).
enum VideoQuality {
    struct Choice { let height: Int; let label: String }
    static let choices: [Choice] = [
        Choice(height: 1080, label: "1080p — sharpest (about 2.7× the size of 720p)"),
        Choice(height: 720, label: "720p — recommended"),
        Choice(height: 480, label: "480p — about 40% smaller; small slide text may blur"),
        Choice(height: 360, label: "360p — smallest"),
    ]
}

/// Bound editor for a `MediaPreferences` value. Used by Settings (archive
/// default) and `CourseMediaOverrideView` (per-course override).
struct MediaPreferencesControls: View {
    @Binding var prefs: MediaPreferences

    var body: some View {
        Picker("YouTube video", selection: $prefs.youtube) {
            Text("Embed / link only").tag(YouTubeStrategy.embedLinkOnly)
            Text("Download & localize").tag(YouTubeStrategy.downloadAndLocalize)
        }

        // Applies to Canvas Studio as well as YouTube, so it is never disabled.
        Picker("Video quality", selection: $prefs.maxVideoHeight) {
            ForEach(VideoQuality.choices, id: \.height) { q in Text(q.label).tag(q.height) }
        }
        Toggle("Compress videos after download", isOn: $prefs.compressVideos)
        Picker("Skip files larger than", selection: $prefs.maxFileBytes) {
            Text("No limit").tag(Int64(0))
            ForEach([100, 250, 500, 1000, 2000], id: \.self) { mb in
                Text(mb >= 1000 ? "\(mb / 1000) GB" : "\(mb) MB").tag(Int64(mb) * 1_000_000)
            }
        }
        .help("Course files bigger than this aren't downloaded; the sync's not-saved.csv lists them.")
        Toggle("Also make PDF copies of slides and Word files", isOn: $prefs.officePDFCopies)
            .help(OfficePDFCopies.findSOffice() == nil
                  ? "Needs LibreOffice (free, libreoffice.org), which isn't installed."
                  : "Made by LibreOffice after each sync, beside the original as name.pptx.pdf.")
        Toggle("Also save pages as Markdown text", isOn: $prefs.saveMarkdownCopies)
            .help("A markdown folder in each course with every page, assignment, announcement and discussion as plain text.")
        Toggle("Also save an audio-only copy of each lecture", isOn: $prefs.saveLectureAudio)
            .help("Canvas Studio's own audio version, saved beside the video: much smaller, for listening on a phone.")
        Toggle("Make captions for lectures that have none", isOn: $prefs.transcribeLectures)
            .help("Made on this Mac by Apple's speech model (macOS 26 or later); nothing is uploaded. The words become searchable. Slower syncs while it runs.")

        Toggle("Download Canvas media comments", isOn: $prefs.downloadCanvasMediaComments)

        Picker("External tools (LTI)", selection: $prefs.externalTools) {
            Text("Placeholder card + shortcut").tag(ExternalToolStrategy.placeholderCard)
            Text("Placeholder card only").tag(ExternalToolStrategy.placeholderOnly)
        }

        Picker("Images in pages", selection: $prefs.images) {
            Text("Download from any site").tag(ImageStrategy.localizeAll)
            Text("Canvas + known CDNs only").tag(ImageStrategy.localizeCanvasAndKnownCDNs)
            Text("Keep remote (don't download)").tag(ImageStrategy.keepRemote)
        }
        .help("\"Download from any site\" pulls every embedded image into the archive so pages render fully offline. \"Keep remote\" leaves image URLs as-is — they only load while online.")

        Picker("Canvas Studio video", selection: $prefs.canvasStudio) {
            Text("Download when the owner allows it").tag(StudioStrategy.downloadWhenPermitted)
            Text("Embed / link only").tag(StudioStrategy.embedOnly)
        }
    }
}

// MARK: - Auth sheet

private enum AuthSheetMode: String, CaseIterable, Identifiable {
    case token = "Access Token"
    case cookies = "Session Cookies"
    var id: String { rawValue }
}

/// Collects either a Canvas Personal Access Token or a captured browser
/// session (cookies + CSRF token), plus the institution URL, and hands them to
/// `AppEnvironment.signIn`. Whichever credential is entered is written
/// straight to the Keychain and never persisted anywhere else — nothing here
/// is held longer than the call, and neither field is logged.
private struct AuthSheet: View {
    let defaultBaseURL: URL?
    @Binding var requireBiometrics: Bool

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var mode: AuthSheetMode = .token
    @State private var baseURLString = ""
    @State private var token = ""
    @State private var canvasSession = ""
    @State private var csrfToken = ""
    @State private var extraCookies: [CookieField] = []
    @State private var error: String?
    @State private var testState: ConnectionTestState = .idle
    @State private var showCredentialHelp = false
    @State private var showCookiesFileImporter = false

    private var baseURL: URL? { try? CanvasInstanceURL.parse(baseURLString).get() }

    private var canSave: Bool {
        guard baseURL != nil else { return false }
        switch mode {
        case .token:
            return !token.isEmpty
        case .cookies:
            let hasNamedCookie = !canvasSession.trimmingCharacters(in: .whitespaces).isEmpty
            let hasExtraCookie = extraCookies.contains {
                !$0.name.trimmingCharacters(in: .whitespaces).isEmpty && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty
            }
            return hasNamedCookie || hasExtraCookie
        }
    }

    /// Everything typed into the Cookies section, combined into the
    /// `name=value; name=value; …` shape `SessionCookieAuthenticator.Session`
    /// parses — `canvas_session` first (it's the one Canvas actually requires),
    /// then whatever rows were added under "Other cookies" (`cf_clearance`,
    /// WAF/CDN cookies, anything institution-specific).
    private var combinedCookieHeader: String {
        var pairs: [String] = []
        let session = canvasSession.trimmingCharacters(in: .whitespaces)
        if !session.isEmpty { pairs.append("canvas_session=\(session)") }
        for field in extraCookies {
            let name = field.name.trimmingCharacters(in: .whitespaces)
            let value = field.value.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            pairs.append("\(name)=\(value)")
        }
        return pairs.joined(separator: "; ")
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
                    Picker("Sign in with", selection: $mode) {
                        ForEach(AuthSheetMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                switch mode {
                case .token: tokenSection
                case .cookies: cookiesSection
                }

                testConnectionSection

                Section {
                    Toggle("Require Touch ID / password to use this credential", isOn: $requireBiometrics)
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
                ToolbarItem {
                    Button { showCredentialHelp = true } label: {
                        Label("Help", systemImage: "questionmark.circle")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .sheet(isPresented: $showCredentialHelp) { CredentialHelpSheet() }
            .onAppear {
                if baseURLString.isEmpty {
                    baseURLString = defaultBaseURL?.absoluteString ?? "https://"
                }
                prefillFromStoredCredentialIfNeeded()
                #if os(macOS)
                // Belt-and-suspenders on top of the app-launch activation fix
                // (CanvasArchiveApp.swift): re-assert active/key status right
                // as this sheet appears, so its text fields reliably get
                // keyboard focus on click even if something upstream (a
                // just-dismissed panel, a freshly-activated window) left the
                // app not truly key at this exact moment.
                NSApp.activate(ignoringOtherApps: true)
                #endif
            }
        }
        .frame(minWidth: 480, minHeight: mode == .cookies ? 560 : 380)
    }

    @ViewBuilder private var tokenSection: some View {
        Section {
            SecureField("Personal Access Token", text: $token)
        } header: {
            Text("Access Token")
        } footer: {
            Text("Create one in Canvas under Account → Settings → New Access Token. Paste it here; it is stored only in your Keychain.")
        }
    }

    @ViewBuilder private var cookiesSection: some View {
        Section {
            LabeledCookieField(label: "canvas_session", placeholder: "Session ID", text: $canvasSession)
            LabeledCookieField(label: "_csrf_token", placeholder: "CSRF token (optional)", text: $csrfToken)
            Button("Import cookies.txt…") { showCookiesFileImporter = true }
                .disabled(baseURL == nil)
                .fileImporter(isPresented: $showCookiesFileImporter,
                              allowedContentTypes: [.plainText, .text, .data]) { result in
                    if case .success(let url) = result { importCookiesFile(url) }
                }
        } header: {
            Text("Cookies")
        } footer: {
            Text("In your browser's dev tools (Network tab → any request to this Canvas domain → the Cookie request header), find canvas_session and paste just its value here — not the whole header.")
        }

        Section {
            ForEach($extraCookies) { $field in
                HStack {
                    BoxedTextField(placeholder: "Cookie name", text: $field.name)
                        .frame(maxWidth: 160)
                    BoxedTextField(placeholder: "Value", text: $field.value)
                    Button {
                        extraCookies.removeAll { $0.id == field.id }
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
            }
            Button {
                extraCookies.append(CookieField())
            } label: {
                Label("Add Cookie", systemImage: "plus.circle")
            }
        } header: {
            Text("Other Cookies")
        } footer: {
            Text("Add a row per remaining cookie your institution's Canvas needs — e.g. cf_clearance, any TS… WAF cookie, or an institution-specific one. Everything here (and above) is stored only in your Keychain. Use this only for your own account.")
        }
    }

    /// "Re-authenticate…" used to always open blank, forcing a from-scratch
    /// re-paste even to fix one stale cookie. Prefill from whatever's already
    /// in the Keychain so the existing values are visible/editable — same
    /// data the app already trusted, just shown back to the user who put it
    /// there. Guarded so a first-time "Sign In…" (nothing stored yet) still
    /// opens blank, and so this doesn't clobber mid-edit state on a second
    /// `.onAppear` (SwiftUI can re-fire it on some sheet-resize paths).
    private func prefillFromStoredCredentialIfNeeded() {
        guard token.isEmpty, canvasSession.isEmpty, extraCookies.isEmpty else { return }
        guard let storedMode = env.currentAuthMode() else { return }
        mode = storedMode == .bearerToken ? .token : .cookies
        switch storedMode {
        case .bearerToken:
            token = env.currentStoredToken() ?? ""
        case .sessionCookies:
            guard let session = env.currentStoredCookieSession() else { return }
            var cookies = session.cookies
            canvasSession = cookies.removeValue(forKey: "canvas_session") ?? ""
            csrfToken = session.csrfToken ?? cookies.removeValue(forKey: "_csrf_token") ?? ""
            extraCookies = cookies.map { CookieField(name: $0.key, value: $0.value) }
        }
    }

    /// Fill the cookie fields from a browser's cookies.txt export.
    private func importCookiesFile(_ url: URL) {
        guard let host = baseURL?.host else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            error = "That file couldn't be read."
            return
        }
        var cookies = CookiesFile.cookies(in: text, for: host)
        guard let session = cookies.first(where: { $0.name == "canvas_session" }) else {
            error = "That file has no canvas_session cookie for \(host). Sign in to Canvas in your browser, then export again."
            return
        }
        cookies.removeAll { $0.name == "canvas_session" }
        canvasSession = session.value
        csrfToken = cookies.first { $0.name == "_csrf_token" }?.value ?? ""
        cookies.removeAll { $0.name == "_csrf_token" }
        extraCookies = cookies.map { CookieField(name: $0.name, value: $0.value) }
        error = nil
    }

    private func save() {
        guard let baseURL else { return }
        do {
            switch mode {
            case .token:
                try env.signIn(token: token, baseURL: baseURL, requireBiometrics: requireBiometrics)
            case .cookies:
                try env.signIn(rawCookieHeader: combinedCookieHeader,
                               csrfToken: csrfToken.isEmpty ? nil : csrfToken,
                               baseURL: baseURL,
                               requireBiometrics: requireBiometrics)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Test connection

    @ViewBuilder private var testConnectionSection: some View {
        Section {
            Button {
                Task { await testConnection() }
            } label: {
                if testState == .testing {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text("Testing…")
                    }
                } else {
                    Text("Test Connection")
                }
            }
            .disabled(!canSave || testState == .testing)

            switch testState {
            case .success(let count):
                Label("Connected — found \(count) course\(count == 1 ? "" : "s").",
                      systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Palette.ok)
            case .failure(let message):
                Label(message, systemImage: "xmark.seal.fill").foregroundStyle(.red)
            case .idle, .testing:
                EmptyView()
            }
        } footer: {
            Text("Hits Canvas with whatever's currently in this form — nothing is saved to Keychain until you tap Save.")
        }
    }

    /// Probes Canvas with the currently-typed credential without persisting
    /// anything: `InMemoryCredentialStore` / `SessionCookieAuthenticator.init(session:)`
    /// hold it only for this one call, so "Test Connection" is safe to hit
    /// before "Save".
    private func testConnection() async {
        guard let baseURL else { return }
        testState = .testing
        let environment = CanvasEnvironment(baseURL: baseURL, keychainAccount: "connection-test")
        let authenticator: any CanvasAuthenticator
        switch mode {
        case .token:
            authenticator = BearerTokenAuthenticator(
                store: InMemoryCredentialStore(seed: ["connection-test": token]),
                account: "connection-test")
        case .cookies:
            let session = SessionCookieAuthenticator.Session(
                rawCookieHeader: combinedCookieHeader,
                csrfToken: csrfToken.isEmpty ? nil : csrfToken)
            authenticator = SessionCookieAuthenticator(session: session)
        }

        do {
            let courses = try await CanvasAPIService(environment: environment, authenticator: authenticator).fetchCourses()
            testState = .success(courseCount: courses.count)
        } catch {
            testState = .failure(Self.describeTestFailure(error))
        }
    }

    private static func describeTestFailure(_ error: Error) -> String {
        guard let serviceError = error as? CanvasAPIServiceError else { return error.localizedDescription }
        switch serviceError {
        case .unauthorized:
            return "Canvas rejected that credential. Double-check it hasn't expired."
        case .http(let status, _):
            return "Canvas returned HTTP \(status)."
        case .transport(let message):
            return "Network error: \(message)"
        case .decoding:
            return "Got a response, but not the JSON Canvas normally sends — check the base URL."
        case .invalidURL, .nonHTTPResponse:
            return "Couldn't reach that URL — check the institution address."
        }
    }
}

private enum ConnectionTestState: Equatable {
    case idle
    case testing
    case success(courseCount: Int)
    case failure(String)
}

/// One row in the "Other Cookies" list — a free-form name/value pair for
/// whatever `canvas_session` and `_csrf_token` don't cover (`cf_clearance`,
/// WAF/CDN cookies, institution-specific ones).
private struct CookieField: Identifiable {
    let id = UUID()
    var name = ""
    var value = ""
}

/// A named cookie field: the cookie's name as a fixed label (not editable —
/// unlike an "Other Cookies" row, `canvas_session` and `_csrf_token` are
/// always exactly those names) above a clearly boxed value field.
private struct LabeledCookieField: View {
    let label: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            BoxedTextField(placeholder: placeholder, text: $text)
        }
        .padding(.vertical, 2)
    }
}

/// A visibly-boxed, borderable text field: a filled/outlined rounded
/// rectangle so it unmistakably reads as "click here to type," a dimmed
/// placeholder that only shows while `text` is empty (and is never
/// confusable with real content, unlike a plain `TextField`'s built-in
/// placeholder rendering in this app's dark theme), and a border that
/// brightens on focus so it's obvious the click landed.
private struct BoxedTextField: View {
    let placeholder: String
    @Binding var text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(0.06))
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(0.18),
                             lineWidth: isFocused ? 2 : 1)
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8)
                    .allowsHitTesting(false)
            }
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .focused($isFocused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
        }
        .font(.system(.callout, design: .monospaced))
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
    }
}
