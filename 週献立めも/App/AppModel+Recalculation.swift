//
//  AppModel+Recalculation.swift
//  週献立めも
//
//  買い物リストの再計算と、購入済み・手動削除の操作（data-design 4章・5章、technical-design 6章）
//  元になる変更は、同じトランザクションで対象週に再計算の印（needs_recalculation=1）を立てて保存してある。
//  ここでは、印の立っている全週を1回の変更の処理（1つのトランザクション）の中で計算し、すべて成功した場合だけ反映する。
//  計算が1週でも失敗した場合は、変更の処理がエラーで終わってトランザクションが取り消され、
//  旧リスト・状態・印（needs_recalculation=1）はそのまま残る（古い可能性の表示と再試行に使う）。
//

import Foundation

extension AppModel {

    // 再計算の印の立っている全週を再計算する。再試行の操作でも呼ぶ
    func recalculatePendingWeeks() async {
        guard !data.weeksNeedingRecalculation.isEmpty else {
            lastRecalculationFailed = false
            return
        }
        let (status, _) = await saveReportingChangesError { connection in
            // 計算には、同じトランザクションの中で読んだ保存先のデータを使う（画面の状態の古さに左右されない）
            let current = try AppDataStore.load(in: connection)
            let weeks = try current.weeksNeedingRecalculation.map { weekKey in
                ShoppingListWeekRecord(weekKey: weekKey, items: try ShoppingListCalculator.calculate(weekKey: weekKey, data: current))
            }
            // 成功した場合は、対象週の項目と状態を作り直し（購入済み・手動削除はリセット）、印を0に戻す
            try ShoppingListStore.applyRecalculation(weeks, in: connection)
        }
        lastRecalculationFailed = status != .committed
    }

    // MARK: - 購入済み・手動削除（状態だけを更新する。レシピと献立は変えない）

    func setPurchased(_ value: Bool, weekKey: String, itemKey: String) async -> SaveStatus {
        await save { try ShoppingListStore.setPurchased(value, weekKey: weekKey, itemKey: itemKey, in: $0) }
    }

    func setManuallyRemoved(_ value: Bool, weekKey: String, itemKey: String) async -> SaveStatus {
        await save { try ShoppingListStore.setManuallyRemoved(value, weekKey: weekKey, itemKey: itemKey, in: $0) }
    }
}
