//
//  DatabaseSaveTests.swift
//  週献立めも
//
//  DB-009：保存の流れと結果の判定の単体テスト（データ層）
//  第4段階a：DB-009-1・DB-009-2・DB-009-6・DB-009-7。第4段階b-1：DB-009-3・DB-009-8・DB-009-9
//  test-design DB-009、technical-design 4.6
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  失敗は、できるだけ本物のSQLiteの動作（制約違反、遅延させた外部キー、RAISE(ROLLBACK)、トランザクション操作の拒否）で起こす。
//  注入（DatabaseOperations の差し替え）を使うのは DB-009-3 だけで、テスト名と結果の記録で区別する。第4段階aのテストは差し替えない。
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
    private struct InjectedFailure: Error {}

    // 閉じる処理と開き直す処理の呼び出しを数える（本物の処理をそのまま呼ぶ。⑥に進んだかどうかの確認に使う）
    private final class Calls {
        var close = 0
        var open = 0
    }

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

    // データベースを作り、準備のSQLを実行して閉じてから、Database で開く
    private func makeDatabase(setUp sql: String? = nil, operations: DatabaseOperations = .live) throws -> Database {
        let connection = try DatabaseSchema.openDatabase(path: databasePath())
        if let sql { try connection.execute(sql) }
        XCTAssertEqual(connection.close(), SQLITE_OK)
        let database = try Database(path: databasePath(), operations: operations)
        self.database = database
        return database
    }

    // 本物の処理のまま、閉じる処理と開き直す処理の呼び出しを数える
    private static func counting(_ calls: Calls, _ base: DatabaseOperations = .live) -> DatabaseOperations {
        var operations = base
        operations.close = { connection in
            calls.close += 1
            return base.close(connection)
        }
        operations.open = { path in
            calls.open += 1
            return try base.open(path)
        }
        return operations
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

    // MARK: - DB-009-3 COMMIT の失敗（トランザクションが終わる）【注入】

    // 注入：本物の COMMIT のあとにエラーを返す（確定した状態を作る）
    func testDB009_3_InjectedCommitFailureAfterCommitIsJudgedCommittedAfterReopen() async throws {
        let calls = Calls()
        var operations = DatabaseOperations.live
        operations.commit = { connection in
            try connection.execute("COMMIT")
            throw InjectedFailure()
        }
        let database = try makeDatabase(operations: Self.counting(calls, operations))

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(result.outcome, .committed, "開き直したあとの revision が保存前より1大きいため「確定した」")
        XCTAssertEqual(calls.close, 1, "⑥で閉じた")
        XCTAssertEqual(calls.open, 1, "⑥で開き直した")
        XCTAssertNil(result.writeStopReason)
        let expected = Snapshot(seasonings: ["塩"], revision: "1")
        XCTAssertEqual(try stored(), expected)
        XCTAssertEqual(loaded(result), expected, "開き直した接続で読み直したデータが保存先と一致する")

        // 開き直した接続で、次の保存ができる
        let next = await database.save(changes: Self.insertSeasoning("醤油"), reload: Self.read)
        XCTAssertEqual(next.outcome, .committed)
        XCTAssertEqual(try stored(), Snapshot(seasonings: ["塩", "醤油"], revision: "2"))
    }

    // 注入：本物の ROLLBACK のあとにエラーを返す（確定していない状態を作る）
    func testDB009_3_InjectedCommitFailureAfterRollbackIsJudgedNotCommittedAfterReopen() async throws {
        let calls = Calls()
        var operations = DatabaseOperations.live
        operations.commit = { connection in
            try connection.execute("ROLLBACK")
            throw InjectedFailure()
        }
        let database = try makeDatabase(operations: Self.counting(calls, operations))
        let before = try stored()

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(result.outcome, .notCommitted(.confirmedAfterReopen(stage: .commit, code: nil)),
                       "開き直したあとの revision が保存前と同じため「確定していない」")
        XCTAssertEqual(calls.close, 1, "⑥で閉じた")
        XCTAssertEqual(calls.open, 1, "⑥で開き直した")
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before)
        XCTAssertEqual(loaded(result), before, "開き直した接続で読み直したデータが保存先と一致する")
    }

    // MARK: - DB-009-8 変更の途中でSQLiteがトランザクションを取り消す

    // テスト用の一時的なデータベースだけに RAISE(ROLLBACK) のトリガーを作る（本物のSQLiteの動作）
    func testDB009_8_RollbackBySQLiteDuringChangesIsJudgedAfterReopen() async throws {
        let calls = Calls()
        let database = try makeDatabase(setUp: """
            CREATE TRIGGER test_raise_rollback BEFORE INSERT ON seasoning WHEN NEW.seasoning_name = '禁止'
            BEGIN SELECT RAISE(ROLLBACK, 'test rollback'); END
            """, operations: Self.counting(calls))
        let before = try stored()

        let result = await database.save(changes: { connection in
            try Self.insertSeasoning("醤油")(connection)
            try Self.insertSeasoning("禁止")(connection)
        }, reload: Self.read)

        print("DB-009-8：保存の結果 = \(result.outcome)")
        guard case let .notCommitted(.confirmedAfterReopen(stage, _)) = result.outcome else {
            return XCTFail("⑥で開き直して「確定していない」と判定される: \(result.outcome)")
        }
        XCTAssertEqual(stage, .changes)
        XCTAssertEqual(calls.close, 1, "⑤だけで結論を出さず、⑥で閉じた")
        XCTAssertEqual(calls.open, 1, "⑥で開き直した")
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "保存先と revision は保存前のまま（1件目の挿入も残らない）")
        XCTAssertEqual(loaded(result), before)
    }

    // MARK: - DB-009-9 変更の処理の中のトランザクション操作の拒否

    func testDB009_9_TransactionControlInsideChangesIsDenied() async throws {
        let calls = Calls()
        let database = try makeDatabase(operations: Self.counting(calls))
        let before = try stored()

        for sql in ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT s", "RELEASE s", "ROLLBACK TO s"] {
            let result = await database.save(changes: { connection in
                try Self.insertSeasoning("塩")(connection)
                try connection.execute(sql)
            }, reload: Self.read)

            XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .changes, code: SQLITE_AUTH)),
                           "\(sql)：SQLITE_AUTH で拒まれ、③の失敗として取り消される")
            XCTAssertNil(result.writeStopReason, sql)
            XCTAssertEqual(try stored(), before, "\(sql)：保存先と revision は保存前のまま")
        }
        XCTAssertEqual(calls.close + calls.open, 0, "⑥には進まない")

        // 保存が終わったあとは拒む仕組みが残らない：読み直しの処理の中でセーブポイントを使え、次の保存が成功する
        let next = await database.save(changes: Self.insertSeasoning("塩"), reload: { connection -> Snapshot in
            try connection.execute("SAVEPOINT after_save")
            try connection.execute("RELEASE after_save")
            return try Self.read(connection)
        })
        XCTAssertEqual(next.outcome, .committed)
        XCTAssertEqual(loaded(next), Snapshot(seasonings: ["塩"], revision: "1"))
        XCTAssertNil(next.writeStopReason)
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
