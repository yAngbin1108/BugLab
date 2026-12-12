// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  Onboarding.swift
//  安装方式与系统兼容：首次启动的引导页，关于页的「兼容系统」也复用这里的卡片。
//

import SwiftUI

enum VersionInfo {
    /// 巨魔版最低系统。
    static let trollMin = "iOS 16.0"
    /// 侧载 / 自签走 worse_query 的上限。
    static let sideloadMax = "iOS 27.3 beta 1"
    /// 关于页「兼容系统」那一行的概括。
    static let summary = String(localized: "TrollStore 16.0+ · Sideload ≤ 27.3b1")
    /// 当前设备系统版本。
    static var current: String { UIDevice.current.systemVersion }
}

/// 一种安装方式：支持范围用正向一句话，其余作次要说明。
struct InstallRoute: Identifiable {
    let id = UUID()
    let title: String
    let badge: String
    let support: String
    let points: [String]
    let note: String?
}

enum InstallGuide {
    static let routes: [InstallRoute] = [
        InstallRoute(
            title: String(localized: "TrollStore"),
            badge: ".tipa",
            support: String(localized: "iOS 16.0 and later"),
            points: [String(localized: "Works on any iOS version TrollStore can be installed on"), String(localized: "Reads and writes the WeChat container directly")],
            note: String(localized: "It works when the sandbox self-check shows direct: ok.")
        ),
        InstallRoute(
            title: String(localized: "Sideload / Self-Signed"),
            badge: ".ipa",
            support: String(localized: "iOS 15.0 and later"),
            points: [String(localized: "hotd0g needs no App Group and reaches the WeChat container"), String(localized: "worse_query stays available as a fallback")],
            note: String(localized: "hotd0g bootstraps through iCloud Drive, so keep iCloud Drive available on the device. worse_query was fixed from iOS 27.3 beta 2.")
        ),
    ]
}

/// 一张安装方式卡片：标题 + 包名徽标 + 支持范围 + 几条要点 + 备注。
struct InstallRouteCard: View {
    let route: InstallRoute

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(route.title)
                    .font(.headline)
                Text(route.badge)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
                Text(route.support)
                    .font(.subheadline.weight(.medium))
            }

            if !route.points.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(route.points, id: \.self) { point in
                        Text(point)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let note = route.note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// 首次启动的引导页，版式与 GestaltX 的 WelcomeView 一致：
/// List 分区（欢迎 / 兼容性 / 通道 / 免责声明）+ 底部「我知道了」按钮。
struct OnboardingView: View {
    var onContinue: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        BrandMark(size: 52)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "Welcome to BugLab")).font(.title3.bold())
                            Text(String(localized: "WeChat Lab")).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 8)
                }

                Section(String(localized: "Compatibility")) {
                    ForEach(InstallGuide.routes) { route in
                        LabeledContent {
                            Text(route.support).multilineTextAlignment(.trailing)
                        } label: {
                            Text(route.title)
                        }
                    }
                    LabeledContent("iOS", value: "\(VersionInfo.current)")
                    Text(String(localized: "System access and available features vary by OS version, device and signing."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    LabeledContent("hotd0g", value: String(localized: "Default"))
                    Text(String(localized: "hotd0g asks siriactionsd to resolve a forged File Provider bookmark. It needs no App Group, so it also works when sideloading."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(String(localized: "worse_query (App Group container query) can be selected in About ▸ Sandbox, and is still tried as a fallback."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(String(localized: "Exploit"))
                }

                Section(String(localized: "Disclaimer")) {
                    Text(String(localized: "Changes are written to WeChat's own experiment cache. Quit WeChat completely before writing, and back up before you start."))
                    Text(String(localized: "Locking the cache stops WeChat from writing its experiment table back. Unlock it once the feature works, so WeChat can sync normally again."))
                    Text(String(localized: "Some experiments can change WeChat's behaviour or cause instability. Revert the switch if anything goes wrong."))
                    Text(String(localized: "Use only devices and accounts you own or are authorized to manage. You are responsible for the changes you choose to apply."))
                    Text(String(localized: "This software is provided without warranty. Read the included license before use."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(String(localized: "Welcome"))
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button(action: onContinue) {
                    Text(String(localized: "I Understand, Continue"))
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding()
                .background(.regularMaterial)
            }
        }
        .interactiveDismissDisabled()
    }
}
