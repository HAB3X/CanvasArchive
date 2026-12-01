//
//  WelcomeView.swift
//  CanvasArchiveApp
//
//  Empty state shown when no archive is open. "Get Started" walks through
//  setup (Canvas address, where to save, signing in); an existing archive
//  folder can be opened instead.
//

import SwiftUI
import UniformTypeIdentifiers
import CanvasArchiveCore

struct WelcomeView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var showingCreate = false
    @State private var showOpenImporter = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: Spacing.xl) {
            VStack(spacing: Spacing.m) {
                Image(systemName: "externaldrive.badge.checkmark")
                    .font(.system(size: 56))
                    .foregroundStyle(Palette.info)
                Text("CanvasArchive")
                    .font(.largeTitle.bold())
                Text("A local-first, fully offline copy of your Canvas courses. Pages, files, discussions, assignments and media are downloaded into one portable folder — move it anywhere and it still opens.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            VStack(spacing: Spacing.m) {
                Button {
                    showingCreate = true
                } label: {
                    Label("Get Started", systemImage: "arrow.right.circle.fill")
                        .frame(maxWidth: 320)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    showOpenImporter = true
                } label: {
                    Label("Open Existing Archive…", systemImage: "folder")
                        .frame(maxWidth: 320)
                }
                .controlSize(.large)
            }

            if let message = errorMessage ?? env.lastError {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: 460)
            }
        }
        .padding(Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showingCreate) { SetupSheet() }
        .fileImporter(isPresented: $showOpenImporter,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do { try await env.openArchive(at: url) }
                    catch { errorMessage = error.localizedDescription }
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Guided setup

/// Three steps: which Canvas, where to save, sign in. Signing in creates the
/// archive, keeps the session and opens course selection.
private struct SetupSheet: View {
    private enum Step: Int, CaseIterable {
        case canvas = 1, folder, signIn
        var title: String {
            switch self {
            case .canvas: "Which Canvas does your school use?"
            case .folder: "Where should your archive go?"
            case .signIn: "Sign in to Canvas"
            }
        }
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step = .canvas
    @State private var addressText = ""
    @State private var folder = ArchiveFolderChoice.suggested
    @State private var showFolderPicker = false

    private var parsedAddress: Result<URL, CanvasInstanceURL.Problem> { CanvasInstanceURL.parse(addressText) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Spacing.l) {
                Text("Step \(step.rawValue) of \(Step.allCases.count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(step.title).font(.title2.bold())
                switch step {
                case .canvas: canvasStep
                case .folder: folderStep
                case .signIn: signInStep
                }
            }
            .padding(Spacing.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(step == .canvas ? "Cancel" : "Back") {
                        if let previous = Step(rawValue: step.rawValue - 1) { step = previous } else { dismiss() }
                    }
                }
                if step != .signIn {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Next") { step = Step(rawValue: step.rawValue + 1) ?? step }
                            .disabled(step == .canvas && (try? parsedAddress.get()) == nil)
                    }
                }
            }
        }
        .frame(minWidth: step == .signIn ? 780 : 520, minHeight: step == .signIn ? 700 : 340)
    }

    private var canvasStep: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("Type the address you see in your web browser when you have Canvas open, for example lms.griffith.edu.au or canvas.school.edu.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Canvas address", text: $addressText, prompt: Text("canvas.school.edu"))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .onSubmit { if (try? parsedAddress.get()) != nil { step = .folder } }
            if !addressText.isEmpty, case .failure(let problem) = parsedAddress {
                Text(problem.message).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var folderStep: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("CanvasArchive saves everything into one folder. You can move it later; open it again with Open Existing Archive….")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Label(folder.path, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose a Folder…") { showFolderPicker = true }
            }
            .padding(Spacing.m)
            .background(Palette.cardBackground, in: .rect(cornerRadius: 8))
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { folder = ArchiveFolderChoice.archiveFolder(for: url) }
        }
    }

    @ViewBuilder private var signInStep: some View {
        if case .success(let baseURL) = parsedAddress {
            Text("A page from your school opens below. Sign in the way you always do; CanvasArchive carries on by itself once Canvas has opened.")
                .fixedSize(horizontal: false, vertical: true)
            CanvasSignInPanel(baseURL: baseURL, keep: { header in
                try await createArchive(at: baseURL)
                // The archive now exists and this sheet is going away, so a
                // Keychain failure is handed to the sign-in settings to retry.
                do {
                    try env.signIn(rawCookieHeader: header, csrfToken: nil, baseURL: baseURL, requireBiometrics: false)
                    env.requestAfterSetup(.chooseCourses)
                } catch {
                    env.lastError = "Signed in, but the sign-in couldn't be saved: \(error.localizedDescription)"
                    env.requestAfterSetup(.signInAnotherWay)
                }
            }, otherWays: {
                Task {
                    do {
                        try await createArchive(at: baseURL)
                        env.requestAfterSetup(.signInAnotherWay)
                    } catch {
                        env.lastError = error.localizedDescription
                        dismiss()
                    }
                }
            })
            .clipShape(.rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.cardStroke))
        }
    }

    private func createArchive(at baseURL: URL) async throws {
        try await env.createArchive(baseURL: baseURL, label: baseURL.host() ?? "Canvas", exportDir: folder)
    }
}
