//
//  PlanStore.swift
//  週献立めも
//
//  週間献立の保存の処理（technical-design 4.6「接続の管理」の、エンティティごとの型）
//  料理の追加・削除、人数の変更、週の置き換え（週コピー）を行う。どれも Database.save(changes:reload:) の変更の処理の中で呼ぶ。
//  元になる変更と同じトランザクションで、対象の週に再計算の印（needs_recalculation=1）を立てる（technical-design 6章）。
//  週の行（shopping_list_week）がない週には、印だけの行を作る（再計算の反映で 0 に戻る）。
//  渡された値（weekKey が月曜日であること、人数の範囲など）は検証しない（入力の検証は呼び出し側の役割。DBの制約は二重の守り）。
//

import Foundation

enum PlanStoreError: Error, Equatable {
    case dishNotFound(id: String)                 // 削除・更新しようとした料理がない
    case unexpectedChangeCount(Int32)             // 変更した行がちょうど1行でない
}

enum PlanStore {

    // 料理を、その曜日の最後に追加する。週の献立（weekly_plan）がなければ newPlanID で作る
    static func addDish(id: String, weekKey: String, weekday: Int, recipeID: String, servings: Int, newPlanID: String,
                        in connection: SQLiteConnection) throws {
        let planID = try planID(weekKey: weekKey, creatingWith: newPlanID, in: connection)
        let next = try connection.queryStrings(
            "SELECT coalesce(max(display_order) + 1, 0) FROM planned_dish WHERE plan_id = ? AND weekday = ?",
            binding: [planID, String(weekday)]).first ?? "0"
        try connection.execute("""
            INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, ?, ?, ?)
            """, binding: [id, planID, recipeID, String(weekday), String(servings), next])
        try ShoppingListStore.markNeedsRecalculation(weekKeys: [weekKey], in: connection)
    }

    // 料理を献立から削除する（レシピは削除しない）。週の献立は残す。料理があった週の weekKey を返す
    @discardableResult
    static func removeDish(id: String, in connection: SQLiteConnection) throws -> String {
        let weekKey = try weekKey(ofDish: id, in: connection)
        let deleted = try connection.execute("DELETE FROM planned_dish WHERE id = ?", binding: [id])
        guard deleted == 1 else { throw PlanStoreError.unexpectedChangeCount(deleted) }
        try ShoppingListStore.markNeedsRecalculation(weekKeys: [weekKey], in: connection)
        return weekKey
    }

    // 料理の人数を変える。料理があった週の weekKey を返す
    @discardableResult
    static func updateServings(dishID: String, servings: Int, in connection: SQLiteConnection) throws -> String {
        let weekKey = try weekKey(ofDish: dishID, in: connection)
        let updated = try connection.execute("UPDATE planned_dish SET servings = ? WHERE id = ?", binding: [String(servings), dishID])
        guard updated == 1 else { throw PlanStoreError.unexpectedChangeCount(updated) }
        try ShoppingListStore.markNeedsRecalculation(weekKeys: [weekKey], in: connection)
        return weekKey
    }

    // 週の料理をすべて置き換える（週コピー）。料理は渡されたIDのまま作る。コピー元には触れない
    static func replaceDishes(weekKey: String, with dishes: [PlannedDishRecord], newPlanID: String,
                              in connection: SQLiteConnection) throws {
        let planID = try planID(weekKey: weekKey, creatingWith: newPlanID, in: connection)
        try connection.execute("DELETE FROM planned_dish WHERE plan_id = ?", binding: [planID])
        for dish in dishes {
            try connection.execute("""
                INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, ?, ?, ?)
                """, binding: [dish.id, planID, dish.recipeID, String(dish.weekday), String(dish.servings), String(dish.displayOrder)])
        }
        try ShoppingListStore.markNeedsRecalculation(weekKeys: [weekKey], in: connection)
    }

    // MARK: - 補助

    private static func planID(weekKey: String, creatingWith newPlanID: String, in connection: SQLiteConnection) throws -> String {
        if let existing = try connection.queryStrings("SELECT id FROM weekly_plan WHERE week_key = ?", binding: [weekKey]).first {
            return existing
        }
        try connection.execute("INSERT INTO weekly_plan (id, week_key) VALUES (?, ?)", binding: [newPlanID, weekKey])
        return newPlanID
    }

    private static func weekKey(ofDish id: String, in connection: SQLiteConnection) throws -> String {
        guard let weekKey = try connection.queryStrings("""
            SELECT weekly_plan.week_key FROM planned_dish JOIN weekly_plan ON weekly_plan.id = planned_dish.plan_id
            WHERE planned_dish.id = ?
            """, binding: [id]).first else {
            throw PlanStoreError.dishNotFound(id: id)
        }
        return weekKey
    }
}
