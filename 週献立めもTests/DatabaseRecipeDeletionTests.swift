//
//  DatabaseRecipeDeletionTests.swift
//  週献立めも
//
//  DB-007：レシピ削除の手順の単体テスト（データ層）
//  test-design DB-007-1〜DB-007-4、data-design 5章「削除・トランザクション」
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  失敗は本物のSQLiteの動作（テスト用の一時的なデータベースだけに作る RAISE(ABORT) のトリガー）で起こす。注入は使わない。
//  保存先の状態は、Database が使う接続とは別に開いた確認用の接続で読む。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class DatabaseRecipeDeletionTests: XCTestCase {

    private var directory: URL?
    private var database: Database?

    // 準備するデータ（DB-007-1）
    // 週A：R1の料理2件・R2の料理1件（買い物リストの週の行あり）
    // 週B：R1の料理1件（行あり）／週C：R2の料理1件（行あり。R1を使っていない）／週D：R1の料理1件（行なし）
    private static let r1 = "00000000-0000-0000-0000-0000000000a1"
    private static let r2 = "00000000-0000-0000-0000-0000000000a2"
    private static let weekA = "2026-10-26"
    private static let weekB = "2026-11-02"
    private static let weekC = "2026-11-09"
    private static let weekD = "2026-11-16"

    private static let setUpSQL: String = {
        func id(_ n: Int) -> String { String(format: "00000000-0000-0000-0000-%012d", n) }
        let plans = [(weekA, id(1)), (weekB, id(2)), (weekC, id(3)), (weekD, id(4))]
        var sql = """
            INSERT INTO recipe (id, name, baseline_servings) VALUES ('\(r1)', '肉じゃが', 2), ('\(r2)', 'カレー', 4);
            INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, numeric_amount, unit, display_order) VALUES
              ('\(id(11))', '\(r1)', 'じゃがいも', 'numeric', '3', '個', 0),
              ('\(id(12))', '\(r1)', '牛肉', 'numeric', '200', 'g', 1),
              ('\(id(13))', '\(r2)', '玉ねぎ', 'numeric', '1', '個', 0);
            """
        for (weekKey, planID) in plans {
            sql += "INSERT INTO weekly_plan (id, week_key) VALUES ('\(planID)', '\(weekKey)');\n"
        }
        sql += """
            INSERT INTO planned_dish (id, plan_id, recipe_id, weekday, servings, display_order) VALUES
              ('\(id(21))', '\(id(1))', '\(r1)', 1, 2, 0),
              ('\(id(22))', '\(id(1))', '\(r1)', 2, 3, 0),
              ('\(id(23))', '\(id(1))', '\(r2)', 3, 2, 0),
              ('\(id(24))', '\(id(2))', '\(r1)', 1, 2, 0),
              ('\(id(25))', '\(id(3))', '\(r2)', 1, 2, 0),
              ('\(id(26))', '\(id(4))', '\(r1)', 1, 2, 0);
            INSERT INTO shopping_list_week (week_key, needs_recalculation) VALUES ('\(weekA)', 0), ('\(weekB)', 0), ('\(weekC)', 0);
            """
        return sql
    }()

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseRecipeDeletionTests-\(UUID().uuidString)", isDirectory: true)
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

    // データベースを作り、DB-007-1のデータと、必要ならテスト用のトリガーを入れて閉じてから、Database で開く
    private func makeDatabase(trigger: String? = nil) throws -> Database {
        let connection = try DatabaseSchema.openDatabase(path: databasePath())
        try connection.execute(Self.setUpSQL)
        if let trigger { try connection.execute(trigger) }
        XCTAssertEqual(connection.close(), SQLITE_OK)
        let database = try Database(path: databasePath())
        self.database = database
        return database
    }

    // 確認用の別の接続で、保存先の状態を読む
    private struct Stored: Equatable {
        let recipes: [String]
        let ingredients: [String]       // recipe_id|ingredient_name
        let dishes: [String]            // week_key|recipe_id|weekday
        let plans: [String]             // week_key
        let shoppingWeeks: [String]     // week_key|needs_recalculation
        let revision: String
    }

    private func stored() throws -> Stored {
        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        return Stored(
            recipes: try connection.queryStrings("SELECT id FROM recipe ORDER BY id"),
            ingredients: try connection.queryStrings("SELECT recipe_id || '|' || ingredient_name FROM recipe_ingredient ORDER BY recipe_id, display_order"),
            dishes: try connection.queryStrings("""
                SELECT weekly_plan.week_key || '|' || planned_dish.recipe_id || '|' || planned_dish.weekday FROM planned_dish
                JOIN weekly_plan ON weekly_plan.id = planned_dish.plan_id ORDER BY 1
                """),
            plans: try connection.queryStrings("SELECT week_key FROM weekly_plan ORDER BY week_key"),
            shoppingWeeks: try connection.queryStrings("SELECT week_key || '|' || needs_recalculation FROM shopping_list_week ORDER BY week_key"),
            revision: try XCTUnwrap(connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'").first))
    }

    private static func readRecipes(_ connection: SQLiteConnection) throws -> [String] {
        try connection.queryStrings("SELECT id FROM recipe ORDER BY id")
    }

    // RecipeStore が投げたエラーを受け止めて記録し、同じエラーを投げ直す（Database は保存の結果にメッセージを含めないため）
    private final class CapturedError {
        var error: Error?
    }

    private static func deleting(_ id: String, capturing captured: CapturedError) -> (SQLiteConnection) throws -> Void {
        { connection in
            do {
                try RecipeStore.deleteRecipe(id: id, in: connection)
            } catch {
                captured.error = error
                throw error
            }
        }
    }

    // MARK: - DB-007-1 正常

    func testDB007_1_DeletingRecipeRemovesRelatedDataAndMarksWeeksWithShoppingList() async throws {
        let database = try makeDatabase()
        let before = try stored()
        let captured = CapturedError()

        let result = await database.save(changes: Self.deleting(Self.r1, capturing: captured), reload: Self.readRecipes)

        XCTAssertNil(captured.error)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertNil(result.writeStopReason)
        let after = try stored()
        XCTAssertEqual(after.recipes, [Self.r2], "R1が残らず、R2は残る")
        XCTAssertEqual(after.ingredients, ["\(Self.r2)|玉ねぎ"], "R1の材料が残らず、R2の材料は残る")
        XCTAssertEqual(after.dishes, ["\(Self.weekA)|\(Self.r2)|3", "\(Self.weekC)|\(Self.r2)|1"], "全週のR1の料理が残らず、R2の料理は残る")
        XCTAssertEqual(after.plans, before.plans, "週A〜週Dの weekly_plan は、料理がなくなっても残る")
        XCTAssertEqual(after.shoppingWeeks, ["\(Self.weekA)|1", "\(Self.weekB)|1", "\(Self.weekC)|0"],
                       "R1を使っていた週A・週Bだけ印が立ち、週Cは変わらず、週Dには行が作られない")
        XCTAssertEqual(after.revision, "1", "revision が1だけ増える")
        guard case let .loaded(recipes) = result.reload else { return XCTFail("読み直しが成功する") }
        XCTAssertEqual(recipes, [Self.r2])
    }

    // MARK: - DB-007-2・DB-007-3 途中の失敗

    func testDB007_2_FailureWhileDeletingIngredientsRollsBackEverything() async throws {
        try await assertFailureRollsBackEverything(table: "recipe_ingredient", message: "DB-007-2: 材料の削除で失敗")
    }

    func testDB007_3_FailureWhileDeletingRecipeRollsBackEverything() async throws {
        try await assertFailureRollsBackEverything(table: "recipe", message: "DB-007-3: レシピの削除で失敗")
    }

    // テスト用の一時的なデータベースだけに、指定した表の削除で固有のメッセージの RAISE(ABORT) を起こすトリガーを作り、R1を削除する
    private func assertFailureRollsBackEverything(table: String, message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let database = try makeDatabase(trigger: "CREATE TRIGGER test_fail_delete BEFORE DELETE ON \(table) BEGIN SELECT RAISE(ABORT, '\(message)'); END")
        let before = try stored()
        let captured = CapturedError()

        let result = await database.save(changes: Self.deleting(Self.r1, capturing: captured), reload: Self.readRecipes)

        print("\(message)：受け止めたエラー = \(String(describing: captured.error))、保存の結果 = \(result.outcome)")
        guard case let .statementFailed(_, errorMessage)? = captured.error as? SQLiteConnectionError else {
            return XCTFail("SQLiteのエラーを受け止める: \(String(describing: captured.error))", file: file, line: line)
        }
        XCTAssertEqual(errorMessage, message, "トリガーの固有のメッセージと一致する（意図した段階でトリガーが働いた）", file: file, line: line)
        guard case .notCommitted(.rolledBack(stage: .changes, _)) = result.outcome else {
            return XCTFail("Database の取り消し（⑤）で「確定していない」と判定される: \(result.outcome)", file: file, line: line)
        }
        XCTAssertNil(result.writeStopReason, file: file, line: line)
        XCTAssertEqual(try stored(), before, "料理、材料、レシピ、needs_recalculation、revision のどれも削除の前のまま", file: file, line: line)
    }

    // MARK: - DB-007-4 存在しないレシピ

    func testDB007_4_DeletingMissingRecipeIsRejectedWithoutChanges() async throws {
        let database = try makeDatabase()
        let before = try stored()
        let captured = CapturedError()
        let missing = "00000000-0000-0000-0000-0000000000ff"

        let result = await database.save(changes: Self.deleting(missing, capturing: captured), reload: Self.readRecipes)

        XCTAssertEqual(captured.error as? RecipeStoreError, .recipeNotFound(id: missing), "存在しないことのエラーになり、そのあとの処理は行われない")
        XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .changes, code: nil)), "保存が取り消され「確定していない」と判定される")
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "データ、needs_recalculation、revision は変わらない")
    }
}
