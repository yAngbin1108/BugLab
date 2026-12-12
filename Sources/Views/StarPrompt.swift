// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  StarPrompt.swift
//  和 GestaltX 一样的 GitHub star 提示：不在首次启动弹，启动后等 5 秒，
//  只弹一次；可以直接去点 star，也可以关掉。
//

import SwiftUI
import UIKit
import Combine

@MainActor
final class StarPromptController: ObservableObject {
    static let shared = StarPromptController()

    @Published var isPresented = false

    private let defaults = UserDefaults.standard
    private var didSchedule = false
    private let repositoryURL = URL(string: "https://github.com/yAngbin1108/BugLab")!

    private enum Key {
        static let state = "wclab.starPrompt.state"
    }

    private var state: String? { defaults.string(forKey: Key.state) }

    func startIfEligible() {
        guard !didSchedule else { return }
        didSchedule = true
        guard state == nil else { return }
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            // 这次安装只弹一次。
            defaults.set("shown", forKey: Key.state)
            isPresented = true
        }
    }

    func star() {
        defaults.set("starred", forKey: Key.state)
        isPresented = false
        UIApplication.shared.open(repositoryURL)
    }

    func sheetDismissed() {
        isPresented = false
    }
}

struct StarPromptView: View {
    @ObservedObject var controller: StarPromptController

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(colors: [.yellow, .orange],
                                           startPoint: .topLeading,
                                           endPoint: .bottomTrailing)
                        )
                        .frame(width: 64, height: 64)
                    Image(systemName: "star.fill")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 7) {
                    Text(String(localized: "Enjoying BugLab?"))
                        .font(.title2.bold())
                    Text(String(localized: "If BugLab is useful to you, a GitHub star helps a lot."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 30)

            Spacer(minLength: 18)

            VStack(spacing: 10) {
                Button {
                    controller.star()
                } label: {
                    Label(String(localized: "Star on GitHub"), systemImage: "star.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(.bottom, 18)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .presentationDetents([.height(340)])
        .presentationDragIndicator(.visible)
    }
}
