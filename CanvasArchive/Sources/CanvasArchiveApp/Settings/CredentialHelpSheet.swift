//
//  CredentialHelpSheet.swift
//  CanvasArchiveApp
//
//  Step-by-step guide for both sign-in paths: a Canvas Personal Access
//  Token (when the institution allows students to self-issue one), and
//  browser session cookies for institutions that disable that.
//

import SwiftUI

struct CredentialHelpSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: Method? = .token

    private enum Method: String, CaseIterable, Identifiable {
        case token = "Personal Access Token"
        case cookies = "Session Cookies"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Most institutions allow a Personal Access Token — try that first. If your Canvas admin has disabled student tokens, use the session-cookie method instead.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                tokenGuide
                cookieGuide
            }
            .formStyle(.grouped)
            .navigationTitle("Getting a Credential")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 480, minHeight: 520)
    }

    @ViewBuilder private var tokenGuide: some View {
        Section {
            DisclosureGroup(isExpanded: isExpandedBinding(.token)) {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    step(1, "Log in to Canvas in your browser, as you normally would.")
                    step(2, "Click your profile picture (top-left) → **Account** → **Settings**.")
                    step(3, "Scroll to **Approved Integrations** and click **+ New Access Token**.")
                    step(4, "Give it a purpose (e.g. \"CanvasArchive\") and leave the expiry blank, or set one far in the future.")
                    step(5, "Click **Generate Token**. Canvas shows the token **exactly once** — copy it immediately.")
                    step(6, "Back in this app, paste it into the **Access Token** field and hit Save.")
                    Label("If \"New Access Token\" isn't there at all, your institution has disabled self-issued tokens for students — use Session Cookies instead.",
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, Spacing.xs)
            } label: {
                Label(Method.token.rawValue, systemImage: "key.fill")
                    .font(.headline)
            }
        }
    }

    @ViewBuilder private var cookieGuide: some View {
        Section {
            DisclosureGroup(isExpanded: isExpandedBinding(.cookies)) {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    step(1, "Log in to Canvas in your browser, as you normally would, and stay on any Canvas page.")
                    step(2, "Open Developer Tools: **F12**, or right-click the page → **Inspect**.")
                    step(3, "Go to the **Network** tab. Reload the page (⌘R / Ctrl+R) so requests show up.")
                    step(4, "Click any request going to your Canvas domain, then find **Headers** → **Request Headers** → **Cookie**.")
                    step(5, "That Cookie value contains several `name=value` pairs separated by `;` — you need `canvas_session` and `_csrf_token` out of it (and possibly others your institution's Canvas adds, like a WAF/CDN cookie).")
                    step(6, "Alternative: **Application** (Chrome/Edge) or **Storage** (Firefox) tab → **Cookies** → your Canvas domain — each cookie is listed individually there, which can be easier to copy one at a time.")
                    step(7, "Back in this app, paste `canvas_session` into that field, and add any other cookies your institution needs as additional rows.")
                    Label("These cookies are your live login session — treat them like a password. Never paste them anywhere except directly into this app's own fields, and expect to redo this when your session expires.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(Palette.warn)
                }
                .padding(.top, Spacing.xs)
            } label: {
                Label(Method.cookies.rawValue, systemImage: "key.viewfinder")
                    .font(.headline)
            }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Text("\(number).").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.callout)
        }
    }

    private func isExpandedBinding(_ method: Method) -> Binding<Bool> {
        Binding(get: { expanded == method }, set: { expanded = $0 ? method : nil })
    }
}
