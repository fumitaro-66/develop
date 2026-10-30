//
//  RecipeStore.swift
//  週献立めも
//
//  レシピの保存・読み込みの処理（technical-design 4.6「接続の管理」の、エンティティごとの型）
//  レシピの登録・更新・読み込み・削除を行う（data-design 5章「削除・トランザクション」、test-design DB-007・DB-012）。
//  登録・更新・削除は、Database.save(changes:reload:) の変更の処理の中で呼び、1つのトランザクションで行う。
//  渡された値は検証も補正もしない（入力の検証はドメイン層の役割）。読み込みも保存値をそのまま返す。
//

import Foundation

// レシピの材料（ドメインの型は入力の検証の段階で決める）
struct RecipeIngredientRecord: Equatable {
    let id: String
    let ingredientName: String
    let quantityType: String        // "numeric" または "text"
    let numericAmount: String?      // 正規化済みの10進文字列。読み込みでは保存値をそのまま入れる
    let unit: String?
    let textAmount: String?
    let displayOrder: Int
}

// レシピ（created_at・updated_at は NULL のままにするため持たない）
struct RecipeRecord: Equatable {
    let id: String
    let name: String
    let baselineServings: Int
    let referenceURL: String?
    let notes: String?
    let ingredients: [RecipeIngredientRecord]
}

enum RecipeStoreError: Error, Equatable {
    case recipeNotFound(id: String)                         // 削除・更新しようとしたレシピが存在しない
    case unexpectedDeleteCount(Int32)                       // レシピの削除で消えた行がちょうど1行でない
    case unexpectedUpdateCount(Int32)                       // レシピの行の更新で、更新した行がちょうど1行でない
    case unreadableInteger(column: String, value: String?)  // 整数の列を Int に変えられない（DBの制約があるため通常は起こらない）
}

enum RecipeStore {

    // レシピと材料を作る。材料は0件でもよい。新しいレシピはどの週の献立にも使われていないため、再計算の印は立てない
    static func addRecipe(_ recipe: RecipeRecord, in connection: SQLiteConnection) throws {
        try connection.execute("""
            INSERT INTO recipe (id, name, baseline_servings, reference_url, notes) VALUES (?, ?, ?, ?, ?)
            """, binding: [recipe.id, recipe.name, String(recipe.baselineServings), recipe.referenceURL, recipe.notes])
        try insertIngredients(recipe.ingredients, recipeID: recipe.id, in: connection)
    }

    // レシピを更新し、材料を渡されたIDのまま作り直す（渡されなかった材料は削除されたことになる）。
    // 基準人数か材料が変わっていれば、そのレシピを使っている全週のうち買い物リストの週の行がある週に印を立てる。
    // 印を立てる対象として求めた、そのレシピを使っている週の week_key を返す（deleteRecipe と同じ意味。変わっていなければ求めないため空）
    @discardableResult
    static func updateRecipe(_ recipe: RecipeRecord, in connection: SQLiteConnection) throws -> [String] {
        // 1. 対象のレシピがあるかを確かめる
        try requireRecipe(id: recipe.id, in: connection)
        // 2. 保存されている基準人数と材料を読み、渡された値と比べる
        let storedServings = try connection.queryRows("SELECT baseline_servings FROM recipe WHERE id = ?", binding: [recipe.id])
        let servingsChanged = try integer(storedServings.first?.first ?? nil, column: "baseline_servings") != recipe.baselineServings
        let ingredientsChanged = comparable(try loadIngredients(recipeID: recipe.id, in: connection)) != comparable(recipe.ingredients)
        let changed = servingsChanged || ingredientsChanged
        // 3. 変わっていれば、そのレシピを使っている週に印を立てる
        let weekKeys = changed ? try markWeeksUsingRecipe(id: recipe.id, in: connection) : []
        // 4. レシピの行を更新する
        let updated = try connection.execute("""
            UPDATE recipe SET name = ?, baseline_servings = ?, reference_url = ?, notes = ? WHERE id = ?
            """, binding: [recipe.name, String(recipe.baselineServings), recipe.referenceURL, recipe.notes, recipe.id])
        guard updated == 1 else { throw RecipeStoreError.unexpectedUpdateCount(updated) }
        // 5. 材料をすべて削除し、渡された材料を渡されたIDのまま作り直す
        try connection.execute("DELETE FROM recipe_ingredient WHERE recipe_id = ?", binding: [recipe.id])
        try insertIngredients(recipe.ingredients, recipeID: recipe.id, in: connection)
        return weekKeys
    }

    // 全レシピを読む。保存値は検証も補正もしない。材料は display_order、id の順。レシピの並び順は保証しない
    static func loadRecipes(in connection: SQLiteConnection) throws -> [RecipeRecord] {
        let recipeRows = try connection.queryRows("SELECT id, name, baseline_servings, reference_url, notes FROM recipe ORDER BY id")
        var ingredientsByRecipe: [String: [RecipeIngredientRecord]] = [:]
        for row in try connection.queryRows("SELECT recipe_id, \(ingredientColumns) FROM recipe_ingredient ORDER BY recipe_id, display_order, id") {
            ingredientsByRecipe[row[0] ?? "", default: []].append(try ingredient(from: Array(row.dropFirst())))
        }
        return try recipeRows.map { row in
            let id = row[0] ?? ""
            return RecipeRecord(id: id, name: row[1] ?? "", baselineServings: try integer(row[2], column: "baseline_servings"),
                                referenceURL: row[3], notes: row[4], ingredients: ingredientsByRecipe[id] ?? [])
        }
    }

    // レシピ、その材料、全週のそのレシピの料理を削除する。週の献立（weekly_plan）は削除しない。
    // 削除の前に、そのレシピを使っている全週を求め、そのうち買い物リストの週の行がある週だけ needs_recalculation を1にする（行は作らない）。
    // 失敗したらエラーを投げる（取り消しは Database が行う）。そのレシピを使っていた週の week_key を返す
    @discardableResult
    static func deleteRecipe(id: String, in connection: SQLiteConnection) throws -> [String] {
        // ① 対象のレシピがあるかを確かめる
        try requireRecipe(id: id, in: connection)
        // ②・③ 料理を消す前に、そのレシピを使っている全週を求め、買い物リストの週の行がある週だけ印を立てる
        let weekKeys = try markWeeksUsingRecipe(id: id, in: connection)
        // ④ 料理（全週）、⑤ 材料、⑥ レシピの順に削除する
        try connection.execute("DELETE FROM planned_dish WHERE recipe_id = ?", binding: [id])
        try connection.execute("DELETE FROM recipe_ingredient WHERE recipe_id = ?", binding: [id])
        let deleted = try connection.execute("DELETE FROM recipe WHERE id = ?", binding: [id])
        guard deleted == 1 else { throw RecipeStoreError.unexpectedDeleteCount(deleted) }
        return weekKeys
    }

    // MARK: - 共通の処理

    private static func requireRecipe(id: String, in connection: SQLiteConnection) throws {
        guard try connection.queryStrings("SELECT count(*) FROM recipe WHERE id = ?", binding: [id]) == ["1"] else {
            throw RecipeStoreError.recipeNotFound(id: id)
        }
    }

    // そのレシピを使っている全週を求め、買い物リストの週の行がある週だけ needs_recalculation を1にする（行は作らない）。
    // そのレシピを使っている週の week_key を返す
    private static func markWeeksUsingRecipe(id: String, in connection: SQLiteConnection) throws -> [String] {
        let weekKeys = try connection.queryStrings("""
            SELECT DISTINCT weekly_plan.week_key FROM planned_dish
            JOIN weekly_plan ON weekly_plan.id = planned_dish.plan_id
            WHERE planned_dish.recipe_id = ? ORDER BY weekly_plan.week_key
            """, binding: [id])
        for weekKey in weekKeys {
            try connection.execute("UPDATE shopping_list_week SET needs_recalculation = 1 WHERE week_key = ?", binding: [weekKey])
        }
        return weekKeys
    }

    private static func insertIngredients(_ ingredients: [RecipeIngredientRecord], recipeID: String, in connection: SQLiteConnection) throws {
        for ingredient in ingredients {
            try connection.execute("""
                INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, binding: [ingredient.id, recipeID, ingredient.ingredientName, ingredient.quantityType,
                               ingredient.numericAmount, ingredient.unit, ingredient.textAmount, String(ingredient.displayOrder)])
        }
    }

    private static let ingredientColumns = "id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order"

    private static func loadIngredients(recipeID: String, in connection: SQLiteConnection) throws -> [RecipeIngredientRecord] {
        try connection.queryRows("SELECT \(ingredientColumns) FROM recipe_ingredient WHERE recipe_id = ? ORDER BY display_order, id",
                                 binding: [recipeID]).map(ingredient(from:))
    }

    private static func ingredient(from row: [String?]) throws -> RecipeIngredientRecord {
        RecipeIngredientRecord(id: row[0] ?? "", ingredientName: row[1] ?? "", quantityType: row[2] ?? "",
                               numericAmount: row[3], unit: row[4], textAmount: row[5],
                               displayOrder: try integer(row[6], column: "display_order"))
    }

    private static func integer(_ value: String?, column: String) throws -> Int {
        guard let value, let number = Int(value) else { throw RecipeStoreError.unreadableInteger(column: column, value: value) }
        return number
    }

    // 再計算の印の判定で比べる内容：display_order、id の順に並べ、IDを除いた材料の内容（表示順を含む）
    private struct ComparableIngredient: Equatable {
        let ingredientName: String
        let quantityType: String
        let numericAmount: String?
        let unit: String?
        let textAmount: String?
        let displayOrder: Int
    }

    private static func comparable(_ ingredients: [RecipeIngredientRecord]) -> [ComparableIngredient] {
        ingredients
            .sorted { ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id) }
            .map { ComparableIngredient(ingredientName: $0.ingredientName, quantityType: $0.quantityType, numericAmount: $0.numericAmount,
                                        unit: $0.unit, textAmount: $0.textAmount, displayOrder: $0.displayOrder) }
    }
}
