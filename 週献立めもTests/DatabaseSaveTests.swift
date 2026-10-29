//
//  DatabaseSaveTests.swift
//  週献立めも
//
//  DB-009：保存の流れと結果の判定の単体テスト（第4段階a：DB-009-1・DB-009-2・DB-009-6・DB-009-7のデータ層）
//  test-design DB-009、technical-design 4.6
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  失敗は本物のSQLiteの動作（制約違反、遅延させた外部キー）と、テストから渡す読み直しの処理で起こす。Database への失敗の注入は使わない。
//  保存先の状態は、Database が使う接続とは別に開いた確認用の接続で読む。
//  画面の状態・表示・未保存の入力（DB-009-nS）は、このテストの対象にしない。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class DatabaseSaveTests: XCTestCase {

    private var directory: URL?
    private var database: Database?

    // 保存先から読み直したデータ（テスト用の写し）
    private struct Snapshot: Equatable {
        let seasonings: [String]
        let revision: String
    }

    private struct ReloadFailure: Error {}

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseSaveTests-\(UUID().uuidString)", isDirectory: true)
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

    // データベースを作り、準備のSQLを実行してから Database に渡す
    private func makeDatabase(setUp sql: String? = nil) throws -> Database {
        let connection = try DatabaseSchema.openDatabase(path: databasePath())
        if let sql { try connection.execute(sql) }
        let database = Database(connection: connection)
        self.database = database
        return database
    }

    private static func read(_ connection: SQLiteConnection) throws -> Snapshot {
        Snapshot(seasonings: try connection.queryStrings("SELECT seasoning_name FROM seasoning ORDER BY seasoning_name"),
                 revision: try XCTUnwrap(connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'").first))
    }

    // 確認用の別の接続で、保存先の状態を読む
    private func stored() throws -> Snapshot {
        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        return try Self.read(connection)
    }

    private static func insertSeasoning(_ name: String) -> (SQLiteConnection) throws -> Void {
        { try $0.execute("INSERT INTO seasoning (id, seasoning_name, source_type) VALUES ('\(UUID().uuidString)', '\(name)', 'user')") }
    }

    private func loaded(_ result: SaveResult<Snapshot>, file: StaticString = #filePath, line: UInt = #line) -> Snapshot? {
        guard case let .loaded(snapshot) = result.reload else {
            XCTFail("読み直しが成功している: \(result.reload)", file: file, line: line)
            return nil
        }
        return snapshot
    }

    // MARK: - 正常な保存（基準）

    func testNormalSaveIsCommittedAndReloaded() async throws {
        let database = try makeDatabase()
        var calls = 0

        let result = await database.save(changes: { connection in
            calls += 1
            try Self.insertSeasoning("塩")(connection)
        }, reload: Self.read)

        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(result.writeStopReason)
        let expected = Snapshot(seasonings: ["塩"], revision: "1")
        XCTAssertEqual(try stored(), expected, "保存先に反映され、revision が1増える")
        XCTAssertEqual(loaded(result), expected, "読み直したデータが保存先と一致する")
    }

    // MARK: - DB-009-1 変更の途中の失敗

    func testDB009_1_FailureDuringChangesIsRolledBack() async throws {
        let database = try makeDatabase(setUp: "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES ('\(UUID().uuidString)', '塩', 'initial')")
        let before = try stored()
        var calls = 0

        // 1件目の挿入は成功し、2件目で本物のSQLiteの一意制約違反になる
        let result = await database.save(changes: { connection in
            calls += 1
            try Self.insertSeasoning("醤油")(connection)
            try Self.insertSeasoning("塩")(connection)
        }, reload: Self.read)

        XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .changes, code: 2067)), "SQLITE_CONSTRAINT_UNIQUE で失敗し、取り消される")
        XCTAssertEqual(calls, 1, "変更の処理は1回だけ呼ばれ、自動で再実行されない")
        XCTAssertNil(result.writeStopReason, "書き込みは止まらない")
        XCTAssertEqual(try stored(), before, "保存先と revision は保存前のまま（1件目の挿入も残らない）")
        XCTAssertEqual(loaded(result), before, "読み直したデータが保存先と一致する")

        // 次の保存ができる
        let next = await database.save(changes: Self.insertSeasoning("醤油"), reload: Self.read)
        XCTAssertEqual(next.outcome, .committed)
        XCTAssertEqual(try stored(), Snapshot(seasonings: ["塩", "醤油"], revision: "1"))
    }

    // MARK: - DB-009-2 COMMIT の失敗（トランザクションが続く）

    // 外部キーの確認を COMMIT まで遅らせ（PRAGMA defer_foreign_keys）、参照先のない材料を挿入して、本物のSQLiteで COMMIT を失敗させる
    func testDB009_2_CommitFailureWithTransactionContinuingIsRolledBack() async throws {
        let database = try makeDatabase()
        let before = try stored()
        var calls = 0

        let result = await database.save(changes: { connection in
            calls += 1
            try connection.execute("PRAGMA defer_foreign_keys = ON")
            try Self.insertSeasoning("塩")(connection)
            try connection.execute("""
                INSERT INTO recipe_ingredient (id, recipe_id, ingredient_name, quantity_type, text_amount, display_order)
                VALUES ('\(UUID().uuidString)', '\(UUID().uuidString)', '塩', 'text', '少々', 0)
                """)
        }, reload: Self.read)

        print("DB-009-2：保存の結果 = \(result.outcome)")
        guard case .notCommitted(.rolledBack(stage: .commit, _)) = result.outcome else {
            return XCTFail("本物のSQLiteで COMMIT の失敗を起こせなかった（未検証）。結果: \(result.outcome)")
        }
        XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .commit, code: 787)), "COMMIT が外部キー違反で失敗し、取り消される")
        XCTAssertEqual(calls, 1)
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "保存先と revision は保存前のまま")
        XCTAssertEqual(loaded(result), before, "読み直したデータが保存先と一致する")
    }

    // MARK: - DB-009-6 revision の上限

    func testDB009_6_RevisionAtLimitIsRejectedBeforeStart() async throws {
        let database = try makeDatabase(setUp: "UPDATE meta SET value = \(Int64.max) WHERE key = 'revision'")
        let before = try stored()
        XCTAssertEqual(before.revision, String(Int64.max), "検証の前提：revision が64ビット整数の最大値")
        var calls = 0

        let result = await database.save(changes: { connection in
            calls += 1
            try Self.insertSeasoning("塩")(connection)
        }, reload: Self.read)

        XCTAssertEqual(result.outcome, .notCommitted(.rejectedBeforeStart(.revisionAtLimit)))
        XCTAssertEqual(calls, 0, "変更の処理は呼ばれない")
        guard case .notAttempted = result.reload else { return XCTFail("①で拒んだ場合は読み直さない: \(result.reload)") }
        XCTAssertNil(result.writeStopReason, "書き込みの停止の状態は変わらない")
        XCTAssertEqual(try stored(), before, "保存先は変わらない（桁あふれしない）")
    }

    // MARK: - DB-009-7 判定のあとの読み直しの失敗

    func testDB009_7_ReloadFailureAfterCommitKeepsOutcomeAndStopsWrites() async throws {
        let database = try makeDatabase()

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: { _ -> Snapshot in throw ReloadFailure() })

        XCTAssertEqual(result.outcome, .committed, "保存の結果（確定した）は失われない")
        guard case let .failed(error) = result.reload else { return XCTFail("読み直しの失敗が別に返る: \(result.reload)") }
        XCTAssertTrue(error is ReloadFailure)
        XCTAssertEqual(result.writeStopReason, .reloadFailed, "停止の理由は reloadFailed（saveResultUnknown ではない）")
        XCTAssertEqual(try stored(), Snapshot(seasonings: ["塩"], revision: "1"), "保存は確定している")

        try await assertNextSaveIsRejected(database, reason: .reloadFailed)
        XCTAssertEqual(try stored(), Snapshot(seasonings: ["塩"], revision: "1"))
    }

    func testDB009_7_ReloadFailureAfterNotCommittedKeepsOutcomeAndStopsWrites() async throws {
        let database = try makeDatabase(setUp: "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES ('\(UUID().uuidString)', '塩', 'initial')")
        let before = try stored()

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: { _ -> Snapshot in throw ReloadFailure() })

        XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .changes, code: 2067)), "保存の結果（確定していない）は失われない")
        guard case let .failed(error) = result.reload else { return XCTFail("読み直しの失敗が別に返る: \(result.reload)") }
        XCTAssertTrue(error is ReloadFailure)
        XCTAssertEqual(result.writeStopReason, .reloadFailed, "停止の理由は reloadFailed（saveResultUnknown ではない）")
        XCTAssertEqual(try stored(), before)

        try await assertNextSaveIsRejected(database, reason: .reloadFailed)
        XCTAssertEqual(try stored(), before)
    }

    // 次の保存が、変更の処理を呼ばずに拒まれ、停止の状態が変わらないことを確かめる
    private func assertNextSaveIsRejected(_ database: Database, reason: WriteStopReason, file: StaticString = #filePath, line: UInt = #line) async throws {
        var calls = 0
        var reloads = 0
        let next = await database.save(changes: { _ in calls += 1 }, reload: { connection -> Snapshot in
            reloads += 1
            return try Self.read(connection)
        })
        XCTAssertEqual(next.outcome, .notCommitted(.rejectedBeforeStart(.writesStopped(reason))), file: file, line: line)
        XCTAssertEqual(calls, 0, "変更の処理は呼ばれない", file: file, line: line)
        XCTAssertEqual(reloads, 0, "読み直さない", file: file, line: line)
        XCTAssertEqual(next.writeStopReason, reason, "停止の理由は変わらない", file: file, line: line)
        let current = await database.writeStopReason
        XCTAssertEqual(current, reason, file: file, line: line)
    }
}
