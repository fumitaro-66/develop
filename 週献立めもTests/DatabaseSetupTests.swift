//
//  DatabaseSetupTests.swift
//  週献立めも
//
//  DB-001・DB-011：データベースの接続の設定、DB-010：構成の版と初期化の単体テスト（第1段階）
//  test-design DB-001・DB-010・DB-011、technical-design 4.5・4.6
//
//  通常のユニットテストとして毎回実行する（診断テスト D-004〜D-016 とは役割が異なる）。
//  テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  アプリの通常のデータベースやユーザーのデータには触れない。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class DatabaseSetupTests: XCTestCase {

    private var directory: URL?

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseSetupTests-\(UUID().uuidString)", isDirectory: true)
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

    private func databasePath() throws -> String {
        try XCTUnwrap(directory).appendingPathComponent("test.sqlite").path
    }

    // MARK: - DB-001 接続の設定

    func testDB001_OpenSetsAndVerifiesSettings() throws {
        let connection = try SQLiteConnection.open(path: databasePath(), create: true)
        defer { XCTAssertEqual(connection.close(), 0, "接続を閉じられる") }

        XCTAssertTrue(connection.isOpen)
        XCTAssertEqual(try connection.readPragma("journal_mode"), "delete")
        XCTAssertEqual(try connection.readPragma("foreign_keys"), "1")
        XCTAssertEqual(try connection.readPragma("synchronous"), "3")
    }

    // MARK: - DB-011 接続の設定の確認

    // 本物のSQLiteで設定が期待値と一致しない場合：メモリ上のデータベースは journal_mode を DELETE にできない。
    // 開けなかった場合と同じく、接続が返らずにエラーになることを確かめる
    func testDB011_JournalModeMismatchWithRealSQLite() {
        XCTAssertThrowsError(try SQLiteConnection.open(path: ":memory:", create: true)) { error in
            guard case let .settingMismatch(name, expected, actual)? = error as? SQLiteConnectionError else {
                return XCTFail("設定の不一致のエラーになる: \(error)")
            }
            XCTAssertEqual(name, "journal_mode")
            XCTAssertEqual(expected, "delete")
            XCTAssertNotEqual(actual, "delete")
        }
    }

    // 読み直した値の確認の分岐：foreign_keys と synchronous は本物のSQLiteで不一致を起こせないため、
    // 確認の処理に読み直した値を直接渡して確かめる（SQLiteの動作の再現ではない）
    func testDB011_VerifyRejectsEachMismatchedSetting() throws {
        let expected = Dictionary(uniqueKeysWithValues: SQLiteConnection.requiredSettings.map { ($0.name, $0.expected) })
        XCTAssertNoThrow(try SQLiteConnection.verify(expected), "すべて期待値なら通る")

        for setting in SQLiteConnection.requiredSettings {
            var mismatched = expected
            mismatched[setting.name] = "unexpected"
            XCTAssertThrowsError(try SQLiteConnection.verify(mismatched)) { error in
                XCTAssertEqual(error as? SQLiteConnectionError,
                               .settingMismatch(name: setting.name, expected: setting.expected, actual: "unexpected"))
            }

            var missing = expected
            missing[setting.name] = nil
            XCTAssertThrowsError(try SQLiteConnection.verify(missing)) { error in
                XCTAssertEqual(error as? SQLiteConnectionError,
                               .settingMismatch(name: setting.name, expected: setting.expected, actual: ""))
            }
        }
    }

    // MARK: - DB-010 構成の版と初期化

    private static let sortedTableNames = DatabaseSchema.tableNames.sorted()

    private func revision(_ connection: SQLiteConnection) throws -> [String] {
        try connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'")
    }

    // 準備用：設定の確認をせずにSQLを実行してファイルを作る（テストの前提を作るためだけに使う）
    private func makeFile(_ path: String, _ sql: String) throws {
        let connection = try SQLiteConnection.open(path: path, create: true)
        try connection.execute(sql)
        XCTAssertEqual(connection.close(), 0)
    }

    // 既存のファイルとして開き、期待したエラーになること、ファイルの中身が変わらないことを確かめる
    private func assertRejected(_ path: String, expected: DatabaseSchemaError, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try DatabaseSchema.openDatabase(path: path), file: file, line: line) { error in
            XCTAssertEqual(error as? DatabaseSchemaError, expected, file: file, line: line)
        }
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(after, before, "ファイルの内容が変わらない", file: file, line: line)
    }

    // DB-010-1：ファイルがなければ新しく作って初期化する。既にv1のファイルは、作り直さずにそのまま使える。
    // 既存のファイルを開く処理（作成を許さない）は、ファイルがなくても新しいファイルを作らない
    func testDB010_1_NewFileIsInitializedAndVersion1IsReused() throws {
        let path = try databasePath()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "検証の前提：ファイルがない")

        XCTAssertThrowsError(try SQLiteConnection.open(path: path, create: false)) { error in
            guard case .openFailed? = error as? SQLiteConnectionError else {
                return XCTFail("開けなかったエラーになる: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "作成を許さずに開くと、ファイルは作られない")

        let connection = try DatabaseSchema.openDatabase(path: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(try DatabaseSchema.existingTables(connection), Self.sortedTableNames)
        XCTAssertEqual(try connection.queryStrings("SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_autoindex%' ORDER BY name"),
                       ["planned_dish_plan_id", "planned_dish_recipe_id", "recipe_ingredient_recipe_id"])
        XCTAssertEqual(try revision(connection), ["0"])
        XCTAssertEqual(try DatabaseSchema.userVersion(connection), 1)
        try connection.execute("INSERT INTO seasoning (id, seasoning_name, source_type) VALUES ('00000000-0000-0000-0000-000000000001', '塩', 'initial')")
        XCTAssertEqual(connection.close(), 0)

        // 既にv1のファイルを開き直す：初期化し直さず、データがそのまま残る
        let reopened = try DatabaseSchema.openDatabase(path: path)
        XCTAssertEqual(try reopened.queryStrings("SELECT seasoning_name FROM seasoning"), ["塩"])
        XCTAssertEqual(try revision(reopened), ["0"])
        XCTAssertEqual(try DatabaseSchema.userVersion(reopened), 1)
        XCTAssertEqual(reopened.close(), 0)
    }

    // DB-010-2：初期化の途中で失敗しても中途半端な状態が残らず、空のファイルは初期化をやり直せる
    func testDB010_2_FailedInitializationLeavesEmptyFileThatCanBeRetried() throws {
        let path = try databasePath()
        let connection = try SQLiteConnection.open(path: path, create: true)
        // 表を作ったあとに、本物のSQLiteのエラー（存在しない表への挿入）で失敗させる
        XCTAssertThrowsError(try DatabaseSchema.initialize(connection, statements: [DatabaseSchema.version1SQL, "INSERT INTO no_such_table VALUES (1)"]))
        let handle = try XCTUnwrap(connection.handle)
        XCTAssertEqual(sqlite3_get_autocommit(handle), 1, "トランザクションの外に戻っている")
        XCTAssertEqual(try DatabaseSchema.existingTables(connection), [], "表が残らない")
        XCTAssertEqual(try DatabaseSchema.userVersion(connection), 0, "user_version が残らない")
        XCTAssertEqual(connection.close(), 0)

        // 既存の空のファイル（user_version が0で表がない）として、初期化をやり直せる
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "検証の前提：ファイルは残っている")
        let reopened = try DatabaseSchema.openDatabase(path: path)
        XCTAssertEqual(try DatabaseSchema.existingTables(reopened), Self.sortedTableNames)
        XCTAssertEqual(try revision(reopened), ["0"])
        XCTAssertEqual(try DatabaseSchema.userVersion(reopened), 1)
        XCTAssertEqual(reopened.close(), 0)
    }

    // DB-010-3：想定外の状態では作り直さず、書き込まない
    func testDB010_3_UnexpectedStatesAreRejectedWithoutChanges() throws {
        let directory = try XCTUnwrap(directory)

        let tablesWithoutVersion = directory.appendingPathComponent("v0-with-table.sqlite").path
        try makeFile(tablesWithoutVersion, "CREATE TABLE other (x INTEGER)")
        try assertRejected(tablesWithoutVersion, expected: .tablesWithoutVersion(tables: ["other"]))

        let missingTables = directory.appendingPathComponent("v1-missing.sqlite").path
        try makeFile(missingTables, "CREATE TABLE meta (key TEXT NOT NULL PRIMARY KEY, value INTEGER NOT NULL); PRAGMA user_version = 1")
        try assertRejected(missingTables, expected: .missingTables(tables: DatabaseSchema.tableNames.filter { $0 != "meta" }))

        let newer = directory.appendingPathComponent("v2.sqlite").path
        try makeFile(newer, "PRAGMA user_version = 2")
        try assertRejected(newer, expected: .newerVersion(2))
    }

    // DB-010-4：データベースとして読めないファイルは、エラーにして上書きしない
    func testDB010_4_CorruptedFileIsNotOverwritten() throws {
        let url = try XCTUnwrap(directory).appendingPathComponent("corrupted.sqlite")
        let garbage = Data(String(repeating: "not a database file. ", count: 200).utf8)
        try garbage.write(to: url)

        XCTAssertThrowsError(try DatabaseSchema.openDatabase(path: url.path)) { error in
            // どの段階でエラーになったかは記録だけにする（合否の条件にしない）
            let stage = error is SQLiteConnectionError ? "接続を開く処理（設定の確認を含む）" : "構成の版の判定"
            print("DB-010-4：エラーになった段階 = \(stage)、エラー = \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: url), garbage, "ファイルを上書きしない")
    }

    // DB-010-5：トランザクションの中で変えた user_version は、取り消すと元に戻る（SQLiteの動作の確認）
    func testDB010_5_UserVersionIsRolledBack() throws {
        let connection = try SQLiteConnection.open(path: databasePath(), create: true)
        defer { XCTAssertEqual(connection.close(), 0) }
        XCTAssertEqual(try DatabaseSchema.userVersion(connection), 0)

        try connection.execute("BEGIN IMMEDIATE")
        try connection.execute("PRAGMA user_version = 5")
        XCTAssertEqual(try DatabaseSchema.userVersion(connection), 5, "トランザクションの中では変わっている")
        try connection.execute("ROLLBACK")
        XCTAssertEqual(try DatabaseSchema.userVersion(connection), 0, "取り消すと元に戻る")
    }
}
