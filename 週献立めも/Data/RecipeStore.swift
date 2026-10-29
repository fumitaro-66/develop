//
//  RecipeStore.swift
//  週献立めも
//
//  レシピの保存・読み込みの処理（technical-design 4.6「接続の管理」の、エンティティごとの型）
//  第5段階：レシピの削除だけを実装する（data-design 5章「削除・トランザクション」、test-design DB-007）。
//  ここにある処理は、Database.save(changes:reload:) の変更の処理の中で呼び、1つのトランザクションで行う。
//

import Foundation

enum RecipeStoreError: Error, Equatable {
    case recipeNotFound(id: String)            // 削除しようとしたレシピが存在しない
    case unexpectedDeleteCount(Int32)          // レシピの削除で消えた行がちょうど1行でない
}

enum RecipeStore {

    // レシピ、その材料、全週のそのレシピの料理を削除する。週の献立（weekly_plan）は削除しない。
    // 削除の前に、そのレシピを使っている全週を求め、そのうち買い物リストの週の行がある週だけ needs_recalculation を1にする（行は作らない）。
    // 失敗したらエラーを投げる（取り消しは Database が行う）。そのレシピを使っていた週の week_key を返す
    @discardableResult
    static func deleteRecipe(id: String, in connection: SQLiteConnection) throws -> [String] {
        // ① 対象のレシピがあるかを確かめる
        guard try connection.queryStrings("SELECT count(*) FROM recipe WHERE id = ?", binding: [id]) == ["1"] else {
            throw RecipeStoreError.recipeNotFound(id: id)
        }
        // ② 料理を消す前に、そのレシピを使っている全週を求める
        let weekKeys = try connection.queryStrings("""
            SELECT DISTINCT weekly_plan.week_key FROM planned_dish
            JOIN weekly_plan ON weekly_plan.id = planned_dish.plan_id
            WHERE planned_dish.recipe_id = ? ORDER BY weekly_plan.week_key
            """, binding: [id])
        // ③ 買い物リストの週の行がある週だけ、再計算が必要という印を立てる
        for weekKey in weekKeys {
            try connection.execute("UPDATE shopping_list_week SET needs_recalculation = 1 WHERE week_key = ?", binding: [weekKey])
        }
        // ④ 料理（全週）、⑤ 材料、⑥ レシピの順に削除する
        try connection.execute("DELETE FROM planned_dish WHERE recipe_id = ?", binding: [id])
        try connection.execute("DELETE FROM recipe_ingredient WHERE recipe_id = ?", binding: [id])
        let deleted = try connection.execute("DELETE FROM recipe WHERE id = ?", binding: [id])
        guard deleted == 1 else { throw RecipeStoreError.unexpectedDeleteCount(deleted) }
        return weekKeys
    }
}
