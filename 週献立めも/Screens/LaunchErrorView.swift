//
//  LaunchErrorView.swift
//  週献立めも
//
//  起動のエラーの画面（screen-design §8「起動のエラーの画面」）
//  失敗した段階から利用者向けの説明の文を決める。失敗の原因の内容（LaunchFailure.detail）は表示しない。
//

import SwiftUI

struct LaunchErrorView: View {
    let stage: LaunchStage
    let retry: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("データを読み込めませんでした")
                    .font(.title2.bold())
                Text(Self.message(for: stage))
                Text("「再試行」をタップしてください。")
                Button("再試行", action: retry)
                    .buttonStyle(.borderedProminent)
                // データベースを開けない状態では復元できないため、起動できた場合の復元の場所を案内する（2026-12-31 ユーザー承認）
                Text("起動できた場合は、設定のバックアップ・復元から復元できます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
    }

    static func message(for stage: LaunchStage) -> String {
        switch stage {
        case .location, .folder: return "データの保存先を準備できませんでした。"
        case .open: return "データベースを開けませんでした。"
        case .read: return "レシピを読み込めませんでした。"
        }
    }
}
