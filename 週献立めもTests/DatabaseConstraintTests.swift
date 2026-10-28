//
//  DatabaseConstraintTests.swift
//  週献立めも
//
//  DB-002〜DB-006：表の制約の単体テスト（第3段階）
//  test-design DB-002〜DB-006、technical-design 4.5「DBの制約とアプリの役割の分担」
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリに
//  DatabaseSchema.openDatabase で新しいデータベースを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  アプリの入力検証を通さず、SQLを直接実行する。拒否されたことは、SQLiteが返した拡張エラーコードで確かめる
//  （アプリ側の入力チェックの結果ではなく、SQLiteの制約が働いた結果であることを区別するため）。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// SQLiteの拡張エラーコード（Swiftに取り込まれないマクロのため、値を直接書く。SQLITE_CONSTRAINT = 19 に種類を足した値）
private let constraintCheck: Int32 = 275          // SQLITE_CONSTRAINT_CHECK
private let constraintNotNull: Int32 = 1299       // SQLITE_CONSTRAINT_NOTNULL
private let constraintUnique: Int32 = 2067        // SQLITE_CONSTRAINT_UNIQUE

final class DatabaseConstraintTests: XCTestCase {

    private var directory: URL?
    private var connection: SQLiteConnection?
    private var lastErrorMessage = ""

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseConstraintTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory
        connection = try DatabaseSchema.openDatabase(path: directory.appendingPathComponent("test.sqlite").path)
    }

    override func tearDownWithError() throws {
        if let connection {
            XCTAssertEqual(connection.close(), SQLITE_OK, "接続を閉じられる")
        }
        connection = nil
        // このテストが作ったディレクトリだけを削除する
        if let directory {
            try FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    // MARK: - 補助

    // 値を結び付けて1つのSQL文を実行し、結果のコードを返す（成功は SQLITE_OK、失敗は拡張エラーコード）。
    // 失敗したときのメッセージは lastErrorMessage に残す。値は String・Int・nil（NULL）を受け付ける
    private func run(_ sql: String, _ values: [Any?] = [], file: StaticString = #filePath, line: UInt = #line) throws -> Int32 {
        let handle = try XCTUnwrap(connection?.handle, file: file, line: line)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            XCTFail("SQL文を準備できない: \(String(cString: sqlite3_errmsg(handle)))", file: file, line: line)
            return sqlite3_extended_errcode(handle)
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let text as String: sqlite3_bind_text(statement, index, text, -1, sqliteTransient)
            case let number as Int: sqlite3_bind_int64(statement, index, Int64(number))
            case nil: sqlite3_bind_null(statement, index)
            default: XCTFail("結び付けられない値: \(String(describing: value))", file: file, line: line)
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            lastErrorMessage = String(cString: sqlite3_errmsg(handle))
            return sqlite3_extended_errcode(handle)
        }
        return SQLITE_OK
    }

    private func assertSaved(_ sql: String, _ values: [Any?], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try run(sql, values, file: file, line: line), SQLITE_OK, "保存できる \(message)", file: file, line: line)
    }

    private func assertRejected(_ sql: String, _ values: [Any?], code: Int32, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try run(sql, values, file: file, line: line), code, "制約違反で拒否される \(message)", file: file, line: line)
    }

    private func count(_ table: String) throws -> Int {
        let values = try XCTUnwrap(connection).queryStrings("SELECT count(*) FROM \(table)")
        return Int(try XCTUnwrap(values.first)) ?? -1
    }

    // すべての表の行数
    private func rowCounts() throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for table in DatabaseSchema.tableNames {
            counts[table] = try count(table)
        }
        return counts
    }

    private func newID() -> String { UUID().uuidString }

    private static let weekKey = "2026-10-26"

    private func insertRecipe(_ id: String) throws {
        try assertSaved("INSERT INTO recipe (id, name, baseline_servings) VALUES (?, '肉じゃが', 2)", [id])
    }

    private func insertWeeklyPlan(_ id: String, weekKey: String = weekKey) throws {
        try assertSaved("INSERT INTO weekly_plan (id, week_key) VALUES (?, ?)", [id, weekKey])
    }

    private func insertShoppingListWeek(_ weekKey: String = weekKey) throws {
        try assertSaved("INSERT INTO shopping_list_week (week_key) VALUES (?)", [weekKey])
    }

    // MARK: - DB-002 空白の条件

    // 空白の条件を付けた必須の文字列の列と、その列に値を入れて1行を保存するSQL
    private func requiredTextColumns() throws -> [(name: String, sql: String, values: (String) -> [Any?])] {
        let recipeID = newID()
        try insertRecipe(recipeID)
        try insertShoppingListWeek()
        return [
            ("recipe.name",
             "INSERT INTO recipe (id, name, baseline_servings) VALUES (?, ?, 2)",
             { [self.newID(), $0] }),
            ("recipe_ingredient.ingredient_name",
             "INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, display_order) VALUES (?, ?, ?, 'numeric', '1', '個', 0)",
             { [self.newID(), recipeID, $0] }),
            ("seasoning.seasoning_name",
             "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, ?, 'user')",
             { [self.newID(), $0] }),
            ("shopping_list_item.aggregation_name",
             "INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, text_quantity) VALUES (?, ?, ?, 'text', '少々')",
             { [Self.weekKey, self.newID(), $0] }),
        ]
    }

    func testDB002_TrimConditionOnRequiredTextColumns() throws {
        let fullWidthSpace = "\u{3000}"
        // 保存できる値：通常の文字列、途中の空白、前後のタブ・改行（アプリの除去の対象と同じく、この条件では拒否しない）
        let accepted = ["肉じゃが", "鶏 もも", "鶏\(fullWidthSpace)もも", "\t肉じゃが", "肉じゃが\t", "\n肉じゃが", "肉じゃが\n"]
        // 拒否される値：前後の半角スペース・全角空白、空白だけ、空の文字列
        let rejected = [" 肉じゃが", "肉じゃが ", "\(fullWidthSpace)肉じゃが", "肉じゃが\(fullWidthSpace)",
                        " ", "  ", fullWidthSpace, " \(fullWidthSpace) ", ""]

        let columns = try requiredTextColumns()
        for column in columns {
            let table = String(column.name.split(separator: ".")[0])
            let before = try count(table)
            for value in accepted {
                try assertSaved(column.sql, column.values(value), "\(column.name) = \(value.debugDescription)")
            }
            for value in rejected {
                try assertRejected(column.sql, column.values(value), code: constraintCheck, "\(column.name) = \(value.debugDescription)")
            }
            XCTAssertEqual(try count(table), before + accepted.count, "\(column.name)：保存できる値だけが行として残る")
        }

        // 保存された値は、SQLiteによって空白を除去されていない（制約は確かめるだけで、値を変えない）
        let names = try XCTUnwrap(connection).queryStrings("SELECT seasoning_name FROM seasoning ORDER BY rowid")
        XCTAssertEqual(names, accepted)
    }

    // MARK: - DB-003 数量の組み合わせ

    private typealias Quantity = (type: String?, amount: String?, unit: String?, text: String?, label: String)

    private static let validQuantities: [Quantity] = [
        ("numeric", "1.5", "g", nil, "numeric：数量と単位あり・文字数量なし"),
        ("text", nil, nil, "少々", "text：文字数量あり・数量と単位なし"),
    ]

    private static let invalidQuantities: [Quantity] = [
        ("numeric", "1", nil, nil, "numericで単位なし"),
        ("numeric", nil, "g", nil, "numericで数量なし"),
        ("numeric", "1", "g", "少々", "numericで文字数量あり"),
        ("numeric", "", "g", nil, "numericで数量が空の文字列"),
        ("numeric", "1", "", nil, "numericで単位が空の文字列"),
        ("text", "1", nil, "少々", "textで数量あり"),
        ("text", nil, "g", "少々", "textで単位あり"),
        ("text", nil, nil, nil, "textで文字数量なし"),
        ("text", nil, nil, "", "textで文字数量が空の文字列"),
        ("weight", "1", "g", nil, "種別が numeric・text 以外"),
    ]

    func testDB003_QuantityCombinationsInRecipeIngredient() throws {
        let recipeID = newID()
        try insertRecipe(recipeID)
        let sql = "INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order) VALUES (?, ?, 'じゃがいも', ?, ?, ?, ?, 0)"

        for quantity in Self.validQuantities {
            try assertSaved(sql, [newID(), recipeID, quantity.type, quantity.amount, quantity.unit, quantity.text], quantity.label)
        }
        for quantity in Self.invalidQuantities {
            try assertRejected(sql, [newID(), recipeID, quantity.type, quantity.amount, quantity.unit, quantity.text], code: constraintCheck, quantity.label)
        }
        XCTAssertEqual(try count("recipe_ingredient"), Self.validQuantities.count, "正しい組み合わせだけが行として残る")
    }

    func testDB003_QuantityCombinationsInShoppingListItem() throws {
        try insertShoppingListWeek()
        let sql = "INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, numeric_quantity, unit, text_quantity) VALUES (?, ?, 'じゃがいも', ?, ?, ?, ?)"

        for quantity in Self.validQuantities {
            try assertSaved(sql, [Self.weekKey, newID(), quantity.type, quantity.amount, quantity.unit, quantity.text], quantity.label)
        }
        for quantity in Self.invalidQuantities {
            try assertRejected(sql, [Self.weekKey, newID(), quantity.type, quantity.amount, quantity.unit, quantity.text], code: constraintCheck, quantity.label)
        }
        XCTAssertEqual(try count("shopping_list_item"), Self.validQuantities.count, "正しい組み合わせだけが行として残る")
    }

    // MARK: - DB-004 範囲・形式・主キー

    func testDB004_ServingsAndWeekdayRanges() throws {
        let planID = newID()
        let recipeID = newID()
        try insertWeeklyPlan(planID)
        try insertRecipe(recipeID)

        let recipeSQL = "INSERT INTO recipe (id, name, baseline_servings) VALUES (?, 'カレー', ?)"
        let dishSQL = "INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, ?, ?, 0)"
        for (servings, isValid) in [(0, false), (1, true), (99, true), (100, false)] {
            let recipeValues: [Any?] = [newID(), servings]
            let dishValues: [Any?] = [newID(), planID, recipeID, 1, servings]
            if isValid {
                try assertSaved(recipeSQL, recipeValues, "baseline_servings = \(servings)")
                try assertSaved(dishSQL, dishValues, "servings = \(servings)")
            } else {
                try assertRejected(recipeSQL, recipeValues, code: constraintCheck, "baseline_servings = \(servings)")
                try assertRejected(dishSQL, dishValues, code: constraintCheck, "servings = \(servings)")
            }
        }
        for (weekday, isValid) in [(0, false), (1, true), (7, true), (8, false)] {
            let values: [Any?] = [newID(), planID, recipeID, weekday, 2]
            if isValid {
                try assertSaved(dishSQL, values, "weekday = \(weekday)")
            } else {
                try assertRejected(dishSQL, values, code: constraintCheck, "weekday = \(weekday)")
            }
        }
        XCTAssertEqual(try count("recipe"), 3, "準備の1行と、範囲内の2行だけが残る")
        XCTAssertEqual(try count("planned_dish"), 4, "人数の範囲内の2行と、曜日の範囲内の2行だけが残る")
    }

    func testDB004_IDLength() throws {
        let recipeID = newID()
        let planID = newID()
        try insertRecipe(recipeID)
        try insertWeeklyPlan(planID)

        let tables: [(name: String, sql: String, values: (String) -> [Any?])] = [
            ("recipe", "INSERT INTO recipe (id, name, baseline_servings) VALUES (?, 'カレー', 2)", { [$0] }),
            ("recipe_ingredient", "INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, text_amount, display_order) VALUES (?, ?, '塩', 'text', '少々', 0)", { [$0, recipeID] }),
            ("weekly_plan", "INSERT INTO weekly_plan (id, week_key) VALUES (?, '2026-11-02')", { [$0] }),
            ("planned_dish", "INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, 1, 2, 0)", { [$0, planID, recipeID] }),
            ("seasoning", "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, '塩', 'user')", { [$0] }),
        ]
        let uuid = newID()
        let wrongLengths = ["", String(uuid.dropLast()), uuid + "0"]   // 長さ0・35・37
        for table in tables {
            let before = try count(table.name)
            for id in wrongLengths {
                try assertRejected(table.sql, table.values(id), code: constraintCheck, "\(table.name).id の長さ = \(id.count)")
            }
            XCTAssertEqual(try count(table.name), before, "\(table.name)：行が増えない")
            try assertSaved(table.sql, table.values(newID()), "\(table.name).id の長さ = 36")
        }
    }

    func testDB004_WeekKeyFormat() throws {
        let tables: [(name: String, sql: String, values: (String) -> [Any?])] = [
            ("weekly_plan", "INSERT INTO weekly_plan (id, week_key) VALUES (?, ?)", { [self.newID(), $0] }),
            ("shopping_list_week", "INSERT INTO shopping_list_week (week_key) VALUES (?)", { [$0] }),
        ]
        let wrongFormats = ["2026-1-26", "2026-10-6", "2026/10/26", "20261026", "2026-10-26 ", " 2026-10-26",
                            "2026-10-26T00:00", "２０２６-10-26", "abcd-ef-gh", ""]
        // yyyy-MM-dd の文字の並びであれば、実在しない日付や月曜日でない日付もDBでは拒否しない（アプリ側の検証の役割）
        let acceptedByDatabase = ["2026-10-26", "2026-10-27", "2026-13-45"]

        for table in tables {
            for weekKey in wrongFormats {
                try assertRejected(table.sql, table.values(weekKey), code: constraintCheck, "\(table.name).week_key = \(weekKey.debugDescription)")
            }
            for weekKey in acceptedByDatabase {
                try assertSaved(table.sql, table.values(weekKey), "\(table.name).week_key = \(weekKey)")
            }
            XCTAssertEqual(try count(table.name), acceptedByDatabase.count, "\(table.name)：文字の並びが正しい行だけが残る")
        }
    }

    func testDB004_NullPrimaryKeyIsRejected() throws {
        let recipeID = newID()
        let planID = newID()
        try insertRecipe(recipeID)
        try insertWeeklyPlan(planID)
        try insertShoppingListWeek()
        let itemKey = newID()
        try assertSaved("INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, text_quantity) VALUES (?, ?, '塩', 'text', '少々')",
                        [Self.weekKey, itemKey])
        let before = try rowCounts()

        let cases: [(label: String, sql: String, values: [Any?])] = [
            ("recipe.id", "INSERT INTO recipe (id, name, baseline_servings) VALUES (?, 'カレー', 2)", [nil]),
            ("recipe_ingredient.id", "INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, text_amount, display_order) VALUES (?, ?, '塩', 'text', '少々', 0)", [nil, recipeID]),
            ("weekly_plan.id", "INSERT INTO weekly_plan (id, week_key) VALUES (?, '2026-11-02')", [nil]),
            ("planned_dish.id", "INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, 1, 2, 0)", [nil, planID, recipeID]),
            ("seasoning.id", "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, '塩', 'user')", [nil]),
            ("shopping_list_week.week_key", "INSERT INTO shopping_list_week (week_key) VALUES (?)", [nil]),
            ("shopping_list_item.week_key", "INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, text_quantity) VALUES (?, ?, '塩', 'text', '少々')", [nil, newID()]),
            ("shopping_list_item.item_key", "INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, text_quantity) VALUES (?, ?, '塩', 'text', '少々')", [Self.weekKey, nil]),
            ("shopping_list_item_state.week_key", "INSERT INTO shopping_list_item_state (week_key, item_key) VALUES (?, ?)", [nil, itemKey]),
            ("shopping_list_item_state.item_key", "INSERT INTO shopping_list_item_state (week_key, item_key) VALUES (?, ?)", [Self.weekKey, nil]),
            ("meta.key", "INSERT INTO meta (key, value) VALUES (?, 1)", [nil]),
        ]
        for item in cases {
            try assertRejected(item.sql, item.values, code: constraintNotNull, item.label)
        }
        XCTAssertEqual(try rowCounts(), before, "どの表にも行が増えない")
    }

    // MARK: - DB-005 一意制約

    func testDB005_DuplicateWeekKeyIsRejected() throws {
        let existingID = newID()
        try insertWeeklyPlan(existingID)

        try assertRejected("INSERT INTO weekly_plan (id, week_key) VALUES (?, ?)", [newID(), Self.weekKey], code: constraintUnique, "同じ week_key")
        XCTAssertEqual(try XCTUnwrap(connection).queryStrings("SELECT id || '|' || week_key FROM weekly_plan"),
                       ["\(existingID)|\(Self.weekKey)"], "既存の行が変わらない")
    }

    func testDB005_DuplicateSeasoningNameIsRejected() throws {
        let existingID = newID()
        try assertSaved("INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, '塩', 'initial')", [existingID])

        try assertRejected("INSERT INTO seasoning (id, seasoning_name, source_type) VALUES (?, '塩', 'user')", [newID()], code: constraintUnique, "同じ seasoning_name")
        XCTAssertEqual(try XCTUnwrap(connection).queryStrings("SELECT id || '|' || seasoning_name || '|' || source_type FROM seasoning"),
                       ["\(existingID)|塩|initial"], "既存の行が変わらない")
    }

    // MARK: - DB-006 削除の制限

    func testDB006_DeletingReferencedRowsIsRestricted() throws {
        // 材料が残っているレシピ
        let recipeWithIngredient = newID()
        let ingredientID = newID()
        try insertRecipe(recipeWithIngredient)
        try assertSaved("INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, text_amount, display_order) VALUES (?, ?, '塩', 'text', '少々', 0)",
                        [ingredientID, recipeWithIngredient])
        // 献立の料理が残っているレシピと、料理が残っているWeeklyPlan
        let recipeWithDish = newID()
        let planID = newID()
        let dishID = newID()
        try insertRecipe(recipeWithDish)
        try insertWeeklyPlan(planID)
        try assertSaved("INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES (?, ?, ?, 1, 2, 0)",
                        [dishID, planID, recipeWithDish])
        // 状態が残っている買い物リストの項目
        let itemKey = newID()
        try insertShoppingListWeek()
        try assertSaved("INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, text_quantity) VALUES (?, ?, '塩', 'text', '少々')",
                        [Self.weekKey, itemKey])
        try assertSaved("INSERT INTO shopping_list_item_state (week_key, item_key, purchased) VALUES (?, ?, 1)", [Self.weekKey, itemKey])

        let before = try rowCounts()
        let restricted: [(label: String, sql: String, values: [Any?])] = [
            ("材料が残っているレシピ", "DELETE FROM recipe WHERE id = ?", [recipeWithIngredient]),
            ("献立の料理が残っているレシピ", "DELETE FROM recipe WHERE id = ?", [recipeWithDish]),
            ("料理が残っているWeeklyPlan", "DELETE FROM weekly_plan WHERE id = ?", [planID]),
            ("状態が残っている買い物リストの項目", "DELETE FROM shopping_list_item WHERE week_key = ? AND item_key = ?", [Self.weekKey, itemKey]),
        ]
        // 外部キーのエラーであることは、基本のコードとメッセージで確かめる。
        // ON DELETE RESTRICT による拒否の拡張コードは SQLITE_CONSTRAINT_FOREIGNKEY（787）ではなく
        // SQLITE_CONSTRAINT_TRIGGER（1811）になることを観測したため、拡張コードは記録だけにする（合否の条件にしない）
        for item in restricted {
            let code = try run(item.sql, item.values)
            XCTAssertEqual(code & 0xFF, SQLITE_CONSTRAINT, "\(item.label)：制約違反で拒否される")
            XCTAssertEqual(lastErrorMessage, "FOREIGN KEY constraint failed", "\(item.label)：外部キーのエラーになる")
            print("DB-006：\(item.label)の削除 = 拡張コード \(code)、\(lastErrorMessage)")
            XCTAssertEqual(try rowCounts(), before, "\(item.label)：何も削除されない")
        }

        // 参照している行を先に削除すれば、同じ削除ができる（拒否の原因が外部キーであることの確認）
        try assertSaved("DELETE FROM recipe_ingredient WHERE id = ?", [ingredientID])
        try assertSaved("DELETE FROM recipe WHERE id = ?", [recipeWithIngredient])
        try assertSaved("DELETE FROM planned_dish WHERE id = ?", [dishID])
        try assertSaved("DELETE FROM recipe WHERE id = ?", [recipeWithDish])
        try assertSaved("DELETE FROM weekly_plan WHERE id = ?", [planID])
        try assertSaved("DELETE FROM shopping_list_item_state WHERE week_key = ? AND item_key = ?", [Self.weekKey, itemKey])
        try assertSaved("DELETE FROM shopping_list_item WHERE week_key = ? AND item_key = ?", [Self.weekKey, itemKey])
        XCTAssertEqual(try count("recipe") + count("recipe_ingredient") + count("planned_dish") + count("weekly_plan")
                       + count("shopping_list_item") + count("shopping_list_item_state"), 0)
    }
}
