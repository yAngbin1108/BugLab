// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import Foundation

/// 精选实验的分类，由功能清单下发。
struct LabCategory: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let symbol: String
    var i18n: [String: CatalogText]? = nil

    var localizedTitle: String { CatalogText.pick(i18n)?.title ?? title }
}

struct ExptKeyValue: Codable, Hashable {
    let key: String
    let value: String
}

/// 一个功能可能要同时改好几个键，开关时按整组写入和还原。
struct LabExperiment: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let desc: String?
    let category: String?
    let keys: [ExptKeyValue]
    var i18n: [String: CatalogText]? = nil

    var localizedTitle: String { CatalogText.pick(i18n)?.title ?? title }
    var localizedDesc: String? { CatalogText.pick(i18n)?.desc ?? desc }
}

/// 清单里一种语言的文案，按语言代码（en、zh-Hant、vi）放在 i18n 里。
/// title / desc 本身是简体，旧版 App 和 WCCC 只认这两个字段。
struct CatalogText: Codable, Hashable {
    let title: String?
    let desc: String?

    /// 取界面语言对应的那份：简体用原文，繁体没翻译时也用原文，其它语言回落到英文。
    static func pick(_ i18n: [String: CatalogText]?) -> CatalogText? {
        let language = AppLanguage.code
        guard let i18n, language != "zh-Hans" else { return nil }
        return i18n[language] ?? (language.hasPrefix("zh") ? nil : i18n["en"])
    }
}

enum AppLanguage {
    /// 界面实际用的语言：en、zh-Hans、zh-Hant、vi 之一。
    static let code = Bundle.main.preferredLocalizations.first ?? "en"

    /// 拼并列的几项：中文用顿号，其它语言用逗号。
    static var listSeparator: String { code.hasPrefix("zh") ? "、" : ", " }
}

/// WCLabFeatures.json：分类 + 功能。App 里打包一份作为默认，启动时用远程的覆盖。
struct FeatureCatalog: Codable {
    let timestamp: Double?
    let categories: [LabCategory]?
    let features: [LabExperiment]
}

/// 旧版 ABTestConfigDesc.json，一项只对应一个键。
struct RemoteDescItem: Codable, Hashable {
    let key: String
    let value: String?
    let title: String?
    let desc: String?
}

struct RemoteDescPayload: Codable {
    let timestamp: Double?
    let items: [RemoteDescItem]
}

enum ConfigApplyMode: Int, CaseIterable, Identifiable {
    case merge = 0
    case replace = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .merge: return String(localized: "Merge")
        case .replace: return String(localized: "Replace")
        }
    }

    var subtitle: String {
        switch self {
        case .merge: return String(localized: "Keeps WeChat's existing experiments and only overwrites or adds the keys in the config.")
        case .replace: return String(localized: "Clears the experiment cache and rebuilds it from the config. The original is backed up before writing.")
        }
    }
}

struct AccountSpace: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let hashLabel: String

    init(path: String) {
        self.path = path
        let parent = (path as NSString).deletingLastPathComponent
        let folder = (parent as NSString).lastPathComponent
        if folder.count > 10 {
            self.hashLabel = String(folder.prefix(6)) + "…" + String(folder.suffix(4))
        } else {
            self.hashLabel = folder.isEmpty ? String(localized: "Default Account") : folder
        }
    }
}

struct ExptKeyRecord: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let value: String
    let exptId: String
    let isLabManaged: Bool
}

struct BackupItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let path: String
    let sizeText: String
    let fileCount: Int
    /// 备份来自哪个账号目录，旧备份没有记录。
    let sourceDirectory: String?

    var accountLabel: String? { sourceDirectory.map { AccountSpace(path: $0).hashLabel } }
}

struct OriginalKeySnapshot: Codable {
    let existed: Bool
    let exptId: String?
    let itemBytesBase64: String?
    let originalValue: String?
}

struct StagedConfigPack {
    let sourceName: String
    let entries: [String: String]
    /// 远程同步得到的包只含功能清单里的键，这里记下功能数用于展示。
    var featureCount: Int = 0
    let timestampText: String?
    let isRemote: Bool
}

struct HotUpdateInfo {
    let hasUpdate: Bool
    let versionHex: String?
    let md5Short: String?
    let zipFileName: String?
    let zipSize: UInt64
    let modifiedDate: Date?
    let hasExtractedDir: Bool
}

enum CuratedCatalog {
    static let bundled: FeatureCatalog = {
        guard let url = Bundle.main.url(forResource: "WCLabFeatures", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(FeatureCatalog.self, from: data) else {
            return FeatureCatalog(timestamp: nil, categories: nil, features: [])
        }
        return catalog
    }()

    /// 新格式直接解；旧版 desc（{items:[...]} 或数组）一键一项，分类按键名推断。
    static func decode(_ data: Data) -> FeatureCatalog? {
        let decoder = JSONDecoder()
        if let catalog = try? decoder.decode(FeatureCatalog.self, from: data), !catalog.features.isEmpty {
            return catalog
        }
        let legacy = (try? decoder.decode(RemoteDescPayload.self, from: data))
            ?? (try? decoder.decode([RemoteDescItem].self, from: data)).map { RemoteDescPayload(timestamp: nil, items: $0) }
        guard let legacy, !legacy.items.isEmpty else { return nil }
        let features = legacy.items.map { item in
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return LabExperiment(
                id: item.key,
                title: title.isEmpty ? item.key : title,
                desc: item.desc,
                category: inferCategory(for: item.key + " " + title),
                keys: [ExptKeyValue(key: item.key, value: item.value ?? "1")]
            )
        }
        return FeatureCatalog(timestamp: legacy.timestamp, categories: nil, features: features)
    }

    private static func inferCategory(for text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("moment") || lower.contains("sns") || lower.contains("朋友圈") {
            return "moments"
        }
        if lower.contains("chat") || lower.contains("msg") || lower.contains("album") || lower.contains("聊天") || lower.contains("图片") {
            return "chat"
        }
        if lower.contains("redesign") || lower.contains("glass") || lower.contains("ui") || lower.contains("main_frame") || lower.contains("apns") || lower.contains("session") || lower.contains("首页") || lower.contains("通知") {
            return "visual"
        }
        return "utility"
    }
}

/// 一个已安装的微信实例（多开时分身各占一个）。
struct WeChatAppInfo: Identifiable, Hashable {
    let containerPath: String
    let bundleID: String
    let displayName: String

    var id: String { containerPath }
    /// 容器目录名就是 UUID。
    var uuid: String { (containerPath as NSString).lastPathComponent }
    /// 手动添加的目录只知道容器，不知道 Bundle ID，就用容器目录名代替。
    var shortName: String { bundleID.isEmpty ? String(uuid.prefix(8)) : bundleID }
}

/// 首页右上角加号菜单里的一项。id 是微信 -[NewMainFrameRightTopMenuBtn reloadAllItems] 里的编号。
struct TopMenuEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let symbol: String
    /// 只有满足条件时微信才会生成这一项，配了也可能不显示。
    var note: String?

    var configKey: String { "TopRightMenu\(id)" }

    static let all: [TopMenuEntry] = [
        TopMenuEntry(id: "2", title: String(localized: "New Chat"), symbol: "bubble.left.and.bubble.right"),
        TopMenuEntry(id: "1", title: String(localized: "Add Contacts"), symbol: "person.badge.plus"),
        TopMenuEntry(id: "10", title: String(localized: "Scan"), symbol: "qrcode.viewfinder"),
        TopMenuEntry(id: "20", title: String(localized: "Money"), symbol: "yensign.circle", note: String(localized: "Mainland China wallets only")),
        TopMenuEntry(id: "4", title: String(localized: "Video Call"), symbol: "video", note: String(localized: "A voice call when the video entry is off")),
        TopMenuEntry(id: "9", title: String(localized: "My QR Code"), symbol: "qrcode"),
        TopMenuEntry(id: "6", title: String(localized: "Favorites"), symbol: "star"),
        TopMenuEntry(id: "11", title: String(localized: "Moments"), symbol: "camera.aperture"),
        TopMenuEntry(id: "5", title: String(localized: "My Posts"), symbol: "photo"),
        TopMenuEntry(id: "7", title: String(localized: "Pay"), symbol: "creditcard"),
        TopMenuEntry(id: "8", title: String(localized: "Sticker Gallery"), symbol: "face.smiling"),
        TopMenuEntry(id: "25", title: String(localized: "Write a Note"), symbol: "square.and.pencil", note: String(localized: "Shows up twice when the note entry experiment is on")),
        TopMenuEntry(id: "17", title: String(localized: "Broadcast Messages"), symbol: "paperplane"),
        TopMenuEntry(id: "19", title: String(localized: "Join Private Group"), symbol: "person.3"),
        TopMenuEntry(id: "18", title: String(localized: "Friend Radar"), symbol: "dot.radiowaves.left.and.right"),
        TopMenuEntry(id: "13", title: String(localized: "Shake"), symbol: "iphone.radiowaves.left.and.right"),
        TopMenuEntry(id: "14", title: String(localized: "People Nearby"), symbol: "location"),
        TopMenuEntry(id: "12", title: String(localized: "Games"), symbol: "gamecontroller"),
    ]

    static func entry(_ id: String) -> TopMenuEntry? { all.first { $0.id == id } }

    /// 微信没有任何配置时的默认顺序（showRightTopMenuBtn 里写死的）。
    static let defaultOrder = ["2", "1", "10", "4"]

    /// 按微信的规则算出当前显示顺序：
    /// 先看每项单独的 TopRightMenu<id>，按 order 从小到大；一项都没有时用旧的 TopRightMenus 列表顺序。
    static func currentOrder(_ items: [String: String]) -> [String] {
        let configured: [(id: String, order: Int64)] = all.compactMap { entry in
            guard let value = items[entry.configKey], value.contains("<Menu") else { return nil }
            return (entry.id, attribute("order", in: value).flatMap(Int64.init) ?? 0)
        }
        if !configured.isEmpty {
            return configured.sorted { $0.order < $1.order }.map(\.id)
        }
        if let legacy = items["TopRightMenus"] {
            let ids = matches(of: #"id\s*=\s*"(\d+)""#, in: legacy).filter { entry($0) != nil }
            if !ids.isEmpty { return ids }
        }
        return defaultOrder
    }

    /// 改写成指定 order；原来有配置时保留 shownew、seq 等属性，避免冒出红点。
    static func configValue(id: String, order: Int, existing: String?) -> String {
        if let existing, existing.contains("<Menu") {
            if attribute("order", in: existing) != nil {
                return existing.replacingOccurrences(of: #"order\s*=\s*"[^"]*""#, with: "order=\"\(order)\"", options: .regularExpression)
            }
            return existing.replacingOccurrences(of: #"\s*/>\s*$"#, with: " order=\"\(order)\"/>", options: .regularExpression)
        }
        return "<Menu id=\"\(id)\" shownew=\"0\" seq=\"0\" order=\"\(order)\"/>"
    }

    private static func attribute(_ name: String, in xml: String) -> String? {
        matches(of: name + #"\s*=\s*"([^"]*)""#, in: xml).first
    }

    private static func matches(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }
}
