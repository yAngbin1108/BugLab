// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

struct AboutView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var showsGroupSheet = false
    @State private var showsGuide = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    BrandMark(size: 40)
                    Text("BugLab")
                        .font(.headline)
                }
                .padding(.vertical, 2)

                GitHubRow(title: "BugLab", url: "https://github.com/yAngbin1108/BugLab")
                GitHubRow(title: "Upstream WCLab", url: "https://github.com/huami1314/WCLab")
                GitHubRow(title: "hotd0g", url: "https://github.com/lostfnm/hotd0g")
            }

            Section {
                NavigationLink {
                    CompatibilityView()
                } label: {
                    row("Compatibility", value: VersionInfo.summary)
                }
                Button {
                    showsGuide = true
                } label: {
                    Label("Install Guide", systemImage: "questionmark.circle")
                        .foregroundStyle(Color(uiColor: .label))
                }
            } footer: {
                Text("With TrollStore, install the .tipa to read and write the WeChat container directly. When sideloading, install the .ipa: it defaults to hotd0g, which needs no App Group, and falls back to worse_query.")
            }

            Section {
                Picker(selection: Binding(
                    get: { store.escaperMethod },
                    set: { store.applyEscaperMethod($0) }
                )) {
                    Text("hotd0g").tag(Int(WCEscaperMethod.hotd0g.rawValue))
                    Text("worse_query").tag(Int(WCEscaperMethod.worseQuery.rawValue))
                } label: {
                    Text("Exploit")
                }
                row("Status", value: store.sandboxStatusText)
                Button {
                    showsGroupSheet = true
                } label: {
                    HStack {
                        Text("Sandbox Settings")
                            .foregroundStyle(Color(uiColor: .label))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                row("WeChat Container", value: store.containerPath.map { ($0 as NSString).lastPathComponent } ?? String(localized: "Not Found"))
            } header: {
                Text("Sandbox")
            } footer: {
                Text("hotd0g needs no App Group and reaches the WeChat container directly. worse_query goes through an App Group container query and stops working from iOS 27.3 beta 2; whichever is not selected is still tried as a fallback.")
            }

            Section {
                NavigationLink {
                    CreditsView()
                } label: {
                    Label("Credits & Licenses", systemImage: "text.book.closed")
                }
            } footer: {
                aboutFooter.padding(.top, 8)
            }
        }
        .compatListSectionSpacing(16)
        .navigationTitle("About")
        .sheet(isPresented: $showsGroupSheet) {
            NavigationStack { SandboxSettingsView() }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showsGuide) {
            OnboardingView { showsGuide = false }
        }
    }

    /// 单行行的标题 + 值：标题永不换行，值放不下就从中间截断。
    private func row(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 0)
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var aboutFooter: some View {
        let year = Calendar.current.component(.year, from: .now)
        return VStack(spacing: 5) {
            Text("Version: \(store.appVersion) (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"))")
                .foregroundStyle(.secondary)
            Text("Developed by huamidev")
                .foregroundStyle(.secondary.opacity(0.7))
            Text("© \(String(year)) huamidev. All rights reserved.")
                .foregroundStyle(.secondary.opacity(0.5))
        }
        .font(.caption)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}

// MARK: - 品牌图标

struct BrandMark: View {
    var size: CGFloat = 44

    var body: some View {
        Image("AppIconMark")
            .resizable()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - GitHub 链接行

struct GitHubRow: View {
    let title: String
    let url: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let link = URL(string: url) { openURL(link) }
        } label: {
            HStack(spacing: 12) {
                Image("GitHubMark")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .foregroundStyle(Color(uiColor: .label))
                Text(title)
                    .foregroundStyle(.tint)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 兼容系统

struct CompatibilityView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(InstallGuide.routes) { InstallRouteCard(route: $0) }
                Link("worse_query Compatibility", destination: URL(string: "https://github.com/forcequitOS/worse_query")!)
                    .font(.footnote)
                    .padding(.leading, 4)
            }
            .padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Compatibility")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 鸣谢与许可

struct CreditsView: View {
    var body: some View {
        List {
            Section("License") {
                NavigationLink {
                    LicenseTextView(title: "GNU GPL v3", resource: "WCLab-GPL-3.0")
                } label: {
                    Text("GNU GPL v3")
                }
            }

            Section("Credits") {
                credit("WCDuoGlass", author: "PIE-xu", url: "https://github.com/PIE-xu/WCDuoGlass")
                credit("worse_query", author: "forcequitOS · Taj C", url: "https://github.com/forcequitOS/worse_query")
                credit("GestaltX", author: "huami1314", url: "https://github.com/huami1314/GestaltX")
                credit("WCABTestConfig", author: "huami1314", url: "https://github.com/huami1314/WCABTestConfig")
            }
        }
        .navigationTitle("Credits & Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func credit(_ project: String, author: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            LabeledContent {
                Text(author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            } label: {
                Text(project)
                    .foregroundStyle(.primary)
            }
        }
    }
}

struct LicenseTextView: View {
    let title: String
    let resource: String

    private var paragraphs: [String] {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return [String(localized: "The full license text isn't bundled. See the LICENSE file at https://github.com/huami1314/WCLab.")]
        }
        return text
            .components(separatedBy: "\n\n")
            .map { paragraph in
                paragraph.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(paragraph)
                        .font(.footnote)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
