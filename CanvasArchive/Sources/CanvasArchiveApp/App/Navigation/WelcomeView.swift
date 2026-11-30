//
//  WelcomeView.swift
//  CanvasArchiveApp
//
//  Empty state shown when no archive is open. Lets the user create a new archive
//  (choosing an export directory) or open an existing archive folder.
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
                    Label("Create Archive…", systemImage: "plus.circle.fill")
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
        .sheet(isPresented: $showingCreate) {
            CreateArchiveSheet { baseURL, label, dir in
                Task {
                    do {
                        try await env.createArchive(baseURL: baseURL, label: label, exportDir: dir)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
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

// MARK: - Create sheet

private struct CreateArchiveSheet: View {
    /// (canvasBaseURL, label, exportDirectory)
    let onCreate: (URL, String, URL) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var baseURLString = ""
    @State private var label = ""
    @State private var exportDir: URL?
    @State private var showDirImporter = false

    private var parsedBaseURL: Result<URL, CanvasInstanceURL.Problem> { CanvasInstanceURL.parse(baseURLString) }
    private var baseURL: URL? { try? parsedBaseURL.get() }

    private var canCreate: Bool { baseURL != nil && !label.isEmpty && exportDir != nil }

    /// Why Create is disabled, so the button is never greyed out without a reason.
    private var missingRequirement: String? {
        if case .failure(let problem) = parsedBaseURL { return problem.message }
        if label.isEmpty { return "Give the archive a name." }
        if exportDir == nil { return "Choose a folder to keep the archive in." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Canvas address", text: $baseURLString, prompt: Text("canvas.school.edu"))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Archive name", text: $label, prompt: Text("Fall 2026"))
                } header: {
                    Text("Canvas")
                } footer: {
                    if let missingRequirement {
                        Text(missingRequirement).foregroundStyle(.secondary)
                    }
                }

                Section {
                    HStack {
                        Text(exportDir?.path ?? "No folder chosen")
                            .foregroundStyle(exportDir == nil ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { showDirImporter = true }
                    }
                } header: {
                    Text("Location")
                } footer: {
                    Text("The archive is written here as a single folder: the SQLite index lives inside it, so the whole thing is portable.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New Archive")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        if let baseURL, let exportDir {
                            onCreate(baseURL, label, exportDir)
                            dismiss()
                        }
                    }
                    .disabled(!canCreate)
                }
            }
            .fileImporter(isPresented: $showDirImporter,
                          allowedContentTypes: [.folder],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result { exportDir = urls.first }
            }
        }
        .frame(minWidth: 460, minHeight: 360)
    }
}
