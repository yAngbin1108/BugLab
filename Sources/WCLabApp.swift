// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

@main
struct WCLabApp: App {
    init() {
        // 第一件事：把日志落到 Documents/wclab.log。之后无论卡死还是闪退，
        // 都能在「关于 → 运行日志」里看到崩在哪一步。
        WCLogOpenSession()
        WCLogMark("app launch")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
