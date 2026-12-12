// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  PhotoPicker.swift
//  选图片：ImagePickerButton 点了先问从相册还是从「文件」选。
//  相册用 PHPickerViewController，和 DocumentPicker 一样走 UIKit，自签名装包时也能用，不需要相册权限。
//  拿到的是原图数据，HEIC 也原样给出，交给调用方解码。
//

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotoPicker: UIViewControllerRepresentable {
    let onPick: (Data) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (Data) -> Void

        init(onPick: @escaping (Data) -> Void) { self.onPick = onPick }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [onPick] data, _ in
                guard let data else { return }
                DispatchQueue.main.async { onPick(data) }
            }
        }
    }
}

extension View {
    func photoPicker(isPresented: Binding<Bool>, onPick: @escaping (Data) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            PhotoPicker(onPick: onPick)
                .ignoresSafeArea()
        }
    }
}

/// 选图片的按钮：点了先问从相册还是从「文件」选，拿到的都是原始图片数据。
/// 选择框必须挂在按钮上：iOS 26 的 confirmationDialog 是指向挂载视图的气泡，挂在页面上会指到别处。
struct ImagePickerButton<Label: View>: View {
    let onPick: (Data) -> Void
    @ViewBuilder let label: () -> Label
    @State private var asking = false
    @State private var photos = false
    @State private var files = false

    var body: some View {
        Button(action: { asking = true }, label: label)
            .confirmationDialog("Choose Image", isPresented: $asking, titleVisibility: .hidden) {
                Button("Choose from Photos") { photos = true }
                Button("Choose from Files") { files = true }
                Button("Cancel", role: .cancel) {}
            }
            // 两个 sheet 挂在不同的视图上，iOS 16 同一视图挂多个 sheet 只有最后一个生效。
            .background(Color.clear.photoPicker(isPresented: $photos, onPick: onPick))
            .background(Color.clear.documentPicker(isPresented: $files, types: [.image]) { url in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), data.count <= 32 * 1024 * 1024 { onPick(data) }
            })
    }
}
