// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  Compat.swift
//  iOS 16 缺的几个 iOS 17 API 的回退实现（巨魔装包要覆盖到 16.0）。
//

import SwiftUI

/// iOS 16 没有 ContentUnavailableView，这里补一个观感接近的占位视图；17 及以上直接用系统的。
struct EmptyStatePlaceholder: View {
    private let title: LocalizedStringKey
    private let systemImage: String
    private let description: Text?

    init(_ title: LocalizedStringKey, systemImage: String, description: Text? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
    }

    var body: some View {
        if #available(iOS 17.0, *) {
            if let description {
                ContentUnavailableView(title, systemImage: systemImage, description: description)
            } else {
                ContentUnavailableView(title, systemImage: systemImage)
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                description?
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .padding(.horizontal, 24)
            .listRowBackground(Color.clear)
        }
    }
}

/// 搜索无结果占位，对应 ContentUnavailableView.search(text:)。
struct SearchEmptyPlaceholder: View {
    let text: String

    var body: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView.search(text: text)
        } else {
            EmptyStatePlaceholder("No Results", systemImage: "magnifyingglass",
                                  description: Text("No keys match “\(text)”."))
        }
    }
}

extension View {
    /// iOS 17 才有 listSectionSpacing，16 上原样返回。
    @ViewBuilder func compatListSectionSpacing(_ value: CGFloat) -> some View {
        if #available(iOS 17.0, *) {
            self.listSectionSpacing(value)
        } else {
            self
        }
    }
}
