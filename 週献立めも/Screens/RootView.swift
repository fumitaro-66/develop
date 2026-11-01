//
//  RootView.swift
//  週献立めも
//
//  最初の画面。起動の種類と起動の状態で表示を分ける（technical-design 4.6「画面への接続」、screen-design §8）
//

import SwiftUI

struct RootView: View {
    let model: AppModel

    var body: some View {
        if model.launchMode == .unitTestHost {
            // 単体テストのための起動：起動の状態を見ず、データを使わない最小の表示にする
            Text("週献立めも")
        } else {
            switch model.state {
            case .launching:
                LoadingView()
            case let .failed(failure):
                LaunchErrorView(stage: failure.stage) {
                    Task { await model.retry() }
                }
            case .loaded:
                WeeklyMenuView(recipes: model.recipes)
            }
        }
    }
}

// 読み込み中の表示（起動の処理の間と再試行の間）
private struct LoadingView: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("読み込み中…")
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
