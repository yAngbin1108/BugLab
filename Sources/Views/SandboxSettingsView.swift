// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

/// App Group 选择与沙盒授权诊断。全部使用原生 Form，不引入自定义卡片。
struct SandboxSettingsView: View {
    @EnvironmentObject private var store: WCLabStore
    @Environment(\.dismiss) private var dismiss
    @State private var customGroup = ""
    @State private var diagnostics: String?
    @State private var isRunning = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: store.sandboxStatusText)
                LabeledContent("App Group", value: store.appGroupName)
                LabeledContent("Exploit", value: store.escaperMethodTitle)
                LabeledContent("WeChat Container") {
                    Text(store.containerPath.map { ($0 as NSString).lastPathComponent } ?? String(localized: "Not Found"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } header: {
                Text("Current")
            }

            Section {
                Picker("Exploit", selection: Binding(
                    get: { store.escaperMethod },
                    set: { store.applyEscaperMethod($0) }
                )) {
                    Text("hotd0g").tag(Int(WCEscaperMethod.hotd0g.rawValue))
                    Text("worse_query").tag(Int(WCEscaperMethod.worseQuery.rawValue))
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Exploit")
            } footer: {
                Text("hotd0g needs no App Group and reaches the WeChat container and Media; it is the default. worse_query goes through an App Group container query and is fixed from iOS 27.3 beta 2. The other one is still tried as a fallback.")
            }

            Section {
                ForEach(store.appGroupCandidates, id: \.self) { group in
                    Button {
                        customGroup = group
                        store.applyAppGroup(group)
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group)
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(containerExists(group) ? String(localized: "Container available") : String(localized: "No container"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if group == store.appGroupName {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Candidates")
            } footer: {
                Text("In order: set manually, worked this session, from the signature. Tap one to switch and check again.")
            }

            Section {
                TextField("group.com.example", text: $customGroup)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                Button("Apply and Check Again") {
                    store.applyAppGroup(customGroup.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .disabled(customGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Clear Manual Group", role: .destructive) {
                    customGroup = ""
                    store.applyAppGroup(nil)
                }
                .disabled(store.appGroupOverride == nil)
            } header: {
                Text("Set Manually")
            } footer: {
                Text("If your signing tool rewrites or adds the group, enter the group that is actually in effect in the certificate.")
            }

            Section {
                NavigationLink("Run Log") { RunLogView() }
                Button(copied ? String(localized: "Copied") : String(localized: "Copy Run Log")) {
                    UIPasteboard.general.string = WCLogRead()
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                }
            } header: {
                Text("Diagnostics Log")
            } footer: {
                Text("Everything the sandbox code logs, plus the last crash reason. Written to Documents/wclab.log.")
            }

            Section {
                Button(isRunning ? String(localized: "Running Self-Check…") : String(localized: "Run Sandbox Self-Check")) { runDiagnostics() }
                    .disabled(isRunning)
                if let diagnostics {
                    NavigationLink("View Diagnostics") {
                        DiagnosticsTextView(text: diagnostics)
                    }
                    Button(copied ? String(localized: "Copied") : String(localized: "Copy Diagnostics")) {
                        UIPasteboard.general.string = diagnostics
                        copied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            copied = false
                        }
                    }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("The self-check requests an extension for a system folder and for the WeChat container, and lists the result for each group and flag.")
            }
        }
        .navigationTitle("Sandbox")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .onAppear {
            customGroup = store.appGroupOverride ?? ""
            store.refreshAppGroupCandidates()
        }
    }

    private func containerExists(_ group: String) -> Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil
    }

    private func runDiagnostics() {
        isRunning = true
        Task.detached(priority: .userInitiated) {
            let text = WCAppGroupDiagnostics()
            await MainActor.run {
                diagnostics = text
                isRunning = false
            }
        }
    }
}

struct DiagnosticsTextView: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(text)
                .font(.footnote.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = text
                } label: {
                    Image(systemName: "doc.on.doc")
                }
            }
        }
    }
}

/// Documents/wclab.log 的内容。卡死/闪退之后，这里就是全部线索。
struct RunLogView: View {
    @State private var text = ""
    @State private var copied = false

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? String(localized: "(empty)") : text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Run Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(copied ? String(localized: "Copied") : String(localized: "Copy")) {
                    UIPasteboard.general.string = text
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                }
            }
        }
        .onAppear { text = WCLogRead() }
    }
}
