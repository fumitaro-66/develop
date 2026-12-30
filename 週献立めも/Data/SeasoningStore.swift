//
//  SeasoningStore.swift
//  週献立めも
//
//  調味料辞書の保存の処理（technical-design 4.6「接続の管理」の、エンティティごとの型）
//  追加・削除と同じトランザクションで、その調味料名と完全一致する材料名を含む週に再計算の印を立てる（data-design 4章）。
//  名前の検証（空欄・重複）は呼び出し側の役割（SeasoningInputValidation）。DBの一意制約は二重の守り。
//

import Foundation

enum SeasoningStoreError: Error, Equatable {
    case seasoningNotFound(id: String)
    case unexpectedChangeCount(Int32)
}

enum SeasoningStore {

    // ユーザーが追加した調味料として作る。印を立てた週を返す
    @discardableResult
    static func add(id: String, name: String, in connection: SQLiteConnection) throws -> [String] {
        try connection.execute("INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, ?, 'user')", binding: [id, name])
        return try markWeeksUsing(ingredientName: name, in: connection)
    }

    // 調味料を削除する（初期データの調味料も削除できる）。印を立てた週を返す
    @discardableResult
    static func delete(id: String, in connection: SQLiteConnection) throws -> [String] {
        guard let name = try connection.queryStrings("SELECT seasoning_name FROM seasoning WHERE id = ?", binding: [id]).first else {
            throw SeasoningStoreError.seasoningNotFound(id: id)
        }
        let deleted = try connection.execute("DELETE FROM seasoning WHERE id = ?", binding: [id])
        guard deleted == 1 else { throw SeasoningStoreError.unexpectedChangeCount(deleted) }
        return try markWeeksUsing(ingredientName: name, in: connection)
    }

    // その名前と完全一致する材料名を含む週（献立の料理のレシピの材料）に印を立てる
    private static func markWeeksUsing(ingredientName name: String, in connection: SQLiteConnection) throws -> [String] {
        let weekKeys = try connection.queryStrings("""
            SELECT DISTINCT weekly_plan.week_key FROM planned_dish
            JOIN weekly_plan ON weekly_plan.id = planned_dish.plan_id
            JOIN recipe_ingredient ON recipe_ingredient.recipe_id = planned_dish.recipe_id
            WHERE recipe_ingredient.ingredient_name = ? ORDER BY weekly_plan.week_key
            """, binding: [name])
        try ShoppingListStore.markNeedsRecalculation(weekKeys: weekKeys, in: connection)
        return weekKeys
    }
}
