//
//  AppModel+Backup.swift
//  週献立めも
//
//  バックアップの作成と復元（requirements 3.4、screen-design §7）
//

import Foundation

// 復元の結果
enum RestoreResult: Equatable {
    case restored(unmatchedStates: Int)   // 一致しなかったため復元できなかった状態の件数（復元の失敗ではない）
    case calculationFailed                // 再計算に失敗したため復元しなかった（現行データは変わらない）
    case notSaved(SaveStatus)             // 保存できなかった（notCommitted：現行データは変わらない／unknown：書き込みを止めている）
}

extension AppModel {

    // 表示している全データ（保存のあとに保存先から読み直したもの）からバックアップのファイルの内容を作る。アプリのデータは変えない
    func makeBackupData(now: Date = Date()) throws -> Data {
        try BackupCodec.encode(BackupCodec.makeDocument(from: data, exportedAt: now))
    }

    // 検証済みのバックアップで、現行データを一括で置き換える（確認は画面で行ってから呼ぶ）
    func restore(_ document: BackupDocument) async -> RestoreResult {
        let unmatched = UnmatchedCounter()
        let (status, changesError) = await saveReportingChangesError { connection in
            unmatched.count = try BackupRestore.restore(document, in: connection)
        }
        switch status {
        case .committed:
            lastRecalculationFailed = false
            return .restored(unmatchedStates: unmatched.count)
        case .notCommitted where changesError is ShoppingListCalculationError:
            return .calculationFailed
        default:
            return .notSaved(status)
        }
    }
}

private final class UnmatchedCounter {
    var count = 0
}
