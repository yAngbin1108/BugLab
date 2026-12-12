// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCEggStore.swift
//  聊天彩蛋目录的读写：<微信容器>/Library/WechatPrivate/StoreEmotion/EmojiEggConfig，里面是 egg.xml 和掉落用的图片。
//  这个目录不分账号（+[EmoticonUtil getEmotionCommonCacheDir] 只拼了 GetLibraryCachePath），一个容器一份。
//  第一次修改前把官方的 egg.xml 和目录里原有的文件名单存到 App 的 Documents/EggBackups，
//  还原时写回原版 xml，并删掉名单外、WCLab 加进去的图片。
//

import Foundation

struct EggSnapshot: Sendable {
    let directory: String
    let xml: Data
    let images: [String: Data]
    let hasBackup: Bool
    let locked: Bool
}

actor WCEggStore {
    static let xmlName = "egg.xml"
    static let imagePrefix = "wclab_"

    nonisolated static func eggDirectory(container: String) -> String {
        (container as NSString).appendingPathComponent("Library/WechatPrivate/StoreEmotion/EmojiEggConfig")
    }

    private static var backupRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("EggBackups", isDirectory: true)
    }

    private static func backupDirectory(container: String) -> URL {
        // 多开时每个容器各一份，用容器目录名区分。
        backupRoot.appendingPathComponent((container as NSString).lastPathComponent, isDirectory: true)
    }

    private func withAccess<T>(_ dir: String, _ body: () throws -> T) throws -> T {
        let handle = WCGrantAccess(dir, nil)
        guard handle >= 0 else { throw CustomizationFailure("Couldn't access the Easter egg folder. Read again on the Lab tab first.") }
        defer { WCReleaseAccess(handle) }
        return try body()
    }

    private func fileNames(in dir: String) throws -> [String] {
        try withAccess(dir) { try FileManager.default.contentsOfDirectory(atPath: dir) }
    }

    private func read(_ path: String) -> Data? {
        WCExptStore.readFile(path, diagnostic: nil)
    }

    private func write(_ data: Data, to path: String) throws {
        var diag: NSString?
        guard WCExptStore.write(data, toPath: path, diagnostic: &diag) else {
            throw CustomizationFailure("Couldn't write \((path as NSString).lastPathComponent): \((diag as String?) ?? String(localized: "unknown"))")
        }
    }

    private static func isLocked(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0
    }

    private static func setLocked(_ path: String, _ locked: Bool) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let flags = locked ? info.st_flags | UInt32(UF_IMMUTABLE) : info.st_flags & ~UInt32(UF_IMMUTABLE)
        if flags != info.st_flags { chflags(path, flags) }
    }

    func load(container: String) throws -> EggSnapshot {
        let dir = Self.eggDirectory(container: container)
        let names = try fileNames(in: dir)
        guard names.contains(Self.xmlName), let xml = read((dir as NSString).appendingPathComponent(Self.xmlName)) else {
            throw CustomizationFailure("There's no Easter egg config yet. Open a few chats in WeChat, wait for it to download sticker resources, then read again.")
        }
        var images: [String: Data] = [:]
        for name in names where [".png", ".gif"].contains(where: name.lowercased().hasSuffix) {
            if let data = read((dir as NSString).appendingPathComponent(name)), data.count <= 4 * 1024 * 1024 {
                images[name] = data
            }
        }
        let locked = try withAccess(dir) { Self.isLocked((dir as NSString).appendingPathComponent(Self.xmlName)) }
        let backup = Self.backupDirectory(container: container).appendingPathComponent(Self.xmlName)
        return EggSnapshot(directory: dir, xml: xml, images: images,
                           hasBackup: FileManager.default.fileExists(atPath: backup.path), locked: locked)
    }

    /// 写入 egg.xml 和新图片；第一次写之前先备份官方原版。
    func save(xml: Data, newImages: [String: Data], container: String, lock: Bool) throws {
        let dir = Self.eggDirectory(container: container)
        let names = try fileNames(in: dir)
        let xmlPath = (dir as NSString).appendingPathComponent(Self.xmlName)
        guard names.contains(Self.xmlName) else { throw CustomizationFailure("Easter egg config not found.") }
        try backupIfNeeded(container: container, names: names, xmlPath: xmlPath)

        for (name, data) in newImages {
            try write(data, to: (dir as NSString).appendingPathComponent(name))
        }
        try withAccess(dir) { Self.setLocked(xmlPath, false) }
        try write(xml, to: xmlPath)
        if lock { try withAccess(dir) { Self.setLocked(xmlPath, true) } }
    }

    private func backupIfNeeded(container: String, names: [String], xmlPath: String) throws {
        let backup = Self.backupDirectory(container: container)
        let saved = backup.appendingPathComponent(Self.xmlName)
        guard !FileManager.default.fileExists(atPath: saved.path) else { return }
        guard let original = read(xmlPath), EggXML.parse(original) != nil else {
            throw CustomizationFailure("Couldn't read the original egg.xml. Nothing was changed.")
        }
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try original.write(to: saved, options: .atomic)
        let list = try JSONEncoder().encode(names.filter { $0 != Self.xmlName })
        try list.write(to: backup.appendingPathComponent("files.json"), options: .atomic)
    }

    /// 写回官方原版 egg.xml，删掉 WCLab 加的图片，然后删除备份。
    func restore(container: String) throws {
        let dir = Self.eggDirectory(container: container)
        let backup = Self.backupDirectory(container: container)
        guard let original = try? Data(contentsOf: backup.appendingPathComponent(Self.xmlName)) else {
            throw CustomizationFailure("No backup found. The Easter egg config may not have been changed.")
        }
        let kept = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: backup.appendingPathComponent("files.json")))) ?? []
        let xmlPath = (dir as NSString).appendingPathComponent(Self.xmlName)
        try withAccess(dir) { Self.setLocked(xmlPath, false) }
        try write(original, to: xmlPath)
        let added = try fileNames(in: dir).filter { $0 != Self.xmlName && !kept.contains($0) && $0.hasPrefix(Self.imagePrefix) }
        try withAccess(dir) {
            for name in added { unlink((dir as NSString).appendingPathComponent(name)) }
        }
        try? FileManager.default.removeItem(at: backup)
    }
}
