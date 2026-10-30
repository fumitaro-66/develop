//
//  DatabaseRecipeSaveTests.swift
//  週献立めも
//
//  DB-012：レシピの登録・更新・読み込みの単体テスト（データ層）
//  test-design DB-012-1〜DB-012-7、data-design 5章「削除・トランザクション」
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  検証済みの値を直接渡す（DB-012-7だけは不正な値をSQLで直接保存する）。献立はSQLで直接入れる。
//  失敗は本物のSQLiteの動作（テスト用の一時的なデータベースだけに作る RAISE(ABORT) のトリガー）と、データ層の固有のエラーで起こす。注入は使わない。
//  保存先の状態は、Database が使う接続とは別に開いた確認用の接続で読む。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class DatabaseRecipeSaveTests: XCTestCase {

    private var directory: URL?
    private var database: Database?

    // 準備するデータ
    // R1：材料X（数値数量）・Y（文字数量）。週A（買い物リストの週の行あり、0）と週B（行なし）の献立で使う
    // R2：週C（行あり、0）の献立で使う（R1の更新の影響を受けないことの確認用）
    private static let r1 = "00000000-0000-0000-0000-0000000000a1"
    private static let r2 = "00000000-0000-0000-0000-0000000000a2"
    private static let x = "00000000-0000-0000-0000-0000000000b1"
    private static let y = "00000000-0000-0000-0000-0000000000b2"
    private static let z = "00000000-0000-0000-0000-0000000000b9"
    private static let weekA = "2026-10-26"
    private static let weekB = "2026-11-02"
    private static let weekC = "2026-11-09"

    private static let setUpSQL: String = {
        func id(_ n: Int) -> String { String(format: "00000000-0000-0000-0000-%012d", n) }
        return """
            INSERT INTO recipe (id, name, baseline_servings, reference_url, notes) VALUES
              ('\(r1)', '肉じゃが', 2, NULL, 'メモ'), ('\(r2)', 'カレー', 4, 'https://example.com/curry', NULL);
            INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order) VALUES
              ('\(x)', '\(r1)', 'じゃがいも', 'numeric', '3', '個', NULL, 0),
              ('\(y)', '\(r1)', 'しょうゆ', 'text', NULL, NULL, '少々', 1),
              ('\(id(13))', '\(r2)', '玉ねぎ', 'numeric', '1', '個', NULL, 0);
            INSERT INTO weekly_plan (id, week_key) VALUES ('\(id(1))', '\(weekA)'), ('\(id(2))', '\(weekB)'), ('\(id(3))', '\(weekC)');
            INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES
              ('\(id(21))', '\(id(1))', '\(r1)', 1, 2, 0),
              ('\(id(22))', '\(id(2))', '\(r1)', 3, 4, 0),
              ('\(id(23))', '\(id(3))', '\(r2)', 1, 2, 0);
            INSERT INTO shopping_list_week (week_key, needs_recalculation) VALUES ('\(weekA)', 0), ('\(weekC)', 0);
            """
    }()

    // 準備したR1と同じ内容の値（更新のテストは、ここから変える）
    private static let ingredientX = RecipeIngredientRecord(id: x, ingredientName: "じゃがいも", quantityType: "numeric",
                                                            numericAmount: "3", unit: "個", textAmount: nil, displayOrder: 0)
    private static let ingredientY = RecipeIngredientRecord(id: y, ingredientName: "しょうゆ", quantityType: "text",
                                                            numericAmount: nil, unit: nil, textAmount: "少々", displayOrder: 1)
    private static let storedR1 = RecipeRecord(id: r1, name: "肉じゃが", baselineServings: 2, referenceURL: nil, notes: "メモ",
                                               ingredients: [ingredientX, ingredientY])

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseRecipeSaveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory
    }

    override func tearDownWithError() throws {
        database = nil
        // このテストが作ったディレクトリだけを削除する
        if let directory {
            try FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    // MARK: - 補助

    private func databasePath() throws -> String {
        try XCTUnwrap(directory).appendingPathComponent("test.sqlite").path
    }

    // データベースを作り、準備するデータと、必要なら追加のSQL（テスト用のトリガーなど）を入れて閉じてから、Database で開く
    private func makeDatabase(extraSQL: String? = nil) throws -> Database {
        let connection = try DatabaseSchema.openDatabase(path: databasePath())
        try connection.execute(Self.setUpSQL)
        if let extraSQL { try connection.execute(extraSQL) }
        XCTAssertEqual(connection.close(), SQLITE_OK)
        let database = try Database(path: databasePath())
        self.database = database
        return database
    }

    // 確認用の別の接続で、保存先の状態を読む（NULL は nil のまま比べる）
    private struct Stored: Equatable {
        let recipes: [[String?]]        // id, name, baseline_servings, reference_url, notes, created_at, updated_at
        let ingredients: [[String?]]    // id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order
        let dishes: [[String?]]         // id, plan_id, recipe_id
        let shoppingWeeks: [[String?]]  // week_key, needs_recalculation
        let revision: String
    }

    private func stored() throws -> Stored {
        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        return Stored(
            recipes: try connection.queryRows("SELECT id, name, baseline_servings, reference_url, notes, created_at, updated_at FROM recipe ORDER BY id"),
            ingredients: try connection.queryRows("""
                SELECT id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order FROM recipe_ingredient ORDER BY id
                """),
            dishes: try connection.queryRows("SELECT id, plan_id, recipe_id FROM planned_dish ORDER BY id"),
            shoppingWeeks: try connection.queryRows("SELECT week_key, needs_recalculation FROM shopping_list_week ORDER BY week_key"),
            revision: try XCTUnwrap(connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'").first))
    }

    // RecipeStore が投げたエラーと返した週を受け止めて記録する（エラーは同じものを投げ直す）
    private final class Captured {
        var error: Error?
        var weekKeys: [String]?
    }

    private static func updating(_ recipe: RecipeRecord, capturing captured: Captured) -> (SQLiteConnection) throws -> Void {
        { connection in
            do {
                captured.weekKeys = try RecipeStore.updateRecipe(recipe, in: connection)
            } catch {
                captured.error = error
                throw error
            }
        }
    }

    private static func loaded(_ result: SaveResult<[RecipeRecord]>, file: StaticString = #filePath, line: UInt = #line) -> [RecipeRecord] {
        guard case let .loaded(recipes) = result.reload else {
            XCTFail("読み直しが成功する: \(result.reload)", file: file, line: line)
            return []
        }
        return recipes
    }

    // MARK: - DB-012-1 登録

    func testDB012_1_AddingRecipeStoresGivenValues() async throws {
        let database = try makeDatabase()
        let before = try stored()
        let recipe = RecipeRecord(id: "00000000-0000-0000-0000-0000000000a3", name: "豚汁", baselineServings: 3,
                                  referenceURL: "https://example.com/tonjiru", notes: nil, ingredients: [
            RecipeIngredientRecord(id: "00000000-0000-0000-0000-0000000000c1", ingredientName: "豚肉", quantityType: "numeric",
                                   numericAmount: "150", unit: "g", textAmount: nil, displayOrder: 0),
            RecipeIngredientRecord(id: "00000000-0000-0000-0000-0000000000c2", ingredientName: "みそ", quantityType: "text",
                                   numericAmount: nil, unit: nil, textAmount: "適量", displayOrder: 1),
        ])

        let result = await database.save(changes: { try RecipeStore.addRecipe(recipe, in: $0) }, reload: RecipeStore.loadRecipes)

        XCTAssertEqual(result.outcome, .committed)
        XCTAssertNil(result.writeStopReason)
        let after = try stored()
        XCTAssertEqual(after.recipes.first { $0[0] == recipe.id },
                       [recipe.id, "豚汁", "3", "https://example.com/tonjiru", nil, nil, nil], "notes・created_at・updated_at は NULL")
        XCTAssertEqual(after.ingredients.filter { $0[1] == recipe.id }, [
            ["00000000-0000-0000-0000-0000000000c1", recipe.id, "豚肉", "numeric", "150", "g", nil, "0"],
            ["00000000-0000-0000-0000-0000000000c2", recipe.id, "みそ", "text", nil, nil, "適量", "1"],
        ], "渡されたID・display_order・値で保存され、使わない列は NULL")
        XCTAssertEqual(after.shoppingWeeks, before.shoppingWeeks, "shopping_list_week は変わらない")
        XCTAssertEqual(after.revision, "1")
        XCTAssertEqual(Self.loaded(result).first { $0.id == recipe.id }, recipe, "読み込むと、保存した値がそのまま返る")
    }

    // MARK: - DB-012-2 材料0件と同じ名前

    func testDB012_2_AddingRecipeWithoutIngredientsAndWithSameName() async throws {
        let database = try makeDatabase()
        let empty = RecipeRecord(id: "00000000-0000-0000-0000-0000000000a4", name: "白ごはん", baselineServings: 1,
                                 referenceURL: nil, notes: nil, ingredients: [])
        let sameName = RecipeRecord(id: "00000000-0000-0000-0000-0000000000a5", name: "肉じゃが", baselineServings: 4,
                                    referenceURL: nil, notes: nil, ingredients: [])

        let result = await database.save(changes: { connection in
            try RecipeStore.addRecipe(empty, in: connection)
            try RecipeStore.addRecipe(sameName, in: connection)
        }, reload: RecipeStore.loadRecipes)

        XCTAssertEqual(result.outcome, .committed)
        let recipes = Self.loaded(result)
        XCTAssertEqual(recipes.filter { $0.name == "肉じゃが" }.map(\.id), [Self.r1, sameName.id], "同じ名前のレシピが別々に保存される")
        XCTAssertEqual(recipes.first { $0.id == empty.id }, empty, "材料0件のレシピが、材料のない状態で読み込める")
        XCTAssertEqual(try stored().ingredients.filter { $0[1] == empty.id || $0[1] == sameName.id }, [])
    }

    // MARK: - DB-012-3 更新と材料のIDの維持

    func testDB012_3_UpdatingRecipeKeepsIngredientIDsAndMarksWeeks() async throws {
        let database = try makeDatabase()
        let before = try stored()
        let captured = Captured()
        // Xの数値数量を変え（並びを1へ）、Yを渡さず、Z（新しいID）を並びの0に加え、レシピ名も変える
        let updated = RecipeRecord(id: Self.r1, name: "新・肉じゃが", baselineServings: 2, referenceURL: nil, notes: "メモ", ingredients: [
            RecipeIngredientRecord(id: Self.z, ingredientName: "にんじん", quantityType: "numeric", numericAmount: "1", unit: "本", textAmount: nil, displayOrder: 0),
            RecipeIngredientRecord(id: Self.x, ingredientName: "じゃがいも", quantityType: "numeric", numericAmount: "5", unit: "個", textAmount: nil, displayOrder: 1),
        ])

        let result = await database.save(changes: Self.updating(updated, capturing: captured), reload: RecipeStore.loadRecipes)

        XCTAssertNil(captured.error)
        XCTAssertEqual(result.outcome, .committed)
        let after = try stored()
        XCTAssertEqual(after.ingredients.filter { $0[1] == Self.r1 }, [
            [Self.x, Self.r1, "じゃがいも", "numeric", "5", "個", nil, "1"],
            [Self.z, Self.r1, "にんじん", "numeric", "1", "本", nil, "0"],
        ], "Xは元のIDのまま新しい値になり、Yは残らず、Zは渡されたIDで作られる")
        XCTAssertEqual(after.recipes.first { $0[0] == Self.r1 }, [Self.r1, "新・肉じゃが", "2", nil, "メモ", nil, nil])
        XCTAssertEqual(after.dishes, before.dishes, "料理はR1を参照したまま残る")
        XCTAssertEqual(Self.loaded(result).first { $0.id == Self.r1 }, updated, "読み込むと更新後の内容が返る（材料は display_order の順）")
        XCTAssertEqual(after.shoppingWeeks, [[Self.weekA, "1"], [Self.weekC, "0"]], "週Aだけ印が立ち、週Bには行が作られず、週Cは変わらない")
        XCTAssertEqual(captured.weekKeys, [Self.weekA, Self.weekB], "R1を使っている週を返す（deleteRecipe と同じ意味）")
        XCTAssertEqual(after.revision, "1")
    }

    // MARK: - DB-012-4 再計算の印の判定（それぞれ独立したテスト）

    private func assertMark(after change: (RecipeRecord) -> RecipeRecord, expected: String,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let database = try makeDatabase()
        XCTAssertEqual(try stored().shoppingWeeks.first, [Self.weekA, "0"], "週Aの印が0から始まる", file: file, line: line)
        let updated = change(Self.storedR1)
        XCTAssertNotEqual(updated, Self.storedR1, "準備した値から変えている", file: file, line: line)

        let result = await database.save(changes: { try RecipeStore.updateRecipe(updated, in: $0) }, reload: RecipeStore.loadRecipes)

        XCTAssertEqual(result.outcome, .committed, file: file, line: line)
        let after = try stored()
        XCTAssertEqual(after.shoppingWeeks, [[Self.weekA, expected], [Self.weekC, "0"]], "週Aの印、週Bに行がないこと、週C", file: file, line: line)
        XCTAssertEqual(Self.loaded(result).first { $0.id == Self.r1 }, updated, file: file, line: line)
    }

    private static func withIngredients(_ recipe: RecipeRecord, _ ingredients: [RecipeIngredientRecord]) -> RecipeRecord {
        RecipeRecord(id: recipe.id, name: recipe.name, baselineServings: recipe.baselineServings,
                     referenceURL: recipe.referenceURL, notes: recipe.notes, ingredients: ingredients)
    }

    private static func ingredient(_ base: RecipeIngredientRecord, name: String? = nil, quantityType: String? = nil,
                                   numericAmount: String?? = .none, unit: String?? = .none, textAmount: String?? = .none,
                                   displayOrder: Int? = nil) -> RecipeIngredientRecord {
        RecipeIngredientRecord(id: base.id, ingredientName: name ?? base.ingredientName, quantityType: quantityType ?? base.quantityType,
                               numericAmount: numericAmount ?? base.numericAmount, unit: unit ?? base.unit,
                               textAmount: textAmount ?? base.textAmount, displayOrder: displayOrder ?? base.displayOrder)
    }

    func testDB012_4i_ChangingOnlyNameNotesAndURLDoesNotMark() async throws {
        try await assertMark(after: { r in
            RecipeRecord(id: r.id, name: "肉じゃが（甘め）", baselineServings: r.baselineServings,
                         referenceURL: "https://example.com/nikujaga", notes: "砂糖を多めに", ingredients: r.ingredients)
        }, expected: "0")
    }

    func testDB012_4ii_ChangingBaselineServingsMarks() async throws {
        try await assertMark(after: { r in
            RecipeRecord(id: r.id, name: r.name, baselineServings: 3, referenceURL: r.referenceURL, notes: r.notes, ingredients: r.ingredients)
        }, expected: "1")
    }

    func testDB012_4iii_ChangingIngredientNameMarks() async throws {
        try await assertMark(after: { Self.withIngredients($0, [Self.ingredient(Self.ingredientX, name: "男爵いも"), Self.ingredientY]) }, expected: "1")
    }

    func testDB012_4iv_ChangingQuantityTypeMarks() async throws {
        try await assertMark(after: {
            Self.withIngredients($0, [Self.ingredientX,
                                      Self.ingredient(Self.ingredientY, quantityType: "numeric", numericAmount: "1", unit: "本", textAmount: .some(nil))])
        }, expected: "1")
    }

    func testDB012_4v_ChangingNumericAmountMarks() async throws {
        try await assertMark(after: { Self.withIngredients($0, [Self.ingredient(Self.ingredientX, numericAmount: "4"), Self.ingredientY]) }, expected: "1")
    }

    func testDB012_4vi_ChangingUnitMarks() async throws {
        try await assertMark(after: { Self.withIngredients($0, [Self.ingredient(Self.ingredientX, unit: "g"), Self.ingredientY]) }, expected: "1")
    }

    func testDB012_4vii_ChangingTextAmountMarks() async throws {
        try await assertMark(after: { Self.withIngredients($0, [Self.ingredientX, Self.ingredient(Self.ingredientY, textAmount: "適量")]) }, expected: "1")
    }

    func testDB012_4viii_ChangingOnlyDisplayOrderMarks() async throws {
        try await assertMark(after: {
            Self.withIngredients($0, [Self.ingredient(Self.ingredientY, displayOrder: 0), Self.ingredient(Self.ingredientX, displayOrder: 1)])
        }, expected: "1")
    }

    // MARK: - DB-012-5 存在しないレシピの更新

    func testDB012_5_UpdatingMissingRecipeIsRejectedWithoutChanges() async throws {
        let database = try makeDatabase()
        let before = try stored()
        let captured = Captured()
        let missing = RecipeRecord(id: "00000000-0000-0000-0000-0000000000ff", name: "ない", baselineServings: 2,
                                   referenceURL: nil, notes: nil, ingredients: [])

        let result = await database.save(changes: Self.updating(missing, capturing: captured), reload: RecipeStore.loadRecipes)

        XCTAssertEqual(captured.error as? RecipeStoreError, .recipeNotFound(id: missing.id), "データ層の固有のエラーになる")
        XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .changes, code: nil)))
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "データ、needs_recalculation、revision は変わらない")
    }

    // MARK: - DB-012-6 更新の途中の失敗

    func testDB012_6_FailureAfterMarkingUpdatingAndDeletingRollsBackEverything() async throws {
        // 週Aの印が1、R1の基準人数が更新後の値（4）、R1の材料が0件、の3つがそろったときだけ、材料の挿入で失敗するトリガー
        let message = "DB-012-6: 材料の挿入で失敗"
        let database = try makeDatabase(extraSQL: """
            CREATE TRIGGER test_fail_ingredient BEFORE INSERT ON recipe_ingredient
            WHEN (SELECT needs_recalculation FROM shopping_list_week WHERE week_key = '\(Self.weekA)') = 1
              AND (SELECT baseline_servings FROM recipe WHERE id = '\(Self.r1)') = 4
              AND (SELECT count(*) FROM recipe_ingredient WHERE recipe_id = '\(Self.r1)') = 0
            BEGIN SELECT RAISE(ABORT, '\(message)'); END
            """)
        let before = try stored()
        let captured = Captured()
        let updated = RecipeRecord(id: Self.r1, name: "肉じゃが", baselineServings: 4, referenceURL: nil, notes: "メモ",
                                   ingredients: [Self.ingredient(Self.ingredientX, numericAmount: "6"), Self.ingredientY])

        let result = await database.save(changes: Self.updating(updated, capturing: captured), reload: RecipeStore.loadRecipes)

        print("\(message)：受け止めたエラー = \(String(describing: captured.error))、保存の結果 = \(result.outcome)")
        guard case let .statementFailed(_, errorMessage)? = captured.error as? SQLiteConnectionError else {
            return XCTFail("SQLiteのエラーを受け止める: \(String(describing: captured.error))")
        }
        XCTAssertEqual(errorMessage, message, "トリガーの固有のメッセージと一致する（印の更新、レシピの行の更新、材料の削除のあとに失敗した）")
        guard case .notCommitted(.rolledBack(stage: .changes, _)) = result.outcome else {
            return XCTFail("Database の取り消し（⑤）で「確定していない」と判定される: \(result.outcome)")
        }
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "レシピの行、材料（IDを含む）、週Aの needs_recalculation、revision がすべて更新の前のまま")
    }

    // MARK: - DB-012-7 読み込み

    func testDB012_7_LoadingReturnsStoredValuesAsIsInDisplayOrderThenID() throws {
        let r6 = "00000000-0000-0000-0000-0000000000a6"
        func id(_ suffix: String) -> String { "00000000-0000-0000-0000-0000000000\(suffix)" }
        // 不正な数値数量と、表示順が重複する材料（d2 を先に挿入し、id の順で d1 が先に返ることを確かめる）
        _ = try makeDatabase(extraSQL: """
            INSERT INTO recipe (id, name, baseline_servings) VALUES ('\(r6)', '不正な値', 2);
            INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, text_amount, display_order) VALUES
              ('\(id("d4"))', '\(r6)', '材料4', 'numeric', '100000', 'g', NULL, 3),
              ('\(id("d2"))', '\(r6)', '材料2', 'numeric', 'abc', 'g', NULL, 1),
              ('\(id("d1"))', '\(r6)', '材料1', 'numeric', '7.50', 'g', NULL, 1),
              ('\(id("d0"))', '\(r6)', '材料0', 'numeric', '0', 'g', NULL, 0);
            """)
        let before = try stored()

        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        let recipes = try RecipeStore.loadRecipes(in: connection)
        XCTAssertEqual(connection.close(), SQLITE_OK)

        let recipe = try XCTUnwrap(recipes.first { $0.id == r6 })
        XCTAssertEqual(recipe.ingredients.map(\.id), [id("d0"), id("d1"), id("d2"), id("d4")], "display_order、id の順（表示順が重複する d1・d2 は id の順）")
        XCTAssertEqual(recipe.ingredients.map(\.numericAmount), ["0", "7.50", "abc", "100000"], "保存されている文字列がそのまま返る")
        XCTAssertEqual(recipe.ingredients.map(\.displayOrder), [0, 1, 1, 3])
        XCTAssertNil(recipe.referenceURL)
        XCTAssertNil(recipe.notes)
        XCTAssertEqual(try stored(), before, "読み込みでは何も書き込まない（revision も変わらない）")
    }
}
