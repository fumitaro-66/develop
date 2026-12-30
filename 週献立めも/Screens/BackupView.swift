//
//  BackupView.swift
//  週献立めも
//
//  S-06 バックアップ・復元（screen-design §7）。第5段階で作る
//

import SwiftUI

@MainActor
struct BackupView: View {
    let model: AppModel

    var body: some View {
        Text("バックアップ・復元は準備中です。")
            .foregroundStyle(.secondary)
            .navigationTitle("バックアップ・復元")
    }
}
