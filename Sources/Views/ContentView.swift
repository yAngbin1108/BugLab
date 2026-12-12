// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ShareURLItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 首页上用半屏弹出的选择器。
enum PickerSheet: String, Identifiable {
    case container, account
    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var store = WCLabStore()
    @State private var selectedTab = 0
    @State private var didStart = false
    @State private var shareItem: ShareURLItem?
    @State private var manualAccountPath = ""
    @State private var picker: PickerSheet?
    @State private var showsConfigManager = false
    @AppStorage("wclab.guideShown") private var guideShown = false
    @ObservedObject private var starPrompt = StarPromptController.shared

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                #if targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--preview-containers") {
                    ContainerPickerView()
                } else if ProcessInfo.processInfo.arguments.contains("--preview-accounts") {
                    AccountPickerView()
                } else {
                    home
                }
                #else
                home
                #endif
            }
                .tabItem { Label("Lab", systemImage: "square.grid.2x2") }
                .tag(0)

            NavigationStack { KeyExplorerView() }
                .tabItem { Label("Keys", systemImage: "slider.horizontal.3") }
                .tag(1)

            NavigationStack { BackupsView() }
                .tabItem { Label("Backups", systemImage: "clock.arrow.circlepath") }
                .tag(2)

            NavigationStack {
                #if targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--preview-credits") {
                    CreditsView()
                } else {
                    AboutView()
                }
                #else
                AboutView()
                #endif
            }
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(3)
        }
        .environmentObject(store)
        .onOpenURL { url in
            // 从其它 App 分享进来的配置：载入后直接打开灰度配置页确认写入。
            selectedTab = 0
            store.importConfigFile(from: url)
            if store.stagedPack != nil { showsConfigManager = true }
        }
        .fullScreenCover(isPresented: Binding(
            get: { shouldShowGuide },
            set: { if !$0 { guideShown = true } }
        )) {
            OnboardingView { guideShown = true }
        }
        .sheet(item: $shareItem) { ShareSheet(url: $0.url) }
        .sheet(isPresented: $starPrompt.isPresented, onDismiss: { starPrompt.sheetDismissed() }) {
            StarPromptView(controller: starPrompt)
        }
        .onChange(of: guideShown) { shown in
            if shown { starPrompt.startIfEligible() }
        }
        .alert("BugLab", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("OK", role: .cancel) { store.message = nil }
        } message: {
            Text(store.message ?? "")
        }
        .task {
            guard !didStart else { return }
            didStart = true
            #if targetEnvironment(simulator)
            let args = ProcessInfo.processInfo.arguments
            if let idx = args.firstIndex(of: "--preview-tab"), args.indices.contains(idx + 1),
               let tab = Int(args[idx + 1]) {
                selectedTab = tab
            }
            if args.contains("--preview-demo") {
                store.loadSimulatorPreviewData()
                return
            }
            #endif
            store.bootstrapEnvironment(showError: false)
            store.syncCatalog()
            if guideShown { starPrompt.startIfEligible() }
        }
    }

    /// 首次启动弹安装引导；模拟器预览流程不弹。
    private var shouldShowGuide: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--preview") }) { return false }
        #endif
        return !guideShown
    }

    private var currentContainerBundleID: String {
        if let path = store.selectedContainerPath,
           let app = store.wechatApps.first(where: { $0.containerPath == path }) {
            return app.shortName
        }
        return store.wechatApps.first?.shortName ?? String(localized: "Not Found")
    }

    private var home: some View {
        Form {
            Section("WeChat") {
                LabeledContent("Status", value: store.isBusy ? String(localized: "Checking…") : store.sandboxStatusText)
                if store.wechatApps.isEmpty {
                    // 有些签名环境下枚举不到已安装的 App，但兜底路径仍能定位到容器，这时显示容器目录名。
                    LabeledContent("WeChat Container") {
                        Text(store.containerPath.map { ($0 as NSString).lastPathComponent } ?? String(localized: "Not Found"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    pickerRow("WeChat Container", value: currentContainerBundleID) { picker = .container }
                }
                if store.accounts.isEmpty {
                    LabeledContent("Account", value: String(localized: "Not Found"))
                } else {
                    pickerRow("Account", value: store.accountSelectionLabel) { picker = .account }
                }
                if store.accounts.isEmpty {
                    TextField("mmexpt directory path", text: $manualAccountPath)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Add This Directory") {
                        store.addManualAccount(manualAccountPath)
                    }
                    .disabled(manualAccountPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !store.allEntries.isEmpty {
                    LabeledContent("Experiment Keys", value: String(store.allEntries.count))
                }
                LabeledContent("Config Source", value: store.appliedSourceText)
            }

            Section {
                Button {
                    store.reloadActiveSnapshot()
                } label: {
                    Label(store.isBusy ? String(localized: "Reading…") : (store.sandboxReady ? String(localized: "Reload Cache") : String(localized: "Detect and Read Cache")),
                          systemImage: "arrow.clockwise")
                }
                .disabled(store.isBusy)

                Toggle(isOn: Binding(
                    get: { store.lockAfterWrite },
                    set: { store.setLockAfterWrite($0) }
                )) {
                    Label("Lock Cache After Writing", systemImage: "lock")
                }

                if store.cacheLocked {
                    Button {
                        store.unlockCache()
                    } label: {
                        Label("Cache Locked · Tap to Unlock", systemImage: "lock.open")
                    }
                }
            } footer: {
                Text("Fully close WeChat before writing. Changes take effect the next time WeChat starts.\nLocking stops WeChat from writing its experiment table back. Once the feature works, unlock it so WeChat syncs normally again.")
            }

            Section {
                NavigationLink {
                    TopMenuOrderView()
                } label: {
                    Label("+ Menu", systemImage: "plus.circle")
                }
                .disabled(!store.sandboxReady || store.isBusy || store.dynaCfg == nil)
            } header: {
                Text("Dynamic Config")
            } footer: {
                Text("Reorder and choose the items in the + menu at the top right of Chats.")
            }

            Section {
                NavigationLink {
                    WCSoundView()
                } label: {
                    Label("Notification Sounds", systemImage: "bell.badge")
                }
                .disabled(store.containerPath == nil || store.isBusy)
                NavigationLink {
                    WCLaunchView()
                } label: {
                    Label("Launch Image", systemImage: "photo")
                }
                .disabled(store.containerPath == nil || store.isBusy)
                NavigationLink {
                    WCEggView()
                } label: {
                    Label("Chat Easter Eggs", systemImage: "sparkles")
                }
                .disabled(store.containerPath == nil || store.isBusy)
            } header: {
                Text("Personalization")
            } footer: {
                Text("Replace WeChat's notification sound and launch image, and edit chat Easter eggs.")
            }

            Section("Featured Experiments") {
                ForEach(store.categories) { category in
                    NavigationLink {
                        ExperimentCategoryView(category: category)
                    } label: {
                        Label(category.localizedTitle, systemImage: category.symbol)
                    }
                    .disabled(store.isBusy)
                }
            }

            Section("Experiment Config") {
                NavigationLink {
                    ConfigManagerView(onShare: { shareItem = ShareURLItem(url: $0) })
                } label: {
                    Label("Remote & Local Config", systemImage: "arrow.down.doc")
                }
                .disabled(store.isBusy)

                NavigationLink {
                    BatchDescFilterView()
                } label: {
                    HStack {
                        Label("Feature Filter", systemImage: "checklist")
                        Spacer()
                        if !store.disabledFeatureIDs.isEmpty {
                            Text("\(store.disabledFeatureIDs.count) Excluded")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(store.isBusy)
            }

            Section("Hot Update") {
                NavigationLink {
                    HotUpdateView(onShare: { shareItem = ShareURLItem(url: $0) })
                } label: {
                    HStack {
                        Label("Manage Hot Updates", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if let ver = store.hotUpdate?.versionHex {
                            Text(ver)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(store.isBusy)
            }

            Section {
                NavigationLink {
                    SessionLogView()
                } label: {
                    Label("Log", systemImage: "text.alignleft")
                }
            }
        }
        .navigationTitle("BugLab")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if store.showsActivity { ProgressView() }
            }
        }
        .navigationDestination(isPresented: $showsConfigManager) {
            ConfigManagerView(onShare: { shareItem = ShareURLItem(url: $0) })
        }
        .sheet(item: $picker) { sheet in
            NavigationStack {
                switch sheet {
                case .container: ContainerPickerView()
                case .account: AccountPickerView()
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    /// 和 NavigationLink 一样的外观，点开的是半屏选择器。
    private func pickerRow(_ title: LocalizedStringKey, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                Spacer(minLength: 0)
                Text(value)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            // 不设的话 .secondary 会跟着按钮染成蓝色。
            .foregroundStyle(Color(uiColor: .label))
            .contentShape(Rectangle())
        }
        .disabled(store.isBusy)
    }
}

// MARK: - 加号菜单

struct TopMenuOrderView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var shown: [String] = []
    @State private var loaded = false

    private var hidden: [TopMenuEntry] {
        TopMenuEntry.all.filter { !shown.contains($0.id) }
    }

    var body: some View {
        List {
            Section {
                ForEach(shown, id: \.self) { id in
                    if let entry = TopMenuEntry.entry(id) {
                        row(entry)
                    }
                }
                .onMove { from, to in
                    shown.move(fromOffsets: from, toOffset: to)
                    store.saveTopMenu(order: shown)
                }
                .onDelete { offsets in
                    guard shown.count > offsets.count else { return }
                    shown.remove(atOffsets: offsets)
                    store.saveTopMenu(order: shown)
                }
            } header: {
                Text("Shown")
            } footer: {
                Text("Drag to reorder. Tap the minus button to move an item below. Keep at least one. Reopen WeChat to apply.")
            }

            if !hidden.isEmpty {
                Section("Hidden") {
                    ForEach(hidden) { entry in
                        Button {
                            shown.append(entry.id)
                            store.saveTopMenu(order: shown)
                        } label: {
                            HStack {
                                row(entry)
                                Spacer(minLength: 8)
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.tint)
                            }
                        }
                        .foregroundStyle(Color(uiColor: .label))
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("+ Menu")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Restore Defaults") {
                    store.restoreTopMenu { shown = store.topMenuOrder }
                }
                .disabled(!store.topMenuModified || store.isBusy)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            shown = store.topMenuOrder
        }
    }

    private func row(_ entry: TopMenuEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                if let note = entry.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: entry.symbol)
        }
    }
}

// MARK: - 分类实验列表

struct ExperimentCategoryView: View {
    let category: LabCategory
    @EnvironmentObject private var store: WCLabStore
    @State private var inspected: LabExperiment?

    private var items: [LabExperiment] {
        store.experiments(in: category)
    }

    var body: some View {
        Form {
            Section {
                ForEach(items) { exp in
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(exp.localizedTitle, isOn: Binding(
                            get: { store.isExperimentEnabled(exp) },
                            set: { store.setExperiment(exp, enabled: $0) }
                        ))
                        .disabled(!store.sandboxReady || store.isBusy)

                        if let desc = exp.localizedDesc, !desc.isEmpty {
                            Text(desc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(exp.keys, id: \.key) { kv in
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(kv.key)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 8)
                                        if let cur = store.keyValues[kv.key] {
                                            Text("Value: \(cur)")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .font(.system(.caption2, design: .monospaced))
                                }
                            }
                            Button("Details") { inspected = exp }
                                .font(.caption)
                                .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 3)
                }
            } footer: {
                Text("Turning a switch off restores the original state from before the first change.")
            }
        }
        .navigationTitle(category.localizedTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if store.showsActivity { ProgressView() }
            }
        }
        .sheet(item: $inspected) { exp in
            ExperimentDetailSheet(experiment: exp)
                .environmentObject(store)
        }
    }
}

struct ExperimentDetailSheet: View {
    let experiment: LabExperiment
    @EnvironmentObject private var store: WCLabStore
    @Environment(\.dismiss) private var dismiss
    @State private var customValue = ""
    @State private var verifyReport: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Experiment") {
                    LabeledContent("Name", value: experiment.localizedTitle)
                    ForEach(experiment.keys, id: \.key) { kv in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(kv.key)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Text("Recommended \(kv.value) · Current \(store.keyValues[kv.key] ?? String(localized: "Not Set"))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let single = experiment.keys.first, experiment.keys.count == 1 {
                    Section("Custom Value") {
                        TextField("Target value", text: $customValue)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Write to WeChat Cache") {
                            store.writeCustomKey(key: single.key, value: customValue)
                            dismiss()
                        }
                        .disabled(customValue.trimmingCharacters(in: .whitespaces).isEmpty || !store.sandboxReady)
                    }
                }

                Section("Actions") {
                    Button("Verify Entry Structure") {
                        verifyReport = experiment.keys
                            .map { store.verifyKeyReport($0.key) }
                            .joined(separator: "\n\n")
                    }
                    .disabled(store.displayDirectory == nil)

                    Button("Restore / Remove", role: .destructive) {
                        store.restoreKeys(experiment.keys.map(\.key), onlyModified: true)
                        dismiss()
                    }
                    .disabled(!store.sandboxReady)
                }

                if let verifyReport {
                    Section("Verification Result") {
                        Text(verifyReport)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Experiment Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if let single = experiment.keys.first {
                    customValue = store.keyValues[single.key] ?? single.value
                }
            }
        }
    }
}

// MARK: - 远程与本地灰度配置管理（兼容 WCCC）

struct ConfigManagerView: View {
    let onShare: (URL) -> Void
    @EnvironmentObject private var store: WCLabStore
    @State private var showFileImporter = false
    @State private var showExportDialog = false
    @State private var showURLSheet = false
    @State private var urlDraft = ""
    @State private var asksApply = false

    private var diffSummary: (added: Int, updated: Int, skipped: Int) {
        guard let pack = store.stagedPack else { return (0, 0, 0) }
        let filtered = store.filteredEntries(of: pack)
        var a = 0, u = 0
        for k in filtered.keys {
            if store.keyValues[k] != nil { u += 1 } else { a += 1 }
        }
        return (a, u, pack.entries.count - filtered.count)
    }

    var body: some View {
        Form {
            Section {
                Picker("Write Mode", selection: Binding(
                    get: { store.applyMode },
                    set: { store.updateApplyMode($0) }
                )) {
                    ForEach(ConfigApplyMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Mode")
            } footer: {
                Text(store.applyMode.subtitle)
            }

            if let pack = store.stagedPack {
                let d = diffSummary
                Section("Pending Config") {
                    LabeledContent("Source", value: pack.sourceName)
                    if pack.isRemote {
                        LabeledContent("Feature Count", value: String(pack.featureCount))
                    }
                    LabeledContent("Key Count", value: String(pack.entries.count))
                    LabeledContent("Expected Changes", value: String(localized: "\(d.added) New / \(d.updated) Updated"))
                    if d.skipped > 0 {
                        LabeledContent("Excluded", value: String(d.skipped))
                    }
                    Button {
                        asksApply = true
                    } label: {
                        Label("Write to WeChat Cache", systemImage: "checkmark")
                    }
                    .disabled(!store.sandboxReady)

                    Button("Clear Pending Config", role: .destructive) {
                        store.stagedPack = nil
                    }
                }
            }

            Section {
                LabeledContent("Current Source", value: store.appliedSourceText)
                LabeledContent("Config Version", value: store.remoteTimestamp ?? String(localized: "Not Synced"))
                Button {
                    store.syncCatalog(stageForWrite: true)
                } label: {
                    Label("Sync Remote Config", systemImage: "icloud.and.arrow.down")
                }
                .disabled(store.isBusy)

                Button {
                    urlDraft = store.remoteURL
                    showURLSheet = true
                } label: {
                    Label("Set Remote URL", systemImage: "link")
                }
            } header: {
                Text("Remote Config")
            } footer: {
                Text("Only the feature list is downloaded. Writing changes only the keys in the list and always uses Merge mode.")
            }

            Section("Local Files") {
                Button {
                    showFileImporter = true
                } label: {
                    Label("Import Experiment Config", systemImage: "square.and.arrow.down")
                }
                .disabled(store.isBusy)

                Button {
                    showExportDialog = true
                } label: {
                    Label("Export Experiment Config", systemImage: "square.and.arrow.up")
                }
                .disabled(store.allEntries.isEmpty || store.isBusy)
                // 选择框挂在按钮上，iOS 26 的气泡才会指向它。
                .confirmationDialog("Export Format", isPresented: $showExportDialog, titleVisibility: .visible) {
                    Button("WCCC Encrypted (*_ABTestConfig_New.json)") {
                        if let url = store.exportCurrentConfig(encrypted: true) { onShare(url) }
                    }
                    Button("Plain JSON") {
                        if let url = store.exportCurrentConfig(encrypted: false) { onShare(url) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            }
        }
        .navigationTitle("Experiment Config")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if store.showsActivity { ProgressView() }
            }
        }
        .documentPicker(isPresented: $showFileImporter, types: [.json, .plainText, .data]) { url in
            store.importConfigFile(from: url)
        }
        .sheet(isPresented: $showURLSheet) {
            NavigationStack {
                Form {
                    Section {
                        TextField("https://...", text: $urlDraft, axis: .vertical)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("Remote JSON URL")
                    } footer: {
                        Text("Leave it empty and save to restore the default URL.")
                    }
                    Section {
                        Button("Restore Default URL") {
                            urlDraft = WCLabStore.defaultRemoteURL
                        }
                    }
                }
                .navigationTitle("Remote URL")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showURLSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            store.updateRemoteURL(urlDraft)
                            showURLSheet = false
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
        }
        .alert("Write to WeChat Cache?", isPresented: $asksApply) {
            Button("Cancel", role: .cancel) {}
            Button("Write", role: store.applyMode == .replace && store.stagedPack?.isRemote != true ? .destructive : nil) {
                store.applyStagedPack()
            }
        } message: {
            Text(store.applyMode == .replace && store.stagedPack?.isRemote != true
                 ? String(localized: "Replace mode rebuilds the whole local experiment cache. The original files are backed up first.")
                 : String(localized: "Merge mode keeps existing keys and writes the new values from the config. Make sure WeChat is fully closed."))
        }
    }
}

// MARK: - 批量写入单项过滤

struct BatchDescFilterView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var search = ""

    private var items: [LabExperiment] {
        guard !search.isEmpty else { return store.experiments }
        return store.experiments.filter { exp in
            exp.localizedTitle.localizedCaseInsensitiveContains(search)
                || (exp.localizedDesc ?? "").localizedCaseInsensitiveContains(search)
                || exp.keys.contains { $0.key.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(items) { exp in
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(exp.localizedTitle, isOn: Binding(
                            get: { !store.disabledFeatureIDs.contains(exp.id) },
                            set: { _ in store.toggleDisabledFeature(exp.id) }
                        ))
                        if let desc = exp.localizedDesc, !desc.isEmpty {
                            Text(desc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(exp.keys, id: \.key) { kv in
                            Text(kv.key)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 3)
                }
            } footer: {
                Text("Features turned off here are skipped entirely in batch writes.")
            }
        }
        .navigationTitle("Feature Filter")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search features or keys")
    }
}

// MARK: - 热更新管理（移植自 WCCC）

struct HotUpdateView: View {
    let onShare: (URL) -> Void
    @EnvironmentObject private var store: WCLabStore
    @State private var showPicker = false
    @State private var asksClear = false

    var body: some View {
        Form {
            Section("Current Status") {
                LabeledContent("Version", value: store.hotUpdate?.versionHex ?? String(localized: "No Hot Update"))
                LabeledContent("Hash", value: store.hotUpdate?.md5Short ?? String(localized: "None"))
                if let hu = store.hotUpdate, hu.zipSize > 0 {
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(hu.zipSize), countStyle: .file))
                }
                LabeledContent("Extracted Folder", value: (store.hotUpdate?.hasExtractedDir == true) ? String(localized: "Present") : String(localized: "None"))
            }

            Section {
                Button {
                    store.refreshHotUpdateStatus()
                } label: {
                    Label("Check Again", systemImage: "arrow.clockwise")
                }
                .disabled(store.containerPath == nil || store.isBusy)

                Button {
                    if let url = store.backupHotUpdate() { onShare(url) }
                } label: {
                    Label("Back Up Hot Update", systemImage: "square.and.arrow.up")
                }
                .disabled(store.hotUpdate?.zipFileName == nil || store.isBusy)

                Button {
                    showPicker = true
                } label: {
                    Label("Restore Hot Update", systemImage: "arrow.down.doc")
                }
                .disabled(store.containerPath == nil || store.isBusy)

                Button(role: .destructive) {
                    asksClear = true
                } label: {
                    Label("Clear Hot Update", systemImage: "trash")
                }
                .disabled(store.hotUpdate?.hasUpdate != true || store.isBusy)
            } header: {
                Text("Actions")
            } footer: {
                Text("Works directly on Library/Caches/Moss/WCUpdate in the WeChat container. Restart WeChat to apply.")
            }
        }
        .navigationTitle("Manage Hot Updates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if store.showsActivity { ProgressView() }
            }
        }
        .documentPicker(isPresented: $showPicker, types: [.zip]) { url in
            store.restoreHotUpdate(from: url)
        }
        .alert("Clear Hot Update?", isPresented: $asksClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { store.clearHotUpdate() }
        } message: {
            Text("This deletes the Moss/WCUpdate folder. WeChat checks for a hot update again the next time it starts.")
        }
    }
}

// MARK: - 日志与诊断

struct SessionLogView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var copied = false

    private var text: String {
        store.activityLogs.isEmpty ? String(localized: "No activity yet.") : store.activityLogs.joined(separator: "\n")
    }

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(store.activityLogs.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: text) {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(store.activityLogs.isEmpty)
            }
            ToolbarItem(placement: .topBarLeading) {
                Button("Clear") { store.clearLog() }
                    .disabled(store.activityLogs.isEmpty)
            }
        }
    }
}

// MARK: - 微信容器选择（多开）

struct ContainerPickerView: View {
    @EnvironmentObject private var store: WCLabStore
    @Environment(\.dismiss) private var dismiss
    @State private var manualPath = ""

    var body: some View {
        List {
            Section {
                ForEach(store.wechatApps) { app in
                    Button {
                        store.selectContainer(app.containerPath)
                        dismiss()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.uuid)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(app.bundleID.isEmpty ? String(localized: "Added Manually") : "(\(app.bundleID))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            if store.selectedContainerPath == app.containerPath {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Each cloned WeChat has its own container. Switching only changes which cache directory you work on.")
            }

            Section {
                TextField("/private/var/mobile/Containers/Data/Application/…/mmexpt", text: $manualPath, axis: .vertical)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") {
                    store.addManualAccount(manualPath)
                    dismiss()
                }
                .disabled(manualPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isBusy)
            } header: {
                Text("Add mmexpt Directory Manually")
            }
        }
        .navigationTitle("WeChat Container")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 账号选择（All / 单账号）

struct AccountPickerView: View {
    @EnvironmentObject private var store: WCLabStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Button {
                    store.selectAccount(nil)
                    dismiss()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("All")
                            Text("Changes are written to all \(store.accounts.count) accounts")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if store.selectedAccountPath == nil {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                ForEach(store.accounts) { account in
                    Button {
                        store.selectAccount(account.path)
                        dismiss()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(account.hashLabel)
                                .font(.callout.monospaced())
                                .foregroundStyle(Color(uiColor: .label))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if store.selectedAccountPath == account.path {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("All is the default: with several accounts, every switch writes to the cache of each account. Pick one account to change only that one.")
            }
        }
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
    }
}
