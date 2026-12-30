//
//  AppModel+Settings.swift
//  週献立めも
//
//  週の献立のコピーと、調味料辞書の編集（requirements 3.2・3.3、screen-design §2・§6）
//

import Foundation

// 週コピーを実行できるか
enum WeekCopyAvailability: Equatable {
    case sameWeek                 // コピー元とコピー先が同じ週
    case sourceEmpty              // コピー元の週に献立がない
    case ready(replacesExisting: Bool)   // 実行できる。コピー先に献立があれば、置き換えの確認が必要
}

// 調味料の追加の結果
enum SeasoningAddResult: Equatable {
    case invalid(SeasoningInputError)   // 空欄・重複（保存しない）
    case saved(SaveStatus)
}

extension AppModel {

    // MARK: - 週コピー（コピー先は表示中の週に固定）

    func copyAvailability(from sourceWeekKey: String) -> WeekCopyAvailability {
        if sourceWeekKey == selectedWeekKey { return .sameWeek }
        guard !(data.plan(weekKey: sourceWeekKey)?.dishes.isEmpty ?? true) else { return .sourceEmpty }
        return .ready(replacesExisting: !(data.plan(weekKey: selectedWeekKey)?.dishes.isEmpty ?? true))
    }

    // コピー元の週の曜日・料理・人数・並び順を、表示中の週へ独立した献立としてコピーする。
    // コピー先の週の料理はすべて置き換える（置き換えの確認は画面で行ってから呼ぶ）。コピー元は変更しない。
    // コピー先の週を再計算し、手動削除・購入済みの状態をリセットする
    func copyWeek(from sourceWeekKey: String) async -> SaveStatus {
        let destination = selectedWeekKey
        guard sourceWeekKey != destination, WeekCalendar.isValidWeekKey(sourceWeekKey), WeekCalendar.isValidWeekKey(destination) else {
            return .notCommitted
        }
        let newPlanID = UUID().uuidString
        return await saveAndRecalculate { connection in
            // コピー元は、同じトランザクションの中で保存先から読む
            let source = try AppDataStore.loadPlans(in: connection).first { $0.weekKey == sourceWeekKey }
            guard let dishes = source?.dishes, !dishes.isEmpty else { throw WeekCopyError.sourceEmpty }
            let copied = dishes.map {
                PlannedDishRecord(id: UUID().uuidString, recipeID: $0.recipeID, weekday: $0.weekday, servings: $0.servings,
                                  displayOrder: $0.displayOrder)
            }
            try PlanStore.replaceDishes(weekKey: destination, with: copied, newPlanID: newPlanID, in: connection)
        }
    }

    // MARK: - 調味料辞書

    func addSeasoning(_ input: String) async -> SeasoningAddResult {
        let name: String
        do {
            name = try SeasoningInputValidation.validatedName(input, existing: data.seasonings.map(\.name))
        } catch let error as SeasoningInputError {
            return .invalid(error)
        } catch {
            return .invalid(.empty)
        }
        let id = UUID().uuidString
        return .saved(await saveAndRecalculate { try SeasoningStore.add(id: id, name: name, in: $0) })
    }

    func deleteSeasoning(id: String) async -> SaveStatus {
        await saveAndRecalculate { try SeasoningStore.delete(id: id, in: $0) }
    }
}

enum WeekCopyError: Error, Equatable {
    case sourceEmpty
}
