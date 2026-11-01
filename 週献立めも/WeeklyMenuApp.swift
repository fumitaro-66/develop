//
//  WeeklyMenuApp.swift
//  週献立めも
//
//  Created by 酒井郁海也 on 2026/10/26.
//

import SwiftUI

@main
@MainActor
struct WeeklyMenuApp: App {
    // 起動の種類はプロセスの起動時に一度だけ決める（technical-design 4.6「画面への接続」）
    @State private var model = AppModel(mode: LaunchMode.current)

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .task { await model.launch() }   // 単体テストのための起動では、launch の中で何もしない
        }
    }
}
