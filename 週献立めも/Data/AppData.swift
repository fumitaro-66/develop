//
//  AppData.swift
//  週献立めも
//
//  画面の状態のもとになる、保存先の全データの読み込み（technical-design 4.6「画面の状態」）
//  起動時の読み込みと、保存のあとの読み直し（Database.save(changes:reload:) の reload）の両方で使う。
//  保存値は検証も補正もしない（数量の検証は、計算・表示・編集の側で行う。data-design 3.1）。
//

import Foundation

// 献立の料理
struct PlannedDishRecord: Equatable {
    let id: String
    let recipeID: String
    let weekday: Int         // 月曜日=1〜日曜日=7
    let servings: Int
    let displayOrder: Int
}

// 週の献立。料理は曜日、表示順、IDの順
struct WeeklyPlanRecord: Equatable {
    let id: String
    let weekKey: String
    let dishes: [PlannedDishRecord]
}

struct SeasoningRecord: Equatable {
    let id: String
    let name: String
    let sourceType: String   // "initial" または "user"
}

// 買い物リストの項目と、ユーザー操作の状態
struct ShoppingListEntry: Equatable {
    let item: ShoppingListItemRecord
    let manuallyRemoved: Bool
    let purchased: Bool
}

// 1つの週の買い物リスト。項目は保存の順（rowid の順。再計算の結果の並び）
struct ShoppingListWeekData: Equatable {
    let weekKey: String
    let needsRecalculation: Bool
    let entries: [ShoppingListEntry]
}

struct AppData: Equatable {
    var recipes: [RecipeRecord] = []          // 並び順は保証しない（画面の並べ替えは AppModel.sorted）
    var plans: [WeeklyPlanRecord] = []
    var seasonings: [SeasoningRecord] = []    // 調味料名の順
    var shoppingLists: [ShoppingListWeekData] = []

    func recipe(id: String) -> RecipeRecord? {
        recipes.first { $0.id == id }
    }

    func plan(weekKey: String) -> WeeklyPlanRecord? {
        plans.first { $0.weekKey == weekKey }
    }

    func shoppingList(weekKey: String) -> ShoppingListWeekData? {
        shoppingLists.first { $0.weekKey == weekKey }
    }

    // 再計算が必要な週（週の順）
    var weeksNeedingRecalculation: [String] {
        shoppingLists.filter(\.needsRecalculation).map(\.weekKey).sorted()
    }
}

enum AppDataError: Error, Equatable {
    case unreadableInteger(column: String, value: String?)   // 整数の列を Int に変えられない（DBの制約があるため通常は起こらない）
}

enum AppDataStore {

    // 全データを読む。読み込みの入り口（Database.read）と保存のあとの読み直しの両方から呼ぶ
    static func load(in connection: SQLiteConnection) throws -> AppData {
        AppData(recipes: try RecipeStore.loadRecipes(in: connection),
                plans: try loadPlans(in: connection),
                seasonings: try loadSeasonings(in: connection),
                shoppingLists: try loadShoppingLists(in: connection))
    }

    static func loadPlans(in connection: SQLiteConnection) throws -> [WeeklyPlanRecord] {
        let plans = try connection.queryRows("SELECT id, week_key FROM weekly_plan ORDER BY week_key")
        var dishesByPlan: [String: [PlannedDishRecord]] = [:]
        for row in try connection.queryRows("""
            SELECT plan_id, id, recipe_id, weekday, servings, display_order FROM planned_dish
            ORDER BY plan_id, weekday, display_order, id
            """) {
            dishesByPlan[row[0] ?? "", default: []].append(
                PlannedDishRecord(id: row[1] ?? "", recipeID: row[2] ?? "",
                                  weekday: try integer(row[3], column: "weekday"),
                                  servings: try integer(row[4], column: "servings"),
                                  displayOrder: try integer(row[5], column: "display_order")))
        }
        return plans.map { row in
            WeeklyPlanRecord(id: row[0] ?? "", weekKey: row[1] ?? "", dishes: dishesByPlan[row[0] ?? ""] ?? [])
        }
    }

    static func loadSeasonings(in connection: SQLiteConnection) throws -> [SeasoningRecord] {
        try connection.queryRows("SELECT id, seasoning_name, source_type FROM seasoning ORDER BY seasoning_name, id").map {
            SeasoningRecord(id: $0[0] ?? "", name: $0[1] ?? "", sourceType: $0[2] ?? "")
        }
    }

    static func loadShoppingLists(in connection: SQLiteConnection) throws -> [ShoppingListWeekData] {
        let weeks = try connection.queryRows("SELECT week_key, needs_recalculation FROM shopping_list_week ORDER BY week_key")
        var entriesByWeek: [String: [ShoppingListEntry]] = [:]
        for row in try connection.queryRows("""
            SELECT item.week_key, item.item_key, item.aggregation_name, item.quantity_type, item.numeric_quantity, item.unit,
                   item.text_quantity, state.manually_removed, state.purchased
            FROM shopping_list_item AS item
            LEFT JOIN shopping_list_item_state AS state ON state.week_key = item.week_key AND state.item_key = item.item_key
            ORDER BY item.week_key, item.rowid
            """) {
            let item = ShoppingListItemRecord(itemKey: row[1] ?? "", aggregationName: row[2] ?? "", quantityType: row[3] ?? "",
                                              numericQuantity: row[4], unit: row[5], textQuantity: row[6])
            // 状態のない項目は保存の手順で作らない（data-design 5章）。万一ない場合は既定の状態として扱う
            entriesByWeek[row[0] ?? "", default: []].append(
                ShoppingListEntry(item: item, manuallyRemoved: row[7] == "1", purchased: row[8] == "1"))
        }
        return weeks.map { row in
            ShoppingListWeekData(weekKey: row[0] ?? "", needsRecalculation: row[1] == "1", entries: entriesByWeek[row[0] ?? ""] ?? [])
        }
    }

    private static func integer(_ value: String?, column: String) throws -> Int {
        guard let value, let number = Int(value) else { throw AppDataError.unreadableInteger(column: column, value: value) }
        return number
    }
}
