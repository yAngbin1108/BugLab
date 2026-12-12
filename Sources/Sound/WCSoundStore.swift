// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSoundStore.swift
//  微信通知铃声的读取、试听、替换、还原。沿用 GestaltX 的 AppSoundDirectory / AppSoundCodec /
//  ContainerOriginals，容器定位与授权换成 WCLab 的 WCGrantAccess（巨魔直接读写，侧载走 worse_query 扩展）。
//

import Foundation

struct AppSoundSelection: Sendable {
    let entry: AppSoundEntry
    let current: AppSoundDirectory.File
    let duration: Double
    let canRestore: Bool
}

actor WCSoundStore {
    /// 授权微信容器 → 建目录句柄 → 执行 → 释放。巨魔下 WCGrantAccess 返回直接句柄，侧载下是沙盒扩展。
    private func withDirectory<T>(_ container: String, _ body: (AppSoundDirectory) throws -> T) throws -> T {
        guard !container.isEmpty else { throw CustomizationFailure("The device container could not be located. Read again.") }
        var method: NSString?
        let handle = WCGrantAccess(container, &method)
        guard handle >= 0 else { throw CustomizationFailure("The device container could not be located. Read again.") }
        defer { WCReleaseAccess(handle) }
        let directory = try AppSoundDirectory(container: URL(fileURLWithPath: container, isDirectory: true))
        return try body(directory)
    }

    func scan(container: String) throws -> AppSoundDirectory.Scan {
        try withDirectory(container) { try $0.scan() }
    }

    func select(_ entry: AppSoundEntry, container: String, app: String) throws -> AppSoundSelection {
        try withDirectory(container) { directory in
            let current = try directory.read(entry.path)
            guard current.device == entry.device, current.inode == entry.inode else { throw AppSoundDirectory.changed }
            let info = try AppSoundCodec.inspect(current.data, extension: (entry.path as NSString).pathExtension)
            let saved = try? directory.original(entry.path, app: app)
            return AppSoundSelection(entry: entry, current: current, duration: info.duration, canRestore: saved != nil)
        }
    }

    /// 把导入的音频转成与目标铃声同格式/采样率/声道的数据，供预览和写入。
    func prepareReplacement(from url: URL, selection: AppSoundSelection) throws -> Data {
        let (data, suffix) = try readImport(url)
        return try AppSoundCodec.replacement(data, suffix: suffix, original: selection.current.data,
                                             targetSuffix: (selection.entry.path as NSString).pathExtension)
    }

    func apply(_ data: Data, selection: AppSoundSelection, container: String, app: String) throws {
        let suffix = (selection.entry.path as NSString).pathExtension
        let output = try AppSoundCodec.inspect(data, extension: suffix)
        let target = try AppSoundCodec.inspect(selection.current.data, extension: suffix)
        guard output.format == target.format, output.sampleRate == target.sampleRate, output.channels == target.channels else {
            throw CustomizationFailure("This audio format is not supported.")
        }
        try withDirectory(container) { directory in
            let path = selection.entry.path
            let current = try directory.read(path)
            guard current.device == selection.current.device, current.inode == selection.current.inode,
                  current.data == selection.current.data else { throw AppSoundDirectory.changed }
            try directory.backup(path, app: app, file: current, replacement: data)
            try directory.replace(path, expected: current, data: data)
        }
    }

    func restore(_ selection: AppSoundSelection, container: String, app: String) throws {
        try withDirectory(container) { directory in
            let path = selection.entry.path
            let current = try directory.read(path)
            guard let saved = try? directory.original(path, app: app) else {
                throw CustomizationFailure("No saved original was found for this sound. The app may have replaced it after the last edit.")
            }
            if saved.originallyAbsent {
                try directory.removeAddedSound(path, expected: current)
            } else if current.data != saved.data {
                try directory.replace(path, expected: current, data: saved.data, mode: saved.mode, protection: saved.protection)
            }
        }
    }

    private func readImport(_ url: URL) throws -> (Data, String) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let suffix = url.pathExtension.lowercased()
        guard AppSoundDirectory.importExtensions.contains(suffix) else { throw CustomizationFailure("This audio format is not supported.") }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= AppSoundDirectory.maximumFile else {
            throw CustomizationFailure("Choose notification audio shorter than 30 seconds and smaller than 32 MB.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: AppSoundDirectory.maximumFile + 1) ?? Data()
        guard data.count <= AppSoundDirectory.maximumFile else {
            throw CustomizationFailure("Choose notification audio shorter than 30 seconds and smaller than 32 MB.")
        }
        return (data, suffix)
    }
}
