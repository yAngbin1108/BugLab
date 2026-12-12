// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

struct BackupsView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var restoring: BackupItem?
    @State private var deleting: BackupItem?
    @State private var asksClearAll = false

    var body: some View {
        List {
            Section {
                Button {
                    store.createManualBackup()
                } label: {
                    Label("Create Backup", systemImage: "plus.circle.fill")
                }
                .disabled(!store.sandboxReady)
            } footer: {
                Text("A backup is created automatically before each change to the experiment cache. The latest 15 are kept.")
            }

            if store.backups.isEmpty {
                EmptyStatePlaceholder(
                    "No Backups",
                    systemImage: "externaldrive.badge.timemachine",
                    description: Text("The original files are backed up automatically before writing to the experiment cache.")
                )
            }

            ForEach(store.backups) { item in
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: "archivebox")
                                .foregroundStyle(.tint)
                            Text(item.name)
                                .font(.system(.subheadline, design: .monospaced))
                                .fontWeight(.medium)
                            Spacer()
                        }
                        Text([item.accountLabel.map { String(localized: "Account \($0)") }, String(localized: "\(item.fileCount) files"), item.sizeText]
                                .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("Restore This Backup") {
                                restoring = item
                            }
                            .disabled(!store.sandboxReady)
                            Spacer()
                        }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                        .padding(.top, 4)
                    }
                    .padding(.vertical, 4)
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Delete") { deleting = item }
                        .tint(.red)
                }
            }
        }
        .navigationTitle("Backups")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Clear", role: .destructive) { asksClearAll = true }
                    .tint(.red)
                    .disabled(store.backups.isEmpty)
            }
        }
        .disabled(store.isBusy)
        .refreshable { store.refreshBackups() }
        .alert("Restore This Backup?", isPresented: Binding(
            get: { restoring != nil },
            set: { if !$0 { restoring = nil } }
        )) {
            Button("Cancel", role: .cancel) { restoring = nil }
            Button("Restore", role: .destructive) {
                if let b = restoring { store.restoreBackup(b) }
                restoring = nil
            }
        } message: {
            Text(restoring?.accountLabel.map { String(localized: "The cache files in this backup will be written back to the WeChat mmexpt directory of account \($0). Make sure WeChat is fully closed.") }
                 ?? String(localized: "The cache files in this backup will be written back to the WeChat mmexpt directory. Make sure WeChat is fully closed."))
        }
        .alert("Delete All Backups?", isPresented: $asksClearAll) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { store.deleteAllBackups() }
        } message: {
            Text("This deletes \(store.backups.count) local backups. The WeChat cache isn't changed.")
        }
        .alert("Delete This Backup?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete", role: .destructive) {
                if let b = deleting { store.deleteBackup(b) }
                deleting = nil
            }
        } message: {
            Text("Only the local backup files are removed. The WeChat cache isn't changed.")
        }
    }
}
