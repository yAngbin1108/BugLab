// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

struct KeyExplorerView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var search = ""
    @State private var onlyLab = false
    @State private var editingDraft: KeyDraft?
    @State private var deletingKey: String?

    private var filtered: [ExptKeyRecord] {
        store.allEntries.filter { rec in
            if onlyLab && !rec.isLabManaged { return false }
            if search.isEmpty { return true }
            return rec.key.localizedCaseInsensitiveContains(search)
                || rec.value.localizedCaseInsensitiveContains(search)
                || rec.exptId.contains(search)
        }
    }

    var body: some View {
        List {
            if store.allEntries.isEmpty {
                EmptyStatePlaceholder(
                    "No Experiment Data",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Check and read WeChat's local experiment cache on the Lab tab.")
                )
            } else {
                Section {
                    ForEach(filtered) { rec in
                        Button {
                            editingDraft = KeyDraft(originalKey: rec.key, key: rec.key, value: rec.value)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(rec.key)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer(minLength: 6)
                                    if rec.isLabManaged {
                                        Text("BugLab")
                                            .font(.caption2)
                                            .foregroundStyle(.tint)
                                    }
                                }
                                Text(rec.value)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Remove") { deletingKey = rec.key }
                                .tint(.red)
                        }
                    }
                } header: {
                    Text(onlyLab ? String(localized: "Written by BugLab (\(filtered.count))") : "exptappkey (\(filtered.count))")
                }

                if filtered.isEmpty {
                    SearchEmptyPlaceholder(text: search)
                }
            }
        }
        .navigationTitle("Keys")
        .searchable(text: $search, prompt: "Search keys or values")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button {
                        onlyLab = false
                    } label: {
                        Label("All Keys", systemImage: onlyLab ? "" : "checkmark")
                    }
                    Button {
                        onlyLab = true
                    } label: {
                        Label("Written by BugLab Only", systemImage: onlyLab ? "checkmark" : "")
                    }
                } label: {
                    Image(systemName: onlyLab ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .disabled(store.allEntries.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editingDraft = KeyDraft(originalKey: nil, key: "", value: "1")
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(!store.sandboxReady)
            }
        }
        .sheet(item: $editingDraft) { draft in
            KeyEditorView(draft: draft)
                .environmentObject(store)
        }
        .alert("Remove This Experiment Key?", isPresented: Binding(
            get: { deletingKey != nil },
            set: { if !$0 { deletingKey = nil } }
        )) {
            Button("Cancel", role: .cancel) { deletingKey = nil }
            Button("Remove", role: .destructive) {
                if let key = deletingKey {
                    store.restoreKeys([key])
                }
                deletingKey = nil
            }
        } message: {
            Text("If there's a snapshot from before the first change, the original entry is restored. Otherwise the key is deleted from the cache.")
        }
    }
}

struct KeyDraft: Identifiable {
    let id = UUID()
    let originalKey: String?
    var key: String
    var value: String
}

struct KeyEditorView: View {
    @State var draft: KeyDraft
    @EnvironmentObject private var store: WCLabStore
    @Environment(\.dismiss) private var dismiss
    @State private var verifyReport: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Key") {
                    TextField("clicfg_...", text: $draft.key)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(draft.originalKey != nil)
                }
                Section("Value") {
                    TextField("Value", text: $draft.value)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let orig = draft.originalKey {
                    Section {
                        Button("Verify Structure") {
                            verifyReport = store.verifyKeyReport(orig)
                        }
                        Button("Restore / Remove", role: .destructive) {
                            store.restoreKeys([orig])
                            dismiss()
                        }
                    }
                }
                if let verifyReport {
                    Section("Verification Result") {
                        Text(verifyReport)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle(draft.originalKey == nil ? String(localized: "New Key") : String(localized: "Edit Key"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Write") {
                        store.writeCustomKey(key: draft.key, value: draft.value)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(draft.key.trimmingCharacters(in: .whitespaces).isEmpty
                              || draft.value.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
