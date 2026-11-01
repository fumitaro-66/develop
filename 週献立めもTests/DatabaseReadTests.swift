//
//  DatabaseReadTests.swift
//  週献立めも
//
//  DB-013：読み込みの入り口の単体テスト（technical-design 4.6「読み込みの入り口」）
//  test-design DB-013-1〜DB-013-5
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  DB-013-1・2・4は本物のSQLiteで確かめる。注入（DatabaseOperations の差し替え）を使うテストは、テスト名に Injected を付け、結果の記録で区別する。
//  保存先の状態は、Database が使う接続とは別に開いた確認用の接続で読む。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class DatabaseReadTests: XCTestCase {

    private var directory: URL?

    private static let recipe = RecipeRecord(id: "00000000-0000-0000-0000-0000000000a1", name: "肉じゃが", baselineServings: 2,
                                             referenceURL: nil, notes: nil, ingredients: [
        RecipeIngredientRecord(id: "00000000-0000-0000-0000-0000000000b1", ingredientName: "じゃがいも", quantityType: "numeric",
                               numericAmount: "3", unit: "個", textAmount: nil, displayOrder: 0),
    ])

    private struct TestError: Error, Equatable {}

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory
    }

    override func tearDownWithError() throws {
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

    // データベースを作り、レシピを1件保存してから返す
    private func makeDatabase(operations: DatabaseOperations = .live) async throws -> Database {
        let database = try Database(path: databasePath(), operations: operations)
        let result = await database.save(changes: { try RecipeStore.addRecipe(Self.recipe, in: $0) }, reload: RecipeStore.loadRecipes)
        XCTAssertEqual(result.outcome, .committed)
        return database
    }

    // 確認用の別の接続で、保存先の状態を読む
    private struct Stored: Equatable {
        let recipes: [[String?]]
        let tables: [String]
        let userVersion: String
        let revision: String
    }

    private func stored() throws -> Stored {
        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        return Stored(
            recipes: try connection.queryRows("SELECT id, name, baseline_servings FROM recipe ORDER BY id"),
            tables: try connection.queryStrings("SELECT name FROM sqlite_master ORDER BY name"),
            userVersion: try connection.readPragma("user_version"),
            revision: try XCTUnwrap(connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'").first))
    }

    // 通常の保存（レシピの登録）が成功することを確かめる
    private func assertSaveSucceeds(_ database: Database, id: String, file: StaticString = #filePath, line: UInt = #line) async {
        let recipe = RecipeRecord(id: id, name: "カレー", baselineServings: 4, referenceURL: nil, notes: nil, ingredients: [])
        let result = await database.save(changes: { try RecipeStore.addRecipe(recipe, in: $0) }, reload: RecipeStore.loadRecipes)
        XCTAssertEqual(result.outcome, .committed, "続けて通常の保存ができる", file: file, line: line)
        XCTAssertNil(result.writeStopReason, file: file, line: line)
    }

    private func readError<T>(_ database: Database, _ body: @escaping (SQLiteConnection) throws -> T) async -> Error? {
        do {
            _ = try await database.read(body)
            return nil
        } catch {
            return error
        }
    }

    // MARK: - DB-013-1 読み込み

    func testDB013_1_ReadReturnsResultWithoutChanges() async throws {
        let database = try await makeDatabase()
        let before = try stored()

        let recipes = try await database.read(RecipeStore.loadRecipes)
        let count = try await database.read { try $0.queryStrings("SELECT count(*) FROM recipe") }

        XCTAssertEqual(recipes, [Self.recipe], "読み込みの処理の結果がそのまま返る（SELECT・ORDER BY が許可される）")
        XCTAssertEqual(count, ["1"], "関数（count）も許可される")
        XCTAssertEqual(try stored(), before, "revision とデータは変わらない")
        let isUnusable = await database.isUnusable
        XCTAssertFalse(isUnusable)
        await assertSaveSucceeds(database, id: "00000000-0000-0000-0000-0000000000a2")
    }

    // MARK: - DB-013-2 書き込みの拒否

    func testDB013_2_WritesAreDeniedDuringRead() async throws {
        let database = try await makeDatabase()
        let before = try stored()
        let statements = [
            "INSERT INTO recipe (id, name, baseline_servings) VALUES ('00000000-0000-0000-0000-0000000000a9', '追加', 1)",
            "UPDATE recipe SET name = '変更'",
            "DELETE FROM recipe",
            "BEGIN",
            "SAVEPOINT test_savepoint",
            "PRAGMA user_version = 5",
            "CREATE TABLE test_table (x)",
        ]

        for sql in statements {
            let error = await readError(database) { try $0.execute(sql, binding: []) }
            guard case let .statementFailed(code, message)? = error as? SQLiteConnectionError else {
                XCTFail("「\(sql)」はSQLiteのエラーになる: \(String(describing: error))")
                continue
            }
            print("DB-013-2: 「\(sql)」→ code = \(code)、message = \(message)")
            XCTAssertEqual(code, SQLITE_AUTH, "「\(sql)」は許可の仕組みで拒まれる")
        }

        XCTAssertEqual(try stored(), before, "データ、user_version、表、revision は変わらない")
        await assertSaveSucceeds(database, id: "00000000-0000-0000-0000-0000000000a2")
    }

    // MARK: - DB-013-3 書き込みを止めているとき

    private final class OpenSwitch { var fails = true }

    func testDB013_3_Injected_ReadIsRejectedWhileWritesAreStopped() async throws {
        // saveResultUnknown：本物の COMMIT のあとにエラーを返し（⑥へ）、開き直しを失敗させる（注入）
        let openSwitch = OpenSwitch()
        var operations = DatabaseOperations.live
        operations.commit = { connection in
            try connection.execute("COMMIT")
            throw SQLiteConnectionError.statementFailed(code: SQLITE_IOERR, message: "注入：確定のあとのエラー")
        }
        operations.open = { path in
            if openSwitch.fails { throw SQLiteConnectionError.openFailed(code: SQLITE_CANTOPEN, message: "注入：開き直しの失敗") }
            return try DatabaseOperations.live.open(path)
        }
        let database = try Database(path: databasePath(), operations: operations)
        let unknown = await database.save(changes: { try RecipeStore.addRecipe(Self.recipe, in: $0) }, reload: RecipeStore.loadRecipes)
        XCTAssertEqual(unknown.outcome, .unknown)
        XCTAssertEqual(unknown.writeStopReason, .saveResultUnknown)

        var called = false
        let stoppedError = await readError(database) { _ in called = true }
        XCTAssertEqual(stoppedError as? DatabaseReadError, .writesStopped(.saveResultUnknown))
        XCTAssertFalse(called, "読み込みの処理は呼ばれない")

        openSwitch.fails = false
        let retried = await database.retry(reload: RecipeStore.loadRecipes)
        XCTAssertNil(retried?.writeStopReason, "retry で復旧する")
        let recipes = try await database.read(RecipeStore.loadRecipes)
        XCTAssertEqual(recipes, [Self.recipe], "復旧したあとは読み込める")
    }

    func testDB013_3_ReadIsRejectedAfterReloadFailedUntilRetry() async throws {
        // reloadFailed：保存は確定し、テストから渡す読み直しの処理を失敗させる（DB-009-7と同じ。DatabaseOperations の注入は使わない）
        let database = try Database(path: databasePath())
        let failed = await database.save(changes: { try RecipeStore.addRecipe(Self.recipe, in: $0) },
                                         reload: { _ -> [RecipeRecord] in throw TestError() })
        XCTAssertEqual(failed.outcome, .committed)
        XCTAssertEqual(failed.writeStopReason, .reloadFailed)

        var called = false
        let stoppedError = await readError(database) { _ in called = true }
        XCTAssertEqual(stoppedError as? DatabaseReadError, .writesStopped(.reloadFailed))
        XCTAssertFalse(called, "読み込みの処理は呼ばれない")

        let retried = await database.retry(reload: RecipeStore.loadRecipes)
        XCTAssertNil(retried?.writeStopReason, "retry で復旧する")
        let recipes = try await database.read(RecipeStore.loadRecipes)
        XCTAssertEqual(recipes, [Self.recipe], "復旧したあとは読み込める")
    }

    // MARK: - DB-013-4 読み込みの失敗とSQL文の残り

    func testDB013_4_ReadFailuresAreReturnedAndLeftStatementsAreFinalized() async throws {
        let database = try await makeDatabase()
        let before = try stored()

        // 読み込みの処理がエラーを投げる
        let thrown = await readError(database) { _ -> Int in throw TestError() }
        XCTAssertEqual(thrown as? TestError, TestError(), "エラーがそのまま返る")

        // SQLの読み取りの途中で失敗する（行を読むときに整数の桁あふれ）
        let readFailure = await readError(database) {
            try $0.queryStrings("SELECT abs(-9223372036854775807 - 1) FROM recipe")
        }
        guard case .statementFailed? = readFailure as? SQLiteConnectionError else {
            return XCTFail("SQLiteのエラーがそのまま返る: \(String(describing: readFailure))")
        }

        // SQL文を準備して終了させないまま抜ける
        let leftError = await readError(database) { connection -> Void in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(connection.handle, "SELECT id FROM recipe", -1, &statement, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        }
        XCTAssertEqual(leftError as? DatabaseReadError, .leftStatementsOutstanding)
        let isUnusable = await database.isUnusable
        XCTAssertFalse(isUnusable, "残ったSQL文を終了させられたため、使える状態のまま")

        XCTAssertEqual(try stored(), before, "データと revision は変わらない")
        let recipes = try await database.read(RecipeStore.loadRecipes)
        XCTAssertEqual(recipes, [Self.recipe], "続けて読み込める（拒む仕組みが外れ、SQL文が残っていない）")
        await assertSaveSucceeds(database, id: "00000000-0000-0000-0000-0000000000a2")
    }

    // MARK: - DB-013-5 拒む仕組みを外せない場合

    func testDB013_5_Injected_AuthorizerNotRemovedMakesDatabaseUnusable() async throws {
        var operations = DatabaseOperations.live
        operations.removeReadAuthorizer = { _ in SQLITE_ERROR }   // 本物の解除を行わず、拒む仕組みを残す（注入）
        let database = try await makeDatabase(operations: operations)
        let before = try stored()

        let error = await readError(database) { _ -> Int in throw TestError() }
        XCTAssertEqual(error as? DatabaseReadError, .authorizerNotRemoved(code: SQLITE_ERROR),
                       "読み込みの処理のエラーではなく、外せなかったことのエラーが返る")
        let isUnusable = await database.isUnusable
        XCTAssertTrue(isUnusable)

        var readCalled = false
        let readAgain = await readError(database) { _ in readCalled = true }
        XCTAssertEqual(readAgain as? DatabaseReadError, .databaseUnusable)
        XCTAssertFalse(readCalled, "読み込みの処理は呼ばれない")

        var changesCalled = false
        let saved = await database.save(changes: { _ in changesCalled = true }, reload: RecipeStore.loadRecipes)
        XCTAssertEqual(saved.outcome, .notCommitted(.rejectedBeforeStart(.databaseUnusable)))
        XCTAssertFalse(changesCalled, "変更の処理は呼ばれない")
        XCTAssertEqual(try stored(), before, "データと revision は変わらない")

        // 新しい Database を同じファイルで開くと、読み込みも保存もできる
        let reopened = try Database(path: databasePath())
        let recipes = try await reopened.read(RecipeStore.loadRecipes)
        XCTAssertEqual(recipes, [Self.recipe])
        await assertSaveSucceeds(reopened, id: "00000000-0000-0000-0000-0000000000a2")
    }
}
