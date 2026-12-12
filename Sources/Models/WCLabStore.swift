// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import Foundation
import SwiftUI

/// 一次环境检测的结果，从后台线程带回主线程。
struct EnvironmentDetection {
    var groupName: String
    var apps: [WeChatAppInfo]
    var chosenPath: String?
    var containerPath: String?
    var accountDirectories: [String]
    var canGrant: Bool
    var grantReason: String?
    var hotStatus: WCLabHotUpdateStatus?
}

/// 正在跑环境检测的 store。用强引用身份比较：主 actor 上读，读写都在主 actor。
@MainActor
enum EnvironmentRunGate {
    static var running = Set<ObjectIdentifier>()
}

/// 顶层、不隔离任何 actor 的启动器。主线程不在任何环节里等它，
/// 同时自带超时：C 层真的卡住时也能把结果交回去，界面不被拖住。
enum WCLabLauncher {
    static func detect(timeout: TimeInterval = 40) async -> EnvironmentDetection? {
        await withCheckedContinuation { (continuation: CheckedContinuation<EnvironmentDetection?, Never>) in
            let box = DetectionBox(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                WCLogMark("detect: worker running")
                let result = WCLabStore.detectEnvironment()
                WCLogMark("detect: worker finished")
                box.finish(result)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                box.finish(nil)
            }
        }
    }

    /// 只让第一个结果生效：正常返回之后再超时也不会二次 resume。
    private final class DetectionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<EnvironmentDetection?, Never>?
        init(_ continuation: CheckedContinuation<EnvironmentDetection?, Never>) {
            self.continuation = continuation
        }
        func finish(_ value: EnvironmentDetection?) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
}

@MainActor
final class WCLabStore: ObservableObject {
    /// 固定在 wclab 这个 Release，不跟 WCCC 的 latest 走。
    static let defaultRemoteURL = "https://github.com/huami1314/WCABTestConfig/releases/download/wclab/WCLabFeatures.json"

    // MARK: - 环境与沙盒状态
    @Published var sandboxReady: Bool = false
    /// 选中的逃逸通道：0 = hotd0g（默认），1 = worse_query。
    @Published var escaperMethod: Int = Int(WCEscaperMethodSelected().rawValue)
    @Published var sandboxStatusText: String = String(localized: "Not Loaded")
    @Published var appGroupName: String = String(localized: "Not Resolved")
    @Published var containerPath: String?
    @Published var accounts: [AccountSpace] = []
    @Published var selectedAccountPath: String?
    @Published var appGroupCandidates: [String] = []
    @Published var wechatApps: [WeChatAppInfo] = []
    @Published var selectedContainerPath: String?

    // MARK: - 实验缓存数据
    @Published var allEntries: [ExptKeyRecord] = []
    @Published var keyValues: [String: String] = [:]

    // MARK: - 精选实验与远程清单
    /// 当前生效的功能清单：远程同步过就用远程的，否则用打包的默认清单。
    @Published var catalog: FeatureCatalog = CuratedCatalog.bundled
    @Published var remoteTimestamp: String?
    /// 批量写入时跳过的功能 id（旧版一键一项时 id 就是键名，存储兼容）。
    @Published var disabledFeatureIDs: Set<String> = []
    @Published var remoteURL: String = WCLabStore.defaultRemoteURL
    @Published var applyMode: ConfigApplyMode = .merge
    @Published var appliedSource: String = "official"
    @Published var stagedPack: StagedConfigPack?

    // MARK: - 热更新 & 备份 & 日志 & 弹窗
    @Published var hotUpdate: HotUpdateInfo?
    @Published var backups: [BackupItem] = []
    @Published var isBusy: Bool = false
    /// 只有耗时操作（检测、批量写入、整包应用）才显示右上角转圈，单个开关写入不显示，避免闪。
    @Published var showsActivity: Bool = false
    @Published var activityLogs: [String] = []
    @Published var message: String?
    @Published var lockAfterWrite: Bool = false
    /// 第一个账号的动态配置，读不到为 nil。
    @Published var dynaCfg: WCLabDynaCfg?
    @Published var cacheLocked: Bool = false

    private let defaults = UserDefaults.standard
    private let kRemoteURL = "wclab.remoteURL"
    private let kApplyMode = "wclab.applyMode"
    private let kAppliedSource = "wclab.appliedSource"
    private let kRemoteTimestamp = "wclab.remoteTimestamp"
    private let kCatalog = "wclab.catalog"
    private let kDisabledKeys = "wclab.disabledBatchKeys"
    private let kLockAfterWrite = "wclab.lockAfterWrite"
    private let kContainerPath = "wclab.containerPath"
    private let kAccountPath = "wclab.accountPath"
    private var logObservers: [NSObjectProtocol] = []

    init() {
        loadPreferences()
        refreshBackups()
        for name in ["WCLab.worse_query.log", "WCLab.sandbox.log"] {
            let tag = name.hasSuffix("sandbox.log") ? String(localized: "Sandbox") : "worse_query"
            let observer = NotificationCenter.default.addObserver(
                forName: Notification.Name(name),
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let text = note.userInfo?["message"] as? String else { return }
                Task { @MainActor in self?.appendLog("[\(tag)] \(text)") }
            }
            logObservers.append(observer)
        }
    }

    /// 配置来源存的是固定标记（本地文件存文件名），显示时再翻译；也认旧版存的中文。
    var appliedSourceText: String {
        switch appliedSource {
        case "official", "官方": return String(localized: "Official")
        case "remote", "远程", "远程配置": return String(localized: "Remote Config")
        case "backup", "备份还原": return String(localized: "Backup Restore")
        default: return appliedSource
        }
    }

    var activeAccount: AccountSpace? {
        accounts.first { $0.path == selectedAccountPath } ?? accounts.first
    }

    /// 当前生效的实验目录：选了具体账号就是那一个，选「全部账号」就是全部。
    var targetDirectories: [String] {
        if let path = selectedAccountPath, !path.isEmpty { return [path] }
        return accounts.map(\.path)
    }

    var displayDirectory: String? { targetDirectories.first }

    var accountSelectionLabel: String {
        if let path = selectedAccountPath,
           let account = accounts.first(where: { $0.path == path }) {
            return account.hashLabel
        }
        guard !accounts.isEmpty else { return String(localized: "Not Found") }
        return String(localized: "All (\(accounts.count) accounts)")
    }

    /// 日志里带上版本号，方便确认装的到底是哪一版。
    var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }

    // MARK: - 模拟器预览数据（仅 Simulator 构建）

    #if targetEnvironment(simulator)
    func loadSimulatorPreviewData() {
        sandboxReady = true
        sandboxStatusText = String(localized: "Connected")
        containerPath = "/private/var/mobile/Containers/Data/Application/8B91C2A4-3E12-4F55-9A10-1234567890AB"
        wechatApps = [
            WeChatAppInfo(containerPath: "/private/var/mobile/Containers/Data/Application/8B91C2A4-3E12-4F55-9A10-1234567890AB",
                          bundleID: "com.tencent.xin", displayName: "WeChat"),
            WeChatAppInfo(containerPath: "/private/var/mobile/Containers/Data/Application/C3F0A1B2-77DE-4C88-9E30-ABCDEF123456",
                          bundleID: "com.tencent.xin.duplicate", displayName: "WeChat Clone")
        ]
        selectedContainerPath = wechatApps.first?.containerPath
        let acc = AccountSpace(path: "/private/var/mobile/Containers/Data/Application/8B91C2A4/Library/Caches/9f86d081884c7d659a2feaa0c55ad015/mmexpt")
        let acc2 = AccountSpace(path: "/private/var/mobile/Containers/Data/Application/8B91C2A4/Library/Caches/3c59dc048e8850243be8079a5c74d079/mmexpt")
        accounts = [acc, acc2]
        selectedAccountPath = nil
        appliedSource = "remote"
        remoteTimestamp = "2026-10-30 14:20"

        let demoEntries: [ExptKeyRecord] = [
            ExptKeyRecord(key: "clicfg_ios26_redesign_enabled", value: "1", exptId: "2130706433", isLabManaged: true),
            ExptKeyRecord(key: "clicfg_chat_album_pagesheet_mode", value: "1", exptId: "2130706434", isLabManaged: true),
            ExptKeyRecord(key: "clicfg_msg_media_group_enabled", value: "2", exptId: "2130706435", isLabManaged: true),
            ExptKeyRecord(key: "clicfg_main_frame_menu_search_entry", value: "1", exptId: "1089142", isLabManaged: false),
            ExptKeyRecord(key: "clicfg_main_session_aggregation_enable", value: "1", exptId: "1089310", isLabManaged: false),
            ExptKeyRecord(key: "clicfg_apns_content_new_setting_ui", value: "0", exptId: "1075511", isLabManaged: false),
            ExptKeyRecord(key: "clicfg_moments_flutter_user_page", value: "0", exptId: "1092004", isLabManaged: false),
            ExptKeyRecord(key: "clicfg_multimsg_copy_open_type", value: "1", exptId: "1081120", isLabManaged: false),
            ExptKeyRecord(key: "clicfg_voip_ignore_ability_enhancement", value: "1", exptId: "1088402", isLabManaged: false),
            ExptKeyRecord(key: "backend_finder_like_icon", value: "1", exptId: "1042100", isLabManaged: false),
            ExptKeyRecord(key: "clicfg_ting_single_audio_auto_play", value: "0", exptId: "1053901", isLabManaged: false)
        ]
        allEntries = demoEntries.sorted { $0.key < $1.key }
        keyValues = Dictionary(uniqueKeysWithValues: demoEntries.map { ($0.key, $0.value) })
        hotUpdate = HotUpdateInfo(
            hasUpdate: true,
            versionHex: "0x18005136",
            md5Short: "a84c91f20e",
            zipFileName: "0x18005136_updateData.zip",
            zipSize: 438_272,
            modifiedDate: Date(),
            hasExtractedDir: true
        )
        backups = [
            BackupItem(name: "20261206-162015", path: "/tmp/b1", sizeText: "328.4 KB", fileCount: 2, sourceDirectory: acc.path),
            BackupItem(name: "20261206-154208", path: "/tmp/b2", sizeText: "326.1 KB", fileCount: 2, sourceDirectory: acc2.path)
        ]
        activityLogs = [
            "[16:20:15] " + String(localized: "Wrote clicfg_ios26_redesign_enabled = 1 and verified it"),
            "[16:18:02] " + String(localized: "Read OK: 3599 keys (key 112.1 KB / item 216.2 KB)"),
            "[16:18:01] " + String(localized: "Environment check done: connected, 1 account directory found")
        ]
    }
    #endif

    // MARK: - 持久化偏好

    private func loadPreferences() {
        if let savedURL = defaults.string(forKey: kRemoteURL), !savedURL.isEmpty {
            // 以前存的是 WCCC 的配置地址，WCLab 不再读那些文件，回到默认清单。
            if savedURL.contains("/releases/latest/download/") {
                defaults.removeObject(forKey: kRemoteURL)
            } else {
                remoteURL = savedURL
            }
        }
        if let mode = ConfigApplyMode(rawValue: defaults.integer(forKey: kApplyMode)) {
            applyMode = mode
        }
        if let src = defaults.string(forKey: kAppliedSource), !src.isEmpty {
            appliedSource = src
        }
        remoteTimestamp = defaults.string(forKey: kRemoteTimestamp)
        if let arr = defaults.stringArray(forKey: kDisabledKeys) {
            disabledFeatureIDs = Set(arr)
        }
        if let data = defaults.data(forKey: kCatalog),
           let saved = try? JSONDecoder().decode(FeatureCatalog.self, from: data), !saved.features.isEmpty {
            catalog = saved
        }
        for legacy in ["wclab.remoteDesc", "wclab.remoteFeatures", "wclab.knownContainers"] {
            defaults.removeObject(forKey: legacy)
        }
        // 清掉旧版按 hashValue 存的快照，它们重启后已经对不上任何目录。
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("wclab.orig.") && !key.contains("|") {
            defaults.removeObject(forKey: key)
        }
        // 首次安装默认开启：微信启动后会把内存里的实验表写回，不锁就白改。
        lockAfterWrite = defaults.object(forKey: kLockAfterWrite) == nil ? true : defaults.bool(forKey: kLockAfterWrite)
    }


    var categories: [LabCategory] {
        catalog.categories ?? CuratedCatalog.bundled.categories ?? []
    }

    var experiments: [LabExperiment] {
        catalog.features.filter { !$0.keys.isEmpty }
    }

    /// 某个分类下的功能；清单里没写分类或写了不存在的分类，归到最后一个分类。
    func experiments(in category: LabCategory) -> [LabExperiment] {
        let ids = Set(categories.map(\.id))
        let fallback = categories.last?.id
        return experiments.filter { exp in
            let id = exp.category.flatMap { ids.contains($0) ? $0 : nil } ?? fallback
            return id == category.id
        }
    }

    // MARK: - 原始快照记录（用于关闭开关精准还原）

    /// 用目录路径本身做键：String.hashValue 每次启动都会变，之前存的快照重启后就找不到了。
    private nonisolated func snapshotStorageKey(dir: String, key: String) -> String {
        "wclab.orig.\(dir)|\(key)"
    }

    /// 要整表读一遍缓存，在后台线程调用。
    private nonisolated func saveOriginalSnapshotIfNeeded(dir: String, key: String) {
        let storageKey = snapshotStorageKey(dir: dir, key: key)
        guard UserDefaults.standard.data(forKey: storageKey) == nil else { return }
        let st = WCLabExptEngine.state(forKey: key, inDirectory: dir)
        let snap = OriginalKeySnapshot(
            existed: st.exists,
            exptId: st.exptId,
            itemBytesBase64: st.itemBytes?.base64EncodedString(),
            originalValue: st.value
        )
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private nonisolated func loadOriginalSnapshot(dir: String, key: String) -> OriginalKeySnapshot? {
        let storageKey = snapshotStorageKey(dir: dir, key: key)
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(OriginalKeySnapshot.self, from: data)
    }

    private nonisolated func clearOriginalSnapshot(dir: String, key: String) {
        UserDefaults.standard.removeObject(forKey: snapshotStorageKey(dir: dir, key: key))
    }

    // MARK: - 环境检测与自动定位

    func bootstrapEnvironment(showError: Bool = false) {
        let owner = ObjectIdentifier(self)
        guard !EnvironmentRunGate.running.contains(owner) else { return }
        EnvironmentRunGate.running.insert(owner)
        showsActivity = true
        WCLogMark("detect: begin")

        // 看门狗：C 层万一卡住（某个 XPC 调用要不到回复、目录扫描跑不完），
        // 45 秒后也要把界面恢复成"可操作"，不能一直转圈。
        let watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45 * 1_000_000_000)
            guard let self, EnvironmentRunGate.running.contains(owner) else { return }
            EnvironmentRunGate.running.remove(owner)
            self.showsActivity = false
            WCLogMark("detect: watchdog fired, env check still blocked")
            self.appendLog(String(localized: "Environment check is taking too long and was left running in the background. Open About ▸ Sandbox Self-Check to see where it stops."))
            self.message = String(localized: "Environment check is taking too long. The app stays usable; run the sandbox self-check to see where it stops.")
        }

        Task { @MainActor [weak self] in
            // 关键：走顶层的 nonisolated 启动器 + 全局队列，主 actor 完全不参与阻塞。
            let detection = await WCLabLauncher.detect()
            watchdog.cancel()
            EnvironmentRunGate.running.remove(owner)
            guard let self else { return }
            self.showsActivity = false
            guard let detection else {
                WCLogMark("detect: gave up (no result)")
                self.appendLog(String(localized: "Environment check did not return. Open About ▸ Sandbox Self-Check and read the log."))
                return
            }
            WCLogMark("detect: result apps=\(detection.apps.count) canGrant=\(detection.canGrant)")
            self.apply(detection, showError: showError)
            if let dir = self.displayDirectory {
                await self.reloadActiveSnapshotAsync(dir: dir)
            }
        }
    }

    /// 真正干活的地方：全部跑在后台队列上，不碰 UI 状态。
    nonisolated static func detectEnvironment() -> EnvironmentDetection {
        do {
            let group = WCResolvedAppGroup() ?? String(localized: "No App Group Available")
            let apps = WCWeChatApps().map {
                WeChatAppInfo(containerPath: $0.containerPath,
                              bundleID: $0.bundleID,
                              displayName: $0.displayName)
            }

            // 优先用上次选的；它没有账号时换一个有账号的，不停在没登录过的新微信上。
            let savedPath = UserDefaults.standard.string(forKey: "wclab.containerPath")
            var chosen = apps.first { $0.containerPath == savedPath } ?? apps.first
            var dirs: [String] = []
            if let first = chosen {
                dirs = WCExptDirectoriesInContainer(first.containerPath, nil)
                if dirs.isEmpty {
                    for app in apps where app != first {
                        let found = WCExptDirectoriesInContainer(app.containerPath, nil)
                        if !found.isEmpty {
                            chosen = app
                            dirs = found
                            break
                        }
                    }
                }
            }
            if let chosen { WCSetPreferredContainer(chosen.containerPath) }
            let container = chosen?.containerPath

            // 只对真实容器申请扩展：父目录不是注册容器，containermanagerd 不会签发 token。
            var grantMethod: NSString?
            var canGrant = false
            if let container {
                let handle = WCGrantAccess(container, &grantMethod)
                if handle >= 0 {
                    WCReleaseAccess(handle)
                    canGrant = true
                }
            }

            let hotStatus = container.map { WCLabHotUpdate.inspect(inContainer: $0) }
            return EnvironmentDetection(groupName: group,
                                        apps: apps,
                                        chosenPath: chosen?.containerPath,
                                        containerPath: container,
                                        accountDirectories: dirs,
                                        canGrant: canGrant,
                                        grantReason: grantedReason(grantMethod: grantMethod, canGrant: canGrant),
                                        hotStatus: hotStatus)
        }
    }

    private nonisolated static func grantedReason(grantMethod: NSString?, canGrant: Bool) -> String? {
        if canGrant { return nil }
        if let text = grantMethod as String?, !text.isEmpty { return text }
        return WCSandboxLastReason()
    }

    private func apply(_ detection: EnvironmentDetection, showError: Bool) {
        appGroupName = detection.groupName
        appGroupCandidates = WCAppGroupCandidates()
        wechatApps = detection.apps
        selectedContainerPath = detection.chosenPath ?? detection.containerPath
        sandboxReady = detection.canGrant
        sandboxStatusText = detection.canGrant ? String(localized: "Connected") : String(localized: "Unavailable")
        containerPath = detection.containerPath
        accounts = detection.accountDirectories.map(AccountSpace.init(path:))
        let savedAccount = defaults.string(forKey: kAccountPath)
        if let savedAccount, !savedAccount.isEmpty,
           accounts.contains(where: { $0.path == savedAccount }) {
            selectedAccountPath = savedAccount
        } else {
            selectedAccountPath = nil   // 默认全部账号
        }
        if let hs = detection.hotStatus { applyHotUpdate(hs) }
        refreshCacheLockState()
        let containerState = detection.containerPath == nil ? String(localized: "not found") : String(localized: "found")
        appendLog(String(localized: "Environment check v\(appVersion): \(sandboxStatusText), WeChat container \(containerState), account directories: \(accounts.count)"))
        for app in detection.apps {
            let bundleID = app.bundleID.isEmpty ? String(localized: "unknown Bundle ID") : app.bundleID
            appendLog(String(localized: "WeChat: \(bundleID) → \(app.uuid)"))
        }
        if !detection.canGrant {
            appendLog(String(localized: "Container access failed: \(detection.grantReason ?? "unknown")"))
        }
        if showError && !detection.canGrant {
            // 2.0.3 这里在容器没定位时永远显示"系统不支持或缺少 App Group"，
            // 把真正断掉的环节（hotd0g 哪条路由、为什么）全吞了。
            message = String(localized: "Sandbox access is unavailable (\(detection.grantReason ?? "unknown reason")).")
        }
    }

    /// path 传 nil 表示「全部账号」。
    func selectAccount(_ path: String?) {
        let normalized = (path?.isEmpty == true) ? nil : path
        selectedAccountPath = normalized
        defaults.set(normalized ?? "", forKey: kAccountPath)
        guard let dir = displayDirectory else { return }
        runTask {
            await self.reloadActiveSnapshotAsync(dir: dir)
        }
    }

    // MARK: - App Group 设置与诊断

    func setLockAfterWrite(_ value: Bool) {
        lockAfterWrite = value
        defaults.set(value, forKey: kLockAfterWrite)
    }

    func refreshCacheLockState() {
        guard let dir = displayDirectory else { cacheLocked = false; return }
        cacheLocked = WCCacheFilesLocked(dir)
    }

    /// 解锁并让微信恢复正常写入（已在内存里的实验表会在微信下次写回时带上我们改的值）。
    func unlockCache() {
        let dirs = targetDirectories
        guard !dirs.isEmpty else { return }
        // 「全部账号」时每个账号都要解锁，不然只有第一个能恢复同步。
        let ok = dirs.map { WCSetCacheFilesLocked($0, false) }.allSatisfy { $0 }
        if ok { cacheLocked = false }
        appendLog(ok ? String(localized: "Cache files unlocked. WeChat can write its experiment table back again.") : String(localized: "Unlock failed"))
        if !ok { message = String(localized: "Unlock failed. Try again.") }
    }

    func refreshAppGroupCandidates() {
        appGroupCandidates = WCAppGroupCandidates()
    }

    var appGroupOverride: String? {
        WCAppGroupOverride()
    }

    /// group 传 nil 表示清除手动指定，回到自动选择。
    /// 切换逃逸通道，按新通道重新检测一次环境。
    func applyEscaperMethod(_ method: Int) {
        WCSetEscaperMethod(WCEscaperMethod(rawValue: method) ?? .hotd0g)
        escaperMethod = method
        appendLog(String(localized: "Exploit switched to \(WCEscaperMethodName(WCEscaperMethod(rawValue: method) ?? .hotd0g))"))
        bootstrapEnvironment(showError: true)
    }

    var escaperMethodTitle: String {
        escaperMethod == Int(WCEscaperMethod.worseQuery.rawValue)
            ? String(localized: "worse_query")
            : String(localized: "hotd0g")
    }

    func applyAppGroup(_ group: String?) {
        WCSetAppGroupOverride(group)
        appendLog(group.map { String(localized: "App Group set manually: \($0)") } ?? String(localized: "Manual App Group cleared. Using automatic selection."))
        bootstrapEnvironment(showError: true)
    }

    /// 手动添加一个实验目录（自动查找没命中时的兜底）。
    func addManualAccount(_ rawPath: String) {
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        runTask {
            var method: NSString?
            let handle = WCGrantAccess(path, &method)
            if handle >= 0 { WCReleaseAccess(handle) }
            let ok = handle >= 0
            await MainActor.run {
                if ok {
                    let container = path.range(of: #"^.*/Data/Application/[0-9A-Fa-f-]{36}"#, options: .regularExpression).map { String(path[$0]) }
                    if let container, container != self.containerPath {
                        // 别的容器里的目录：切过去，不和当前容器的账号混在一起。
                        self.accounts = [AccountSpace(path: path)]
                    } else if !self.accounts.contains(where: { $0.path == path }) {
                        self.accounts.append(AccountSpace(path: path))
                    }
                    self.selectedAccountPath = path
                    // 目录在 .../Data/Application/<UUID>/ 下面，顺带把容器定位上并记住，下次启动直接用。
                    if let container {
                        self.containerPath = container
                        self.selectedContainerPath = container
                        WCSetPreferredContainer(container)
                        self.defaults.set(container, forKey: self.kContainerPath)
                        if !self.wechatApps.contains(where: { $0.containerPath == container }) {
                            self.wechatApps.append(WeChatAppInfo(containerPath: container, bundleID: "", displayName: "WeChat"))
                        }
                    }
                    self.appendLog(String(localized: "Added experiment directory manually: \(path)"))
                } else {
                    self.message = String(localized: "Can't open the directory (\(method as String? ?? String(localized: "unknown reason"))).")
                }
            }
            if ok {
                await self.reloadActiveSnapshotAsync(dir: path)
            }
        }
    }

    private func applyHotUpdate(_ status: WCLabHotUpdateStatus) {
        hotUpdate = HotUpdateInfo(
            hasUpdate: status.hasUpdate,
            versionHex: status.versionHex,
            md5Short: status.md5Short,
            zipFileName: status.zipFileName,
            zipSize: UInt64(status.zipSize),
            modifiedDate: status.modifiedDate,
            hasExtractedDir: status.hasExtractedDir
        )
    }

    /// 多开：切换要操作的微信容器，重新定位账号目录。
    func selectContainer(_ path: String) {
        guard !path.isEmpty, path != selectedContainerPath else { return }
        selectedContainerPath = path
        defaults.set(path, forKey: kContainerPath)
        WCSetPreferredContainer(path)
        accounts = []
        selectedAccountPath = nil
        allEntries = []
        keyValues = [:]
        runTask(showsActivity: true) {
            var diag: NSString?
            let dirs = WCExptDirectoriesInContainer(path, &diag)
            let status = WCLabHotUpdate.inspect(inContainer: path)
            await MainActor.run {
                self.containerPath = path
                self.accounts = dirs.map(AccountSpace.init(path:))
                self.selectedAccountPath = nil
                self.applyHotUpdate(status)
                self.refreshCacheLockState()
                let uuid = (path as NSString).lastPathComponent
                self.appendLog(String(localized: "Switched WeChat container: \(uuid), account directories: \(dirs.count)"))
            }
            if let dir = await MainActor.run(body: { self.displayDirectory }) {
                await self.reloadActiveSnapshotAsync(dir: dir)
            }
        }
    }

    func reloadActiveSnapshot() {
        refreshCacheLockState()
        guard let dir = displayDirectory else {
            bootstrapEnvironment(showError: true)
            return
        }
        runTask(showsActivity: true) {
            await self.reloadActiveSnapshotAsync(dir: dir)
            if let container = await MainActor.run(body: { self.containerPath }) {
                let status = WCLabHotUpdate.inspect(inContainer: container)
                await MainActor.run { self.applyHotUpdate(status) }
            }
        }
    }

    private func reloadActiveSnapshotAsync(dir: String, refreshBackupList: Bool = true) async {
        let snap = WCLabExptEngine.readAll(inDirectory: dir)
        let mapped: [ExptKeyRecord] = snap.entries.map {
            ExptKeyRecord(key: $0.key, value: $0.value, exptId: $0.exptId, isLabManaged: $0.isLabManaged)
        }
        await MainActor.run {
            if snap.ok {
                self.allEntries = mapped
                self.keyValues = snap.keyValues
                self.appendLog(snap.log)
            } else {
                self.appendLog(String(localized: "Read failed: \(snap.log)"))
                self.message = snap.log
            }
            if refreshBackupList { self.refreshBackups() }
        }
        let cfg = WCLabDynaCfg.load(forExptDirectory: dir)
        await MainActor.run { self.dynaCfg = cfg }
    }

    // MARK: - 动态配置

    private nonisolated func topMenuOriginalKey(_ dir: String) -> String { "wclab.topmenu.orig.\(dir)" }

    /// split 在 xml 之后加载，同名时以 split 为准。
    var dynaCfgItems: [String: String] {
        guard let cfg = dynaCfg else { return [:] }
        return cfg.xmlItems.merging(cfg.splitItems) { $1 }
    }

    var topMenuOrder: [String] { TopMenuEntry.currentOrder(dynaCfgItems) }

    var topMenuModified: Bool {
        targetDirectories.contains { UserDefaults.standard.dictionary(forKey: topMenuOriginalKey($0)) != nil }
    }

    /// 写完后重新读第一个账号的动态配置。
    private nonisolated func finishDynaCfgWrite(_ dirs: [String], succeeded: Int, failure: String?, log: String) async {
        let cfg = WCLabDynaCfg.load(forExptDirectory: dirs[0])
        await MainActor.run {
            self.dynaCfg = cfg
            self.appendLog(String(localized: "\(log): \(succeeded)/\(dirs.count) accounts succeeded"))
            if let failure { self.message = failure }
        }
    }

    /// 上一次写入还没完成时到来的顺序，写完后接着写最新的这一个。
    private var pendingTopMenuOrder: [String]?

    /// 按 order 写入首页加号菜单：显示的项 order 依次为 100、200…，不显示的项删掉配置。
    /// 第一次写之前记下所有 TopRightMenu 开头的原值，用来还原。
    func saveTopMenu(order: [String]) {
        let dirs = targetDirectories
        guard !dirs.isEmpty, !order.isEmpty else { return }
        if isBusy { pendingTopMenuOrder = order; return }
        let shouldLock = lockAfterWrite
        runTask(then: {
            if let next = self.pendingTopMenuOrder {
                self.pendingTopMenuOrder = nil
                self.saveTopMenu(order: next)
            }
        }) {
            var succeeded = 0
            var failure: String?
            for dir in dirs {
                guard let cfg = WCLabDynaCfg.load(forExptDirectory: dir) else { failure = failure ?? String(localized: "Account directory not found"); continue }
                let recordKey = self.topMenuOriginalKey(dir)
                if UserDefaults.standard.dictionary(forKey: recordKey) == nil {
                    UserDefaults.standard.set([
                        "xml": cfg.xmlItems.filter { $0.key.hasPrefix("TopRightMenu") },
                        "split": cfg.splitItems.filter { $0.key.hasPrefix("TopRightMenu") },
                    ], forKey: recordKey)
                }
                let current = cfg.xmlItems.merging(cfg.splitItems) { $1 }
                var items: [String: Any] = [:]
                for entry in TopMenuEntry.all {
                    if let index = order.firstIndex(of: entry.id) {
                        items[entry.configKey] = TopMenuEntry.configValue(id: entry.id, order: (index + 1) * 100, existing: current[entry.configKey])
                    } else {
                        items[entry.configKey] = NSNull()
                    }
                }
                let splitItems = items.filter { cfg.splitItems[$0.key] != nil }
                var error: NSString?
                if WCLabDynaCfg.writeXmlItems(items, splitItems: splitItems, forExptDirectory: dir, lock: shouldLock, error: &error) {
                    succeeded += 1
                } else if failure == nil {
                    failure = error as String?
                }
            }
            let names = order.compactMap { TopMenuEntry.entry($0)?.title }.joined(separator: AppLanguage.listSeparator)
            await self.finishDynaCfgWrite(dirs, succeeded: succeeded, failure: failure, log: String(localized: "+ menu set to \(names)"))
        }
    }

    /// 还原成第一次修改前的 TopRightMenu 配置。
    func restoreTopMenu(then done: @escaping () -> Void) {
        let dirs = targetDirectories
        guard !dirs.isEmpty, !isBusy else { return }
        runTask(then: done) {
            var succeeded = 0
            var failure: String?
            for dir in dirs {
                let recordKey = self.topMenuOriginalKey(dir)
                guard let original = UserDefaults.standard.dictionary(forKey: recordKey),
                      let cfg = WCLabDynaCfg.load(forExptDirectory: dir) else { succeeded += 1; continue }
                let restore: ([String: String], [String: String]) -> [String: Any] = { now, before in
                    var items: [String: Any] = [:]
                    for key in now.keys where key.hasPrefix("TopRightMenu") { items[key] = NSNull() }
                    for (key, value) in before { items[key] = value }
                    return items
                }
                let xml = restore(cfg.xmlItems, original["xml"] as? [String: String] ?? [:])
                let split = restore(cfg.splitItems, original["split"] as? [String: String] ?? [:])
                var error: NSString?
                if WCLabDynaCfg.writeXmlItems(xml, splitItems: split, forExptDirectory: dir, lock: false, error: &error) {
                    UserDefaults.standard.removeObject(forKey: recordKey)
                    succeeded += 1
                } else if failure == nil {
                    failure = error as String?
                }
            }
            await self.finishDynaCfgWrite(dirs, succeeded: succeeded, failure: failure, log: String(localized: "Restored the + menu"))
        }
    }

    // MARK: - 单个实验开关操作

    private func valueMatches(_ cur: String?, target: String) -> Bool {
        guard let cur else { return false }
        if target == "1" {
            return cur != "0" && !cur.isEmpty && cur.lowercased() != "false"
        }
        return cur == target
    }

    /// 功能里的键全部到位才算开启。
    func isExperimentEnabled(_ exp: LabExperiment) -> Bool {
        !exp.keys.isEmpty && exp.keys.allSatisfy { valueMatches(keyValues[$0.key], target: $0.value) }
    }

    func setExperiment(_ exp: LabExperiment, enabled: Bool) {
        let dirs = targetDirectories
        guard !dirs.isEmpty else {
            message = String(localized: "Check the environment and find a WeChat account first.")
            return
        }
        // 有任务在跑时不改开关，否则界面先变了却什么也没写。
        guard !isBusy else { return }
        // 先把开关状态就地更新，避免写完回读时开关回弹造成闪烁。
        for kv in exp.keys {
            if enabled {
                keyValues[kv.key] = kv.value
            } else if let snapshot = loadOriginalSnapshot(dir: dirs[0], key: kv.key) {
                keyValues[kv.key] = snapshot.existed ? snapshot.originalValue : nil
            } else {
                keyValues[kv.key] = "0"
            }
        }

        let shouldLock = enabled && lockAfterWrite
        runTask {
            let wechatRunning = WCProcessIsRunning("WeChat")
            let outcome = await self.writeEach(dirs, relock: shouldLock) { dir in
                var last = WCLabWriteResult()
                for kv in exp.keys {
                    last = await self.writeExperimentKey(kv, enabled: enabled, dir: dir)
                    if !last.ok { return last }
                }
                return last
            }
            await self.finishWrite(dirs: dirs)
            await MainActor.run {
                let keyText = exp.keys.map(\.key).joined(separator: ", ")
                let title = exp.localizedTitle
                self.appendLog(enabled
                    ? String(localized: "Turned on \(title) (\(keyText)): \(outcome.succeeded)/\(dirs.count) accounts succeeded")
                    : String(localized: "Turned off \(title) (\(keyText)): \(outcome.succeeded)/\(dirs.count) accounts succeeded"))
                if let failure = outcome.firstFailure {
                    self.message = failure
                } else if enabled && wechatRunning {
                    self.appendLog(String(localized: "Note: WeChat was running during the write. It writes its in-memory experiment table back to disk when it starts or syncs, which will likely overwrite this change."))
                }
            }
        }
    }

    /// 开启时记下原始状态再写目标值；关闭时按记下的原始状态还原。
    private nonisolated func writeExperimentKey(_ kv: ExptKeyValue, enabled: Bool, dir: String) async -> WCLabWriteResult {
        if enabled {
            self.saveOriginalSnapshotIfNeeded(dir: dir, key: kv.key)
            return WCLabExptEngine.writeKey(kv.key, value: kv.value, inDirectory: dir)
        }
        if loadOriginalSnapshot(dir: dir, key: kv.key) != nil {
            return await restoreFromSnapshot(dir: dir, key: kv.key)
        }
        let isLab = await MainActor.run {
            self.allEntries.first(where: { $0.key == kv.key })?.isLabManaged ?? true
        }
        if isLab {
            return WCLabExptEngine.restoreKey(kv.key, exptId: nil, itemBytes: nil, inDirectory: dir)
        }
        return WCLabExptEngine.writeKey(kv.key, value: "0", inDirectory: dir)
    }

    /// 有快照就按快照还原，没有就把键删掉；成功后清掉快照。
    private nonisolated func restoreFromSnapshot(dir: String, key: String) async -> WCLabWriteResult {
        let snapshot = loadOriginalSnapshot(dir: dir, key: key)
        let bytes = snapshot?.existed == true ? snapshot?.itemBytesBase64.flatMap { Data(base64Encoded: $0) } : nil
        let result = WCLabExptEngine.restoreKey(key, exptId: bytes == nil ? nil : snapshot?.exptId, itemBytes: bytes, inDirectory: dir)
        if result.ok {
            clearOriginalSnapshot(dir: dir, key: key)
        }
        return result
    }

    private struct WriteOutcome {
        var succeeded = 0
        var firstFailure: String?
    }

    /// 逐个账号目录写入：先解锁缓存文件（带 UF_IMMUTABLE 时打不开写），写成功后按需重新加锁。
    private nonisolated func writeEach(
        _ dirs: [String],
        relock: Bool,
        _ body: (String) async -> WCLabWriteResult
    ) async -> WriteOutcome {
        var outcome = WriteOutcome()
        for dir in dirs {
            _ = WCSetCacheFilesLocked(dir, false)
            let result = await body(dir)
            // 失败时引擎已回滚文件内容，同样恢复锁定，别让保护就此丢掉。
            if relock { _ = WCSetCacheFilesLocked(dir, true) }
            if result.ok {
                outcome.succeeded += 1
            } else if outcome.firstFailure == nil {
                outcome.firstFailure = result.log
            }
        }
        return outcome
    }

    /// 写完回读当前目录并同步锁定状态。
    private nonisolated func finishWrite(dirs: [String], refreshBackupList: Bool = false) async {
        await reloadActiveSnapshotAsync(dir: dirs[0], refreshBackupList: refreshBackupList)
        await MainActor.run { self.refreshCacheLockState() }
    }

    func writeCustomKey(key: String, value: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !v.isEmpty else {
            message = String(localized: "Key and Value can't be empty.")
            return
        }
        let dirs = targetDirectories
        guard !dirs.isEmpty else {
            message = String(localized: "No WeChat account directory found yet.")
            return
        }
        let shouldLock = lockAfterWrite
        runTask {
            let wechatRunning = WCProcessIsRunning("WeChat")
            let outcome = await self.writeEach(dirs, relock: shouldLock) { dir in
                self.saveOriginalSnapshotIfNeeded(dir: dir, key: k)
                return WCLabExptEngine.writeKey(k, value: v, inDirectory: dir)
            }
            await self.finishWrite(dirs: dirs)
            await MainActor.run {
                self.appendLog(String(localized: "Wrote \(k) = \(v): \(outcome.succeeded)/\(dirs.count) accounts succeeded"))
                if let failure = outcome.firstFailure {
                    self.message = failure
                } else {
                    self.message = String(localized: "Wrote \(k) = \(v) (\(outcome.succeeded) accounts). Make sure WeChat is fully closed, then start it again.")
                    if wechatRunning {
                        self.appendLog(String(localized: "Note: WeChat was running during the write and will likely overwrite it with its own experiment table."))
                    }
                }
            }
        }
    }

    /// 还原一个或多个键（多键功能整组还原）。
    /// onlyModified 为 true 时只还原 WCLab 改过（有快照）的键，没改过的微信原生键不动；
    /// 键值页的「移除」传 false，没有快照就直接删掉。
    func restoreKeys(_ keys: [String], onlyModified: Bool = false) {
        let dirs = targetDirectories
        guard !dirs.isEmpty, !keys.isEmpty else { return }
        if onlyModified, !dirs.contains(where: { dir in keys.contains { loadOriginalSnapshot(dir: dir, key: $0) != nil } }) {
            message = String(localized: "BugLab hasn't changed this feature, so there's nothing to restore.")
            return
        }
        runTask {
            let outcome = await self.writeEach(dirs, relock: false) { dir in
                var last = WCLabWriteResult()
                last.ok = true
                for key in keys where !onlyModified || self.loadOriginalSnapshot(dir: dir, key: key) != nil {
                    last = await self.restoreFromSnapshot(dir: dir, key: key)
                    if !last.ok { return last }
                }
                return last
            }
            await self.finishWrite(dirs: dirs)
            await MainActor.run {
                self.appendLog(String(localized: "Restored \(keys.joined(separator: ", ")): \(outcome.succeeded)/\(dirs.count) accounts succeeded"))
                if let failure = outcome.firstFailure { self.message = failure }
            }
        }
    }

    func verifyKeyReport(_ key: String) -> String {
        guard let dir = displayDirectory else { return String(localized: "No WeChat account directory found yet.") }
        return WCLabExptEngine.verifyKey(key, inDirectory: dir)
    }

    // MARK: - 远程配置拉取 & 本地导入导出

    func updateApplyMode(_ mode: ConfigApplyMode) {
        applyMode = mode
        defaults.set(mode.rawValue, forKey: kApplyMode)
    }

    func updateRemoteURL(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        remoteURL = trimmed
        defaults.set(trimmed, forKey: kRemoteURL)
    }

    func toggleDisabledFeature(_ id: String) {
        if disabledFeatureIDs.contains(id) {
            disabledFeatureIDs.remove(id)
        } else {
            disabledFeatureIDs.insert(id)
        }
        defaults.set(Array(disabledFeatureIDs), forKey: kDisabledKeys)
    }

    /// 被排除的功能涉及的所有键。
    var excludedKeys: Set<String> {
        Set(experiments.filter { disabledFeatureIDs.contains($0.id) }.flatMap { $0.keys.map(\.key) })
    }

    func filteredEntries(of pack: StagedConfigPack) -> [String: String] {
        let excluded = excludedKeys
        return pack.entries.filter { !excluded.contains($0.key) }
    }

    /// 拉远程功能清单。启动时静默同步只更新清单；手动同步时再把清单里的键放进待写入。
    /// 远程只写清单里列出的键。
    func syncCatalog(stageForWrite: Bool = false) {
        guard let url = URL(string: remoteURL) else {
            if stageForWrite { message = String(localized: "The remote URL is invalid.") }
            return
        }
        if stageForWrite {
            guard !isBusy else { return }
            isBusy = true
            showsActivity = true
        }
        Task {
            let result = await Self.downloadCatalog(from: url)
            if stageForWrite {
                isBusy = false
                showsActivity = false
            }
            guard case .success(let (fetched, sourceFile)) = result else {
                if case .failure(let reason) = result {
                    appendLog(String(localized: "Remote sync failed: \(reason.text)"))
                    if stageForWrite { message = String(localized: "Remote sync failed: \(reason.text)") }
                }
                return
            }
            catalog = fetched
            if let encoded = try? JSONEncoder().encode(fetched) {
                defaults.set(encoded, forKey: kCatalog)
            }
            disabledFeatureIDs.formIntersection(experiments.map(\.id))
            defaults.set(Array(disabledFeatureIDs), forKey: kDisabledKeys)
            if let ts = fetched.timestamp {
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd HH:mm"
                remoteTimestamp = df.string(from: Date(timeIntervalSince1970: ts))
                defaults.set(remoteTimestamp, forKey: kRemoteTimestamp)
            }
            let keyCount = Set(experiments.flatMap { $0.keys.map(\.key) }).count
            appendLog(String(localized: "Remote sync done (\(sourceFile)): \(experiments.count) features, \(keyCount) keys"))
            guard stageForWrite else { return }

            var entries: [String: String] = [:]
            for exp in experiments {
                for kv in exp.keys { entries[kv.key] = kv.value }
            }
            stagedPack = StagedConfigPack(
                sourceName: String(localized: "Remote Config"),
                entries: entries,
                featureCount: experiments.count,
                timestampText: remoteTimestamp,
                isRemote: true
            )
            message = String(localized: "Synced \(experiments.count) features with \(entries.count) keys. Confirm to write them to WeChat.")
        }
    }

    private struct SyncError: Error { let text: String }

    private nonisolated static func downloadCatalog(from url: URL) async -> Result<(FeatureCatalog, String), SyncError> {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)

        do {
            let (data, resp) = try await session.data(from: url)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return .failure(SyncError(text: "\(url.lastPathComponent) HTTP \(http.statusCode)"))
            }
            guard let parsed = CuratedCatalog.decode(data) else {
                return .failure(SyncError(text: String(localized: "\(url.lastPathComponent): unrecognized format")))
            }
            return .success((parsed, url.lastPathComponent))
        } catch {
            return .failure(SyncError(text: error.localizedDescription))
        }
    }

    func importConfigFile(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let raw = try? Data(contentsOf: url)
        // 分享进来的文件被系统拷在 Documents/Inbox，读完就删，免得越积越多。
        if url.path.contains("/Documents/Inbox/") {
            try? FileManager.default.removeItem(at: url)
        }
        guard let raw else {
            message = String(localized: "Couldn't read the file.")
            return
        }
        guard let parsed = Self.decodeConfigDictionary(from: raw), !parsed.isEmpty else {
            message = String(localized: "Unrecognized config format. WCCC encrypted, Base64 and plain JSON are supported.")
            return
        }

        let name = url.lastPathComponent.replacingOccurrences(of: "_ABTestConfig_New.json", with: "")
        stagedPack = StagedConfigPack(
            sourceName: name,
            entries: parsed,
            timestampText: nil,
            isRemote: false
        )
        appendLog(String(localized: "Loaded local config \(name) (\(parsed.count) entries)"))
        message = String(localized: "Loaded \(parsed.count) entries. Tap “Write to WeChat Cache” to apply them.")
    }

    func applyStagedPack() {
        guard let pack = stagedPack else { return }
        let dirs = targetDirectories
        guard !dirs.isEmpty else {
            message = String(localized: "Check the environment and find a WeChat account first.")
            return
        }

        let filtered = filteredEntries(of: pack)
        let skipped = pack.entries.count - filtered.count
        guard !filtered.isEmpty else {
            message = String(localized: "All entries are excluded. There's nothing to write.")
            return
        }

        // 远程包只含清单里的键，始终覆写，不动其他实验。
        let replace = (applyMode == .replace) && !pack.isRemote
        let shouldLock = lockAfterWrite
        runTask(showsActivity: true) {
            var added = 0
            var updated = 0
            let outcome = await self.writeEach(dirs, relock: shouldLock) { dir in
                if pack.isRemote {
                    // 记下原始状态，之后在功能页单独关掉时能还原。
                    for key in filtered.keys { self.saveOriginalSnapshotIfNeeded(dir: dir, key: key) }
                }
                let result = WCLabExptEngine.applyBatch(filtered, replaceAll: replace, inDirectory: dir)
                if result.ok {
                    added += Int(result.addedCount)
                    updated += Int(result.updatedCount)
                }
                return result
            }
            await self.finishWrite(dirs: dirs, refreshBackupList: true)
            await MainActor.run {
                if let failed = outcome.firstFailure {
                    self.message = failed
                    return
                }
                self.appliedSource = pack.isRemote ? "remote" : pack.sourceName
                self.defaults.set(self.appliedSource, forKey: self.kAppliedSource)
                self.stagedPack = nil
                let summary = skipped > 0
                    ? String(localized: "\(added) added, \(updated) updated, \(skipped) excluded")
                    : String(localized: "\(added) added, \(updated) updated")
                self.appendLog(String(localized: "Batch write to \(dirs.count) accounts: \(summary)"))
                self.message = String(localized: "Write complete (\(dirs.count) accounts): \(summary). Restart WeChat to apply.")
            }
        }
    }

    func exportCurrentConfig(encrypted: Bool) -> URL? {
        guard !keyValues.isEmpty else {
            message = String(localized: "There's no experiment config to export.")
            return nil
        }
        guard let jsonData = try? JSONSerialization.data(
            withJSONObject: keyValues,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            message = String(localized: "JSON serialization failed.")
            return nil
        }

        let outData: Data
        if encrypted {
            guard let enc = WCLabCrypto.encrypt(jsonData) else {
                message = String(localized: "AES encryption failed.")
                return nil
            }
            outData = enc
        } else {
            outData = jsonData
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let exportDir = docs.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let label = activeAccount?.hashLabel.replacingOccurrences(of: "…", with: "_") ?? "wechat"
        let fileName = encrypted ? "\(label)_ABTestConfig_New.json" : "\(label)_ABTestConfig_Plain.json"
        let destURL = exportDir.appendingPathComponent(fileName)
        do {
            try outData.write(to: destURL, options: .atomic)
            appendLog(String(localized: "Exported config: \(fileName) (\(keyValues.count) entries)"))
            return destURL
        } catch {
            message = String(localized: "Export failed: \(error.localizedDescription)")
            return nil
        }
    }

    static func decodeConfigDictionary(from raw: Data) -> [String: String]? {
        let candidates: [Data] = [
            WCLabCrypto.decrypt(raw),
            raw,
            String(data: raw, encoding: .utf8).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
        ].compactMap { $0 }

        for data in candidates {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !obj.isEmpty {
                var result: [String: String] = [:]
                result.reserveCapacity(obj.count)
                for (k, v) in obj {
                    if let s = v as? String {
                        result[k] = s
                    } else if let n = v as? NSNumber {
                        result[k] = n.stringValue
                    }
                }
                if !result.isEmpty { return result }
            }
        }
        return nil
    }

    // MARK: - 热更新管理

    func refreshHotUpdateStatus() {
        guard let c = containerPath else { return }
        runTask {
            let hs = WCLabHotUpdate.inspect(inContainer: c)
            await MainActor.run {
                self.applyHotUpdate(hs)
                self.appendLog(String(localized: "Hot update check: \(hs.log)"))
            }
        }
    }

    func clearHotUpdate() {
        guard let c = containerPath else { return }
        runTask {
            var err: NSString?
            let ok = WCLabHotUpdate.clear(inContainer: c, error: &err)
            let hs = WCLabHotUpdate.inspect(inContainer: c)
            await MainActor.run {
                self.applyHotUpdate(hs)
                self.message = ok ? String(localized: "Hot update folder cleared. Restart WeChat to apply.") : (err as String? ?? String(localized: "Clear failed"))
            }
        }
    }

    func backupHotUpdate() -> URL? {
        guard let c = containerPath else {
            message = String(localized: "No WeChat container found yet.")
            return nil
        }
        var err: NSString?
        guard let path = WCLabHotUpdate.backup(fromContainer: c, error: &err) else {
            message = err as String? ?? String(localized: "Backup failed.")
            return nil
        }
        appendLog(String(localized: "Hot update backed up: \(path)"))
        return URL(fileURLWithPath: path)
    }

    func restoreHotUpdate(from url: URL, customVersionHex: String? = nil) {
        guard let c = containerPath else {
            message = String(localized: "No WeChat container found yet.")
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        runTask {
            var err: NSString?
            let ok = WCLabHotUpdate.restoreZip(atPath: url.path, toContainer: c, versionHex: customVersionHex, error: &err)
            let hs = WCLabHotUpdate.inspect(inContainer: c)
            await MainActor.run {
                self.applyHotUpdate(hs)
                self.message = ok ? String(localized: "Hot update restored. Restart WeChat to apply.") : (err as String? ?? String(localized: "Restore failed."))
            }
        }
    }

    // MARK: - 备份与诊断

    func refreshBackups() {
        let root = WCExptStore.backupRoot()
        let names = WCExptStore.listBackups()
        let fm = FileManager.default
        backups = names.map { name in
            let folder = (root as NSString).appendingPathComponent(name)
            let files = (try? fm.contentsOfDirectory(atPath: folder)) ?? []
            let totalBytes: UInt64 = files.reduce(0) { acc, f in
                let p = (folder as NSString).appendingPathComponent(f)
                let sz = (try? fm.attributesOfItem(atPath: p)[.size] as? UInt64) ?? 0
                return acc + sz
            }
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
            return BackupItem(
                name: name,
                path: folder,
                sizeText: sizeStr,
                fileCount: files.filter { $0.hasSuffix(".cache") }.count,
                sourceDirectory: WCExptStore.sourceDirectory(ofBackup: name)
            )
        }
    }

    /// 「全部账号」时每个账号各备份一份。
    func createManualBackup() {
        let dirs = targetDirectories
        guard !dirs.isEmpty else {
            message = String(localized: "Find a WeChat account directory first.")
            return
        }
        runTask {
            var stamps: [String] = []
            var failure: String?
            for dir in dirs {
                var log: NSString?
                if let stamp = WCLabExptEngine.createManualBackup(forDirectory: dir, log: &log) {
                    stamps.append(stamp)
                } else if failure == nil {
                    failure = log as String? ?? String(localized: "Backup failed.")
                }
            }
            await MainActor.run {
                self.refreshBackups()
                self.appendLog(String(localized: "Manual backup: \(stamps.count)/\(dirs.count) accounts succeeded"))
                self.message = failure ?? String(localized: "Backed up \(stamps.count) accounts.")
            }
        }
    }

    /// 写回备份记录的来源账号；旧备份没有记录时写回当前账号。
    func restoreBackup(_ backup: BackupItem) {
        guard let dir = backup.sourceDirectory ?? displayDirectory else {
            message = String(localized: "Find a WeChat account directory first.")
            return
        }
        runTask {
            _ = WCSetCacheFilesLocked(dir, false)
            var diag: NSString?
            let ok = WCExptStore.restore(fromBackup: backup.name, toDirectory: dir, diagnostic: &diag)
            await self.reloadActiveSnapshotAsync(dir: dir)
            await MainActor.run {
                self.refreshCacheLockState()
                self.appendLog(diag as String? ?? "")
                if ok {
                    self.appliedSource = "backup"
                    self.defaults.set(self.appliedSource, forKey: self.kAppliedSource)
                    self.message = String(localized: "Restored backup \(backup.name) to account \(AccountSpace(path: dir).hashLabel). Restart WeChat to apply.")
                } else {
                    self.message = diag as String? ?? String(localized: "Restore failed.")
                }
            }
        }
    }

    func deleteBackup(_ backup: BackupItem) {
        try? FileManager.default.removeItem(atPath: backup.path)
        refreshBackups()
    }

    /// 只删 App 里存的备份文件，不动微信缓存。
    func deleteAllBackups() {
        let count = backups.count
        for backup in backups {
            try? FileManager.default.removeItem(atPath: backup.path)
        }
        refreshBackups()
        appendLog(String(localized: "Deleted \(count) backups"))
    }

    func clearLog() {
        activityLogs.removeAll()
    }

    // MARK: - 通用工具

    private func runTask(showsActivity: Bool = false, then done: (() -> Void)? = nil, _ work: @escaping () async -> Void) {
        guard !isBusy else { return }
        isBusy = true
        if showsActivity { self.showsActivity = true }
        Task.detached(priority: .userInitiated) {
            await work()
            await MainActor.run {
                self.isBusy = false
                self.showsActivity = false
                done?()
            }
        }
    }

    func appendLog(_ text: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
        activityLogs.insert(line, at: 0)
        if activityLogs.count > 120 {
            activityLogs.removeLast(activityLogs.count - 120)
        }
    }
}
