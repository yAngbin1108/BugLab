// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLaunchStore.swift
//  微信启动图：读取当前启动快照、换成自选图片、还原。沿用 GestaltX 的 LaunchArtworkDirectory /
//  LaunchArtworkImages / ContainerOriginals，容器定位与授权换成 WCLab 的 WCGrantAccess。
//

import Foundation

struct LaunchArtworkState: Sendable {
    let count: Int
    let canRestore: Bool
    let preview: Data?
    let width: Int
    let height: Int
}

actor WCLaunchStore {
    private func withDirectory<T>(_ container: String, app: String, _ body: (LaunchArtworkDirectory) throws -> T) throws -> T {
        guard !container.isEmpty, LaunchArtworkDirectory.validIdentifier(app) else {
            throw CustomizationFailure("The device container could not be located. Read again.")
        }
        var method: NSString?
        let handle = WCGrantAccess(container, &method)
        guard handle >= 0 else { throw CustomizationFailure("The device container could not be located. Read again.") }
        defer { WCReleaseAccess(handle) }
        return try body(try LaunchArtworkDirectory(container: URL(fileURLWithPath: container, isDirectory: true), identifier: app))
    }

    func state(container: String, app: String) throws -> LaunchArtworkState {
        try withDirectory(container, app: app) { directory in
            let names = try directory.names()
            var canRestore = false, preview: Data?, width = 9, height = 19
            for name in names {
                guard let file = try directory.read(name) else { continue }
                let size = try LaunchArtworkImages.dimensions(file.data)
                if preview == nil { preview = LaunchArtworkImages.preview(file.data); width = size.width; height = size.height }
                if let saved = try directory.original(name), saved.matches(file.data), file.data != saved.data { canRestore = true }
            }
            return LaunchArtworkState(count: names.count, canRestore: canRestore, preview: preview, width: width, height: height)
        }
    }

    func apply(_ photo: Data, container: String, app: String) throws -> Int {
        try withDirectory(container, app: app) { directory in
            let names = try directory.names()
            guard !names.isEmpty else {
                throw CustomizationFailure("No launch images found. Open the app once, close it, then read again.")
            }
            var before: [String: LaunchArtworkDirectory.File] = [:], replacements: [String: Data] = [:]
            var total = 0, encodedTotal = 0
            for name in names {
                guard let file = try directory.read(name) else { throw LaunchArtworkDirectory.changed }
                total += file.data.count
                guard total <= 64 * 1024 * 1024 else { throw LaunchArtworkDirectory.changed }
                let size = try LaunchArtworkImages.dimensions(file.data)
                let png = try LaunchArtworkImages.render(photo, width: size.width, height: size.height)
                encodedTotal += png.count
                guard png.count <= LaunchArtworkDirectory.maximumFile, encodedTotal <= 64 * 1024 * 1024 else {
                    throw CustomizationFailure("This image could not be used. Choose another image.")
                }
                before[name] = file; replacements[name] = png
            }
            // 先把每个原图备份好并校验，再动任何目标文件。
            for name in names { try directory.backup(name, file: before[name]!, replacement: replacements[name]!) }
            try commit(replacements, before: before, directory: directory)
            return replacements.count
        }
    }

    func restore(container: String, app: String) throws -> Int {
        try withDirectory(container, app: app) { directory in
            var before: [String: LaunchArtworkDirectory.File] = [:], replacements: [String: Data] = [:]
            var originals: [String: ContainerOriginals.Backup] = [:]
            for name in try directory.names() {
                guard let file = try directory.read(name), let saved = try directory.original(name),
                      saved.matches(file.data), saved.data != file.data else { continue }
                _ = try LaunchArtworkImages.dimensions(saved.data)
                before[name] = file; replacements[name] = saved.data; originals[name] = saved
            }
            guard !replacements.isEmpty else {
                throw CustomizationFailure("No saved original was found for this launch image.")
            }
            try commit(replacements, before: before, directory: directory, restoring: originals)
            return replacements.count
        }
    }

    private func commit(_ replacements: [String: Data], before: [String: LaunchArtworkDirectory.File], directory: LaunchArtworkDirectory,
                        restoring: [String: ContainerOriginals.Backup] = [:]) throws {
        var written: [String] = []
        do {
            for name in replacements.keys.sorted() {
                written.append(name)
                try directory.replace(name, expected: before[name]!, data: replacements[name]!,
                                      protection: restoring[name]?.protection, mode: restoring[name]?.mode)
            }
        } catch {
            var recovered = true
            for name in written.reversed() {
                do {
                    guard let current = try directory.read(name), current.data == replacements[name] else { continue }
                    try directory.replace(name, expected: current, data: before[name]!.data,
                                          protection: before[name]!.protection, mode: before[name]!.mode)
                } catch { recovered = false }
            }
            if !recovered { throw CustomizationFailure("Some files could not be restored. The backup has been kept.") }
            throw error
        }
    }
}
