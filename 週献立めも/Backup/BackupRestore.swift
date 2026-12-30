//
//  BackupRestore.swift
//  週献立めも
//
//  バックアップからの復元（data-design 5章「復元」・6章、technical-design 7章）
//  Database.save(changes:reload:) の1回の変更の処理（1つのトランザクション）の中で、次をまとめて行う。
//    1. 現行データをすべて削除し、バックアップのデータを入れる
//    2. 入れたデータから全週の買い物リストを再計算する（アプリ内の表記ゆれ対応表を使う）
//    3. 再計算した項目と既定の状態を作り、固定キー・数量の種別・数量が一致する状態だけを当てはめる
//  どこかで失敗した場合は変更の処理がエラーで終わり、トランザクションが取り消されて現行データは変わらない。
//  復元時の再計算は通常の再計算と区別し、バックアップの状態を一律にリセットしない。
//

import Foundation

enum BackupRestore {

    // 復元を行い、一致しなかったため復元できなかった状態の件数を返す
    static func restore(_ document: BackupDocument, in connection: SQLiteConnection) throws -> Int {
        try deleteAll(in: connection)
        try insert(document, in: connection)

        let restored = try AppDataStore.load(in: connection)
        let weeks = try restored.plans.map(\.weekKey).sorted().map { weekKey in
            ShoppingListWeekRecord(weekKey: weekKey, items: try ShoppingListCalculator.calculate(weekKey: weekKey, data: restored))
        }
        try ShoppingListStore.applyRecalculation(weeks, in: connection)

        var itemsByKey: [String: ShoppingListItemRecord] = [:]
        for week in weeks {
            for item in week.items { itemsByKey[key(week.weekKey, item.itemKey)] = item }
        }
        var unmatched = 0
        for state in document.shoppingListStates {
            guard let item = itemsByKey[key(state.weekKey, state.itemKey)], item.quantityType == state.quantityType,
                  quantity(of: item) == state.quantity else {
                unmatched += 1
                continue
            }
            if state.purchased {
                try ShoppingListStore.setPurchased(true, weekKey: state.weekKey, itemKey: state.itemKey, in: connection)
            }
            if state.manuallyRemoved {
                try ShoppingListStore.setManuallyRemoved(true, weekKey: state.weekKey, itemKey: state.itemKey, in: connection)
            }
        }
        return unmatched
    }

    // MARK: - 補助

    // 外部キーの参照の向きに合わせ、参照する側から削除する（meta の revision は残す）
    private static func deleteAll(in connection: SQLiteConnection) throws {
        for table in ["shopping_list_item_state", "shopping_list_item", "shopping_list_week", "planned_dish", "weekly_plan",
                      "recipe_ingredient", "recipe", "seasoning"] {
            try connection.execute("DELETE FROM \(table)", binding: [])
        }
    }

    private static func insert(_ document: BackupDocument, in connection: SQLiteConnection) throws {
        let ingredientsByRecipe = Dictionary(grouping: document.recipeIngredients, by: \.recipeID)
        for recipe in document.recipes {
            let ingredients = (ingredientsByRecipe[recipe.id] ?? []).map {
                RecipeIngredientRecord(id: $0.id, ingredientName: $0.ingredientName, quantityType: $0.quantityType,
                                       numericAmount: $0.numericAmount, unit: $0.unit, textAmount: $0.textAmount, displayOrder: $0.displayOrder)
            }
            try RecipeStore.addRecipe(RecipeRecord(id: recipe.id, name: recipe.name, baselineServings: recipe.baselineServings,
                                                   referenceURL: recipe.referenceURL, notes: recipe.notes, ingredients: ingredients),
                                      in: connection)
        }
        for plan in document.weeklyPlans {
            try connection.execute("INSERT INTO weekly_plan (id, week_key) VALUES (?, ?)", binding: [plan.id, plan.weekKey])
        }
        for dish in document.plannedDishes {
            try connection.execute("""
                INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, ?, ?, ?)
                """, binding: [dish.id, dish.planID, dish.recipeID, String(dish.weekday), String(dish.servings), String(dish.displayOrder)])
        }
        for seasoning in document.seasoningDictionary {
            try connection.execute("INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, ?, ?)",
                                   binding: [seasoning.id, seasoning.seasoningName, seasoning.sourceType])
        }
    }

    private static func key(_ weekKey: String, _ itemKey: String) -> String {
        "\(weekKey.count):\(weekKey)\(itemKey)"
    }

    // 状態の照合に使う数量：数値数量は正規化済み10進文字列の完全一致（誤差を許容しない）、文字数量は文字列
    private static func quantity(of item: ShoppingListItemRecord) -> String? {
        item.quantityType == "numeric" ? item.numericQuantity : item.textQuantity
    }
}
