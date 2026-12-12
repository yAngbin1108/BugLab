// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLaunchView.swift
//  微信启动图：预览当前启动快照、换成自选图片、还原。
//

import SwiftUI
import UIKit

@MainActor
final class WCLaunchModel: ObservableObject {
    @Published var state: LaunchArtworkState?
    @Published var loading = false
    @Published var busy = false
    @Published var message: String?

    private let store = WCLaunchStore()

    func load(container: String?, app: String) async {
        guard let container, !container.isEmpty else { state = nil; message = String(localized: "No WeChat container found yet."); return }
        loading = true; defer { loading = false }
        do { state = try await store.state(container: container, app: app) }
        catch { message = describe(error); state = nil }
    }

    func apply(photo: Data, container: String, app: String) async {
        busy = true; defer { busy = false }
        do {
            guard photo.count <= LaunchArtworkImages.maximumPhoto else {
                throw CustomizationFailure("This image could not be used. Choose another image.")
            }
            let count = try await store.apply(photo, container: container, app: app)
            message = String(localized: "Replaced \(count) launch images. Restart WeChat to apply.")
            await load(container: container, app: app)
        } catch { message = describe(error) }
    }

    func restore(container: String, app: String) async {
        busy = true; defer { busy = false }
        do {
            let count = try await store.restore(container: container, app: app)
            message = String(localized: "Restored \(count) launch images. Restart WeChat to apply.")
            await load(container: container, app: app)
        } catch { message = describe(error) }
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

struct WCLaunchView: View {
    @EnvironmentObject private var store: WCLabStore
    @StateObject private var model = WCLaunchModel()

    private var container: String? { store.selectedContainerPath ?? store.containerPath }
    private var appID: String {
        let bid = store.wechatApps.first { $0.containerPath == container }?.bundleID
        return (bid?.isEmpty == false ? bid! : "com.tencent.xin")
    }

    var body: some View {
        List {
            Section {
                if let data = model.state?.preview, let image = UIImage(data: data) {
                    HStack {
                        Spacer()
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 360)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.quaternary))
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(Color.clear)
                } else if model.loading {
                    HStack { ProgressView(); Text("Reading…").foregroundStyle(.secondary) }
                } else {
                    EmptyStatePlaceholder("No Launch Images",
                                          systemImage: "photo.on.rectangle",
                                          description: Text(container == nil ? String(localized: "Find the WeChat container on the Lab tab first.") : String(localized: "Open WeChat once and close it so the system creates launch snapshots, then read again.")))
                }
            } header: {
                Text("Current Launch Image")
            } footer: {
                if let s = model.state, s.count > 0 {
                    Text("Snapshots: \(s.count), resolution \(s.width)×\(s.height).")
                }
            }

            if model.state?.count ?? 0 > 0 {
                Section {
                    ImagePickerButton(onPick: { photo in
                        Task { if let c = container { await model.apply(photo: photo, container: c, app: appID) } }
                    }) { Label("Use My Own Image", systemImage: "photo") }
                    .disabled(model.busy)

                    if model.state?.canRestore == true {
                        Button(role: .destructive) {
                            Task { if let c = container { await model.restore(container: c, app: appID) } }
                        } label: { Label("Restore Original Launch Image", systemImage: "arrow.uturn.backward") }
                        .disabled(model.busy)
                    }
                } footer: {
                    Text("The image is center-cropped to fill each snapshot's resolution. Restart WeChat after replacing.")
                }
            }

            if model.busy {
                Section { HStack { ProgressView(); Text("Processing…").foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle("Launch Image")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: container) { await model.load(container: container, app: appID) }
        .alert("Launch Image", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK", role: .cancel) { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

}
