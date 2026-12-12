// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSoundView.swift
//  通知铃声列表：试听、替换、还原。empty.mp3 是微信的通知音，单独标注。
//

import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// 微信通知音就是 Library/Sounds/empty.mp3，列表里给它加个标。
private let kWeChatNotificationSound = "empty.mp3"

@MainActor
final class WCSoundModel: ObservableObject {
    @Published var entries: [AppSoundEntry] = []
    @Published var loading = false
    @Published var partial = false
    @Published var message: String?
    @Published var busyPath: String?

    private let store = WCSoundStore()
    private var player: AVAudioPlayer?

    func scan(container: String?) async {
        guard let container, !container.isEmpty else {
            entries = []; message = String(localized: "No WeChat container found yet."); return
        }
        loading = true; defer { loading = false }
        do {
            let scan = try await store.scan(container: container)
            entries = scan.files
            partial = scan.partial
        } catch is CancellationError {
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func preview(_ entry: AppSoundEntry, container: String, app: String) async {
        do {
            let selection = try await store.select(entry, container: container, app: app)
            try playData(selection.current.data, ext: (entry.path as NSString).pathExtension)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func stopPreview() { player?.stop(); player = nil }

    private func playData(_ data: Data, ext: String) throws {
        stopPreview()
        try AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
        try AVAudioSession.sharedInstance().setActive(true)
        let p = try AVAudioPlayer(data: data, fileTypeHint: utTypeHint(ext))
        p.prepareToPlay(); p.play()
        player = p
    }

    private func utTypeHint(_ ext: String) -> String? {
        UTType(filenameExtension: ext.lowercased())?.identifier
    }

    /// 选一个铃声，拿到可还原状态后交给调用方弹详情。
    func select(_ entry: AppSoundEntry, container: String, app: String) async -> AppSoundSelection? {
        do { return try await store.select(entry, container: container, app: app) }
        catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription; return nil }
    }

    func apply(url: URL, selection: AppSoundSelection, container: String, app: String) async {
        busyPath = selection.entry.path; defer { busyPath = nil }
        do {
            let data = try await store.prepareReplacement(from: url, selection: selection)
            try await store.apply(data, selection: selection, container: container, app: app)
            message = String(localized: "Replaced \(selection.entry.path.components(separatedBy: "/").last ?? ""). Restart WeChat to apply.")
            await scan(container: container)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func restore(selection: AppSoundSelection, container: String, app: String) async {
        busyPath = selection.entry.path; defer { busyPath = nil }
        do {
            try await store.restore(selection, container: container, app: app)
            message = String(localized: "Original sound restored. Restart WeChat to apply.")
            await scan(container: container)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

struct WCSoundView: View {
    @EnvironmentObject private var store: WCLabStore
    @StateObject private var model = WCSoundModel()
    @State private var selection: AppSoundSelection?

    private var container: String? { store.selectedContainerPath ?? store.containerPath }
    private var appID: String {
        let bid = store.wechatApps.first { $0.containerPath == container }?.bundleID
        return (bid?.isEmpty == false ? bid! : "com.tencent.xin")
    }

    var body: some View {
        List {
            if model.loading && model.entries.isEmpty {
                Section { HStack { ProgressView(); Text("Reading…").foregroundStyle(.secondary) } }
            } else if model.entries.isEmpty {
                EmptyStatePlaceholder("No Sound Files",
                                      systemImage: "bell.slash",
                                      description: Text(container == nil ? String(localized: "Find the WeChat container on the Lab tab first.") : String(localized: "The WeChat container has no Library/Sounds folder.")))
            } else {
                Section {
                    ForEach(model.entries) { entry in
                        Button {
                            Task {
                                guard let c = container else { return }
                                selection = await model.select(entry, container: c, app: appID)
                            }
                        } label: { row(entry) }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("empty.mp3 is WeChat's notification sound. Replace it to change the alert sound.")
                        Text("Not every file here is a sound WeChat currently uses. Play it first, then replace it.")
                        if model.partial { Text("Some folders couldn't be read completely (limited container access).").foregroundStyle(.orange) }
                    }
                }
            }
        }
        .navigationTitle("Notification Sounds")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: container) { await model.scan(container: container) }
        .onDisappear { model.stopPreview() }
        .sheet(item: Binding(get: { selection.map { SoundSheetItem(selection: $0) } },
                             set: { if $0 == nil { selection = nil } })) { item in
            NavigationStack {
                SoundDetailView(selection: item.selection, container: container ?? "", app: appID, model: model) {
                    selection = nil
                }
            }
            .presentationDetents([.medium])
        }
        .alert("Notification Sounds", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK", role: .cancel) { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

    private func row(_ entry: AppSoundEntry) -> some View {
        let name = entry.path.components(separatedBy: "/").last ?? entry.path
        let isNotification = name == kWeChatNotificationSound
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.body)
                        .foregroundStyle(.primary)
                    if isNotification {
                        Text("Notification")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tint)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                }
                Text(entry.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(byteLabel(entry.bytes))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    private func byteLabel(_ bytes: Int64) -> String {
        bytes < 1024 ? "\(bytes) B" : String(format: "%.0f KB", Double(bytes) / 1024)
    }
}

private struct SoundSheetItem: Identifiable {
    let selection: AppSoundSelection
    var id: String { selection.entry.id }
}

struct SoundDetailView: View {
    let selection: AppSoundSelection
    let container: String
    let app: String
    @ObservedObject var model: WCSoundModel
    var onClose: () -> Void

    @State private var picking = false

    private var name: String { selection.entry.path.components(separatedBy: "/").last ?? selection.entry.path }
    private var isBusy: Bool { model.busyPath == selection.entry.path }

    var body: some View {
        List {
            Section {
                LabeledContent("File", value: name)
                LabeledContent("Path", value: selection.entry.path)
                LabeledContent("Duration", value: String(localized: "\(String(format: "%.1f", selection.duration)) s"))
            } footer: {
                if name == kWeChatNotificationSound {
                    Text("This is WeChat's notification sound. After replacing it, new messages play the new sound.")
                }
            }

            Section {
                Button {
                    Task { await model.preview(selection.entry, container: container, app: app) }
                } label: { Label("Play", systemImage: "play.circle") }

                Button {
                    picking = true
                } label: { Label("Replace With…", systemImage: "square.and.arrow.down") }
                .disabled(isBusy)

                if selection.canRestore {
                    Button(role: .destructive) {
                        Task { await model.restore(selection: selection, container: container, app: app); onClose() }
                    } label: { Label("Restore Original Sound", systemImage: "arrow.uturn.backward") }
                    .disabled(isBusy)
                }
            } footer: {
                Text("Imported audio is converted to the same format, sample rate and channels as the original. Restart WeChat after replacing.")
            }

            if isBusy {
                Section { HStack { ProgressView(); Text("Processing…").foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { model.stopPreview(); onClose() } } }
        .documentPicker(isPresented: $picking, types: audioTypes) { url in
            Task { await model.apply(url: url, selection: selection, container: container, app: app); onClose() }
        }
    }

    private var audioTypes: [UTType] {
        ["wav", "caf", "aif", "aiff", "m4a", "mp3", "aac", "flac"].compactMap { UTType(filenameExtension: $0) } + [.audio]
    }
}
