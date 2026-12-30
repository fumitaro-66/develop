//
//  AppModel+Plan.swift
//  週献立めも
//
//  週間献立の操作（requirements 3.2、screen-design §2）
//  料理の追加・削除・人数の変更は、その週に再計算の印を立てて保存し、確定したら再計算する（data-design 4章）。
//

import Foundation

// 人数の変更の結果
enum ServingsChangeResult: Equatable {
    case invalidInput           // 1〜99の整数ではない（保存しない）
    case saved(SaveStatus)
}

extension AppModel {

    // MARK: - 週の移動

    func showWeek(offsetBy weeks: Int) {
        if let key = WeekCalendar.weekKey(selectedWeekKey, offsetByWeeks: weeks) { selectedWeekKey = key }
    }

    func showCurrentWeek() {
        selectedWeekKey = WeekCalendar.weekKey(containing: Date())
    }

    // MARK: - 料理

    // 料理を追加したときの人数の初期値（2026-12-31 ユーザー決定）
    static let defaultServings = 2

    // レシピを、表示中の週の曜日の最後に追加する。人数の初期値は2人（レシピの基準人数によらない）
    func addDish(recipe: RecipeRecord, weekday: Int) async -> SaveStatus {
        let weekKey = selectedWeekKey
        guard WeekCalendar.isValidWeekKey(weekKey), (1...7).contains(weekday) else { return .notCommitted }
        let dishID = UUID().uuidString
        let planID = UUID().uuidString
        let servings = Self.defaultServings
        return await saveAndRecalculate {
            try PlanStore.addDish(id: dishID, weekKey: weekKey, weekday: weekday, recipeID: recipe.id,
                                  servings: servings, newPlanID: planID, in: $0)
        }
    }

    // 料理を献立から削除する（レシピは削除しない）
    func removeDish(id: String) async -> SaveStatus {
        await saveAndRecalculate { try PlanStore.removeDish(id: id, in: $0) }
    }

    // 人数の入力を検証し（data-design 3.1「人数の入力」）、正しければ保存する
    func changeServings(dishID: String, input: String) async -> ServingsChangeResult {
        guard let servings = try? RecipeInputValidation.normalizedServings(input) else { return .invalidInput }
        return .saved(await saveAndRecalculate { try PlanStore.updateServings(dishID: dishID, servings: servings, in: $0) })
    }

    // 表示中の週の、曜日ごとの料理（表示順）
    func dishes(weekKey: String, weekday: Int) -> [PlannedDishRecord] {
        (data.plan(weekKey: weekKey)?.dishes ?? []).filter { $0.weekday == weekday }
    }
}
