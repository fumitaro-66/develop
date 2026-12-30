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
            case let .failed(failure) where failure.isInitialCreation:
                // 初回の作成の失敗：保存されたデータがないため、読み込み中の表示の上にポップアップで再試行を案内する
                InitialCreationFailureView {
                    Task { await model.retry() }
                }
            case let .failed(failure):
                LaunchErrorView(stage: failure.stage) {
                    Task { await model.retry() }
                }
            case .loaded:
                WeeklyMenuView(model: model)
                    .safeAreaInset(edge: .top) {
                        if let reason = model.writeStopReason {
                            WriteStopBanner(reason: reason) {
                                Task { await model.retryStoppedWrites() }
                            }
                        }
                    }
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

// 書き込みを止めているときの表示（technical-design 4.6 ⑦）。再試行はユーザーの操作で1回ずつ行う
private struct WriteStopBanner: View {
    let reason: WriteStopReason
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(reason == .saveResultUnknown ? "保存状態を確認できません" : "保存したデータを読み直せません",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
            Text("確認できるまで、変更の保存を止めています。「再試行」で確認してください。解決しない場合は、アプリを終了して起動し直すか、設定のバックアップから復元してください。")
                .font(.footnote)
            Button("再試行", action: retry)
                .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.2))
    }
}

// 初回の作成の失敗のポップアップ（screen-design §8「初回起動でデータベースを作れない場合」）。
// 失敗のたびに作り直されるため、再試行に失敗すると同じポップアップがもう一度表示される
private struct InitialCreationFailureView: View {
    let retry: () -> Void
    @State private var isPresented = true

    var body: some View {
        LoadingView()
            .alert("データの保存先を作成できませんでした", isPresented: $isPresented) {
                Button("再試行", action: retry)
            } message: {
                Text("iPhoneの空き容量を確認してから、「再試行」をタップしてください。")
            }
    }
}
