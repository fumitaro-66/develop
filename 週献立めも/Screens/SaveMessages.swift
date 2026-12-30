//
//  SaveMessages.swift
//  週献立めも
//
//  保存の結果を利用者向けの文にする（screen-design §1「保存や再計算のエラーは…日本語で表示し、可能な場合は再試行方法を提示する」）
//

import Foundation

enum SaveMessages {

    // 確定した場合は nil（文を出さない）
    static func failure(for status: SaveStatus) -> String? {
        switch status {
        case .committed:
            return nil
        case .notCommitted:
            return "保存できませんでした。入力内容はそのまま残っています。もう一度保存してください。"
        case .unknown:
            return "保存できたかどうかを確認できませんでした。画面上部の「再試行」で保存状態を確認してください。"
        }
    }
}
