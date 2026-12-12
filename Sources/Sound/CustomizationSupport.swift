// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  CustomizationSupport.swift
//  通知铃声 / 启动图功能的公共支撑：移植自 GestaltX（同为 GPL-3.0），
//  去掉 L() 本地化依赖，错误文案走 String Catalog。
//

import Foundation
import CryptoKit

/// 带可读提示的失败，文案按界面语言翻译。
struct CustomizationFailure: LocalizedError {
    let message: String
    init(_ message: String.LocalizationValue) { self.message = String(localized: message) }
    var errorDescription: String? { message }
}

enum CustomizationFiles {
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
