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
                // 復元の機能は第5段階まで未実装のため、案内の文だけを表示する
                Text("バックアップからの復元は、今後のバージョンで使えるようになる予定です。")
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
