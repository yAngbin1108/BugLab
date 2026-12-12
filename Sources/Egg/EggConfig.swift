// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  EggConfig.swift
//  彩蛋条目的可编辑字段，和 egg.xml 节点之间来回转换。
//
//  格式由微信 8.0.81 的 -[MMEasterEggMgr initEggWithConfigDirPath:] 确认：
//    <Item>     旧格式：一张图 FileName + AnimType（样式 0–3）
//    <ItemNew>  新格式：ClientEggVersion，可写多个 NewAnimType fileName=…（样式 0–4）；
//               EffectType=1 时播放 MagicEmojiEffectId 指定的满屏动画；Type≥2 是带服务端活动的彩蛋
//  BeginDate / EndDate 写在条目属性上，格式 yyyy-MM-d；viewcount 最多 60。
//  ClientEggVersion 为 13 时会检查 SupportedCliVers，新建的条目写 12 跳过。
//

import Foundation

struct EggKeyword: Identifiable, Hashable {
    let id = UUID()
    var text: String
    /// 官方关键词带的语言标记，原样保留。
    var lang: String?
}

struct EggDrop: Identifiable, Hashable {
    let id = UUID()
    var fileName: String
    var style: Int = 0
    var count: Int = 24
    var minSize: Int = 30
    var maxSize: Int = 40
    /// 新选的图片，保存时写进目录。
    var newImage: Data?
}

struct EggItem: Identifiable {
    let id = UUID()
    var name: String
    var isNewFormat: Bool
    var keywords: [EggKeyword]
    var begin: Date?
    var end: Date?
    var drops: [EggDrop]
    /// 满屏动画 id；为 nil 时是掉落图片。
    var magicEffect: String?
    /// Type≥2 是活动彩蛋，触发后要服务端配合。
    var activityType: Int

    /// 编辑过日期时去掉官方的时分偏移，避免和新日期叠加。
    var datesEdited = false

    static let maxCount = 60

    var maxStyle: Int { isNewFormat ? 4 : 3 }
    var isMagic: Bool { magicEffect != nil }

    var displayName: String {
        switch name {
        case "Birthday Egg": return String(localized: "Birthday")
        case "Miss Egg": return String(localized: "Miss You")
        case "Kiss Egg": return String(localized: "Kiss")
        default: return name.isEmpty ? String(localized: "Untitled") : name
        }
    }

    var isExpired: Bool {
        guard let end else { return false }
        return Calendar.current.startOfDay(for: end).addingTimeInterval(86400) < Date()
    }

    static func blank() -> EggItem {
        EggItem(name: "", isNewFormat: true, keywords: [], begin: nil, end: nil, drops: [], magicEffect: nil, activityType: 0)
    }
}

enum EggConfig {
    static let itemNames: Set<String> = ["Item", "ItemNew"]

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-d"
        return formatter
    }()

    /// 写出时补零，微信用 yyyy-MM-d 解析也认。
    private static let outputFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func items(in root: EggNode) -> [(node: EggNode, item: EggItem)] {
        root.children.filter { itemNames.contains($0.name) }.map { ($0, item(from: $0)) }
    }

    static func item(from node: EggNode) -> EggItem {
        let isNew = node.name == "ItemNew"
        let keywords = node.children(named: "KeyWord").compactMap { keyword -> EggKeyword? in
            guard let text = keyword.text, !text.isEmpty else { return nil }
            return EggKeyword(text: text, lang: keyword.attribute("lang"))
        }
        var drops: [EggDrop] = node.children(named: "NewAnimType").compactMap { anim in
            guard let file = anim.attribute("fileName") else { return nil }
            return drop(file: file, from: anim)
        }
        if drops.isEmpty, let file = node.child("FileName")?.text {
            drops.append(drop(file: file, from: node.child("AnimType")))
        }
        let effect = node.child("EffectType")?.text.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let magic = effect == 1 ? node.child("MagicEmojiEffectId")?.text : nil
        let type = node.child("Type")?.text.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        return EggItem(name: node.attribute("name") ?? "",
                       isNewFormat: isNew,
                       keywords: keywords,
                       begin: node.attribute("BeginDate").flatMap(dateFormatter.date(from:)),
                       end: node.attribute("EndDate").flatMap(dateFormatter.date(from:)),
                       drops: magic == nil ? drops : [],
                       magicEffect: magic,
                       activityType: type)
    }

    private static func drop(file: String, from anim: EggNode?) -> EggDrop {
        let int: (String, Int) -> Int = { key, fallback in anim?.attribute(key).flatMap { Int($0) } ?? fallback }
        return EggDrop(fileName: file,
                       style: anim?.text.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0,
                       count: min(int("viewcount", 30), EggItem.maxCount),
                       minSize: int("minSize", 30),
                       maxSize: int("maxSize", 40))
    }

    /// 把编辑后的字段写回节点；新条目传入新建的 ItemNew。
    static func apply(_ item: EggItem, to node: EggNode) {
        node.setAttribute("name", item.name.isEmpty ? nil : item.name)
        if node.attribute("reportType") == nil { node.setAttribute("reportType", "0") }
        if item.datesEdited {
            node.setAttribute("BeginDate", item.begin.map(outputFormatter.string(from:)))
            node.setAttribute("EndDate", item.end.map(outputFormatter.string(from:)))
            node.setAttribute("BeginTimeInterval", nil)
            node.setAttribute("EndTimeInterval", nil)
        }

        // 关键词放回原来的位置；原来没有就放在最前面（ItemNew 放在 ClientEggVersion 后）。
        let anchor = node.children.firstIndex { $0.name == "KeyWord" }
            ?? (node.children.firstIndex { $0.name == "ClientEggVersion" }.map { $0 + 1 } ?? 0)
        node.children.removeAll { $0.name == "KeyWord" }
        let keywordNodes = item.keywords.map { keyword -> EggNode in
            EggNode("KeyWord", attributes: keyword.lang.map { [("lang", $0)] } ?? [], text: keyword.text)
        }
        node.children.insert(contentsOf: keywordNodes, at: min(anchor, node.children.count))

        if let magic = item.magicEffect {
            node.setChildText("EffectType", "1")
            node.setChildText("MagicEmojiEffectId", magic)
            node.children.removeAll { ["FileName", "AnimType", "NewAnimType"].contains($0.name) }
            return
        }
        node.setChildText("EffectType", nil)
        node.setChildText("MagicEmojiEffectId", nil)
        node.children.removeAll { ["FileName", "AnimType", "NewAnimType"].contains($0.name) }
        if item.isNewFormat {
            for drop in item.drops {
                node.children.append(EggNode("NewAnimType", attributes: attributes(of: drop, withFile: true), text: String(drop.style)))
            }
        } else if let drop = item.drops.first {
            node.children.append(EggNode("FileName", text: drop.fileName))
            node.children.append(EggNode("AnimType", attributes: attributes(of: drop, withFile: false), text: String(drop.style)))
        }
    }

    static func newNode() -> EggNode {
        let node = EggNode("ItemNew")
        node.children.append(EggNode("ClientEggVersion", text: "12"))
        node.children.append(EggNode("Type", text: "0"))
        return node
    }

    private static func attributes(of drop: EggDrop, withFile: Bool) -> [(key: String, value: String)] {
        var list: [(key: String, value: String)] = withFile ? [("fileName", drop.fileName)] : []
        list.append(("viewcount", String(min(max(drop.count, 1), EggItem.maxCount))))
        list.append(("minSize", String(drop.minSize)))
        list.append(("maxSize", String(max(drop.maxSize, drop.minSize))))
        return list
    }
}
