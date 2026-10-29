//
//  DatabaseSaveTests.swift
//  週献立めも
//
//  DB-009：保存の流れと結果の判定の単体テスト（データ層）
//  第4段階a：DB-009-1・DB-009-2・DB-009-6・DB-009-7。第4段階b-1：DB-009-3・DB-009-8・DB-009-9
//  第4段階b-2：DB-009-4a〜4d・DB-009-5a〜5e・DB-009-8b・DB-009-10a〜10d・DB-009-11・DB-009-12
//  test-design DB-009、technical-design 4.6
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  失敗は、できるだけ本物のSQLiteの動作（制約違反、遅延させた外部キー、RAISE(ROLLBACK)、トランザクション操作の拒否）で起こす。
//  注入（DatabaseOperations の差し替え）を使うテストは、テスト名に Injected を付け、結果の記録で区別する。第4段階aのテストは差し替えない。
//  別の接続で保存先を書き換えるテスト（DB-009-5b〜5d・DB-009-10c）は、外からの変更の再現である。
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

    // 注入した操作の中で観測した、実際のSQLiteの状態
    private final class Observed {
        var inTransactionAtInjection: [Bool] = []
        var closeResults: [(code: Int32, isOpen: Bool)] = []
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

    // MARK: - 第4段階b-2の補助

    private static let setUpSalt = "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES ('\(UUID().uuidString)', '塩', 'initial')"

    // 確認用の別の接続でSQLを実行する（外からの変更の再現、または状態を元に戻すために使う）
    private func modifyStored(_ sql: String) throws {
        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        try connection.execute(sql)
    }

    private static func isInTransaction(_ connection: SQLiteConnection) -> Bool {
        connection.handle.map { sqlite3_get_autocommit($0) == 0 } ?? false
    }

    // 注入：rollback が何もせずに失敗を返す（トランザクションは実際に続いたまま）。そのときの実際の状態を記録する
    private static func failingRollback(_ observed: Observed, _ base: DatabaseOperations = .live) -> DatabaseOperations {
        var operations = base
        operations.rollback = { connection in
            observed.inTransactionAtInjection.append(isInTransaction(connection))
            throw InjectedFailure()
        }
        return operations
    }

    // 閉じる処理の戻り値と、そのあと接続が実際に開いているかを記録する
    private static func recordingClose(_ observed: Observed, _ base: DatabaseOperations) -> DatabaseOperations {
        var operations = base
        operations.close = { connection in
            let code = base.close(connection)
            observed.closeResults.append((code, connection.isOpen))
            return code
        }
        return operations
    }

    // 注入：本物の COMMIT のあとにエラーを返す（確定した状態で⑥に進ませる）
    private static func committingThenFailing(_ base: DatabaseOperations = .live) -> DatabaseOperations {
        var operations = base
        operations.commit = { connection in
            try connection.execute("COMMIT")
            throw InjectedFailure()
        }
        return operations
    }

    // 変更の途中で一意制約違反になる変更（準備で「塩」を入れておく）
    private static let failingChanges: (SQLiteConnection) throws -> Void = { connection in
        try insertSeasoning("醤油")(connection)
        try insertSeasoning("塩")(connection)
    }

    private func assertConsistent(_ observed: Observed, file: StaticString = #filePath, line: UInt = #line) {
        for result in observed.closeResults {
            XCTAssertEqual(result.isOpen, result.code != SQLITE_OK, "閉じる処理の戻り値と、接続が実際に開いているかが一致する（code=\(result.code)）", file: file, line: line)
        }
    }

    // MARK: - DB-009-4 ROLLBACK の失敗【注入】

    func testDB009_4a_InjectedRollbackFailureClosesAndJudgesNotCommitted() async throws {
        let calls = Calls()
        let observed = Observed()
        let database = try makeDatabase(setUp: Self.setUpSalt,
                                        operations: Self.counting(calls, Self.recordingClose(observed, Self.failingRollback(observed))))
        let before = try stored()

        let result = await database.save(changes: Self.failingChanges, reload: Self.read)

        XCTAssertEqual(observed.inTransactionAtInjection, [true], "rollback の注入のとき、実際にトランザクションが続いていた")
        XCTAssertEqual(result.outcome, .notCommitted(.confirmedAfterReopen(stage: .changes, code: 2067)),
                       "閉じたときに未確定の変更が取り消され、revision が保存前と同じため「確定していない」")
        XCTAssertEqual(calls.close, 1)
        XCTAssertEqual(calls.open, 1)
        assertConsistent(observed)
        XCTAssertNil(result.recoveryFailure)
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "別の接続で読んだ保存先も保存前のまま（1件目の挿入も残らない）")
        XCTAssertEqual(loaded(result), before)
    }

    func testDB009_4b_InjectedRollbackFailureWithOutstandingStatementIsClosedOnce() async throws {
        let calls = Calls()
        let observed = Observed()
        let database = try makeDatabase(setUp: Self.setUpSalt,
                                        operations: Self.counting(calls, Self.recordingClose(observed, Self.failingRollback(observed))))
        let before = try stored()

        // SQL文を準備したまま終わらせる。このSQL文は⑥で Database が終了させるため、テストの側では二度と終了させない
        let result = await database.save(changes: { connection in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(connection.handle, "SELECT seasoning_name FROM seasoning", -1, &statement, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            try Self.failingChanges(connection)
        }, reload: Self.read)

        XCTAssertEqual(observed.inTransactionAtInjection, [true])
        XCTAssertEqual(result.outcome, .notCommitted(.confirmedAfterReopen(stage: .changes, code: 2067)))
        XCTAssertEqual(calls.close, 1, "終了していないSQL文を終了させてから閉じるため、1回で閉じられる")
        XCTAssertEqual(observed.closeResults.map(\.code), [SQLITE_OK])
        assertConsistent(observed)
        XCTAssertEqual(try stored(), before)
        XCTAssertEqual(loaded(result), before)
    }

    // 本物のSQLiteで sqlite3_close() の SQLITE_BUSY を起こす試み：この接続を写し元にしたバックアップ（sqlite3_backup）を途中で止めたままにする。
    // 変更の処理のリソースの扱い（technical-design 4.6）にわざと反する変更の処理であり、閉じられない状態を作るためだけに使う。
    // （BLOBのハンドルを開いたままにする方法では、2026-10-29の実行で1回目の sqlite3_close() が SQLITE_OK になり、SQLITE_BUSY は起きなかった）
    func testDB009_4c_InjectedRollbackFailureWithUnfinishedBackupKeepsOldConnectionAndRetrySucceeds() async throws {
        let calls = Calls()
        let observed = Observed()
        let database = try makeDatabase(setUp: Self.setUpSalt,
                                        operations: Self.counting(calls, Self.recordingClose(observed, Self.failingRollback(observed))))
        let before = try stored()
        var destination: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &destination), SQLITE_OK)
        var backup: OpaquePointer?
        var stepCode: Int32 = -1

        let result = await database.save(changes: { connection in
            backup = sqlite3_backup_init(destination, "main", connection.handle, "main")
            XCTAssertNotNil(backup)
            stepCode = sqlite3_backup_step(backup, 1)   // 1ページだけ写して止める
            try Self.failingChanges(connection)
        }, reload: Self.read)

        print("DB-009-4c：バックアップの1回目の結果 = \(stepCode)（残り \(backup.map { sqlite3_backup_remaining($0) } ?? -1) ページ）、閉じる処理の結果 = \(observed.closeResults)、保存の結果 = \(result.outcome)、復旧の失敗 = \(String(describing: result.recoveryFailure))")
        guard observed.closeResults.map(\.code) == [SQLITE_BUSY, SQLITE_BUSY] else {
            // 写し元の接続は閉じられている。バックアップを終わらせると解放済みのものを使うおそれがあるため、終わらせない
            backup = nil
            sqlite3_close_v2(destination)
            return XCTFail("本物のSQLiteで SQLITE_BUSY が続く状態を起こせなかった（未検証）。閉じる処理の結果: \(observed.closeResults)")
        }
        XCTAssertEqual(observed.inTransactionAtInjection, [true])
        XCTAssertEqual(result.outcome, .unknown)
        XCTAssertEqual(result.recoveryFailure, .closeFailed)
        XCTAssertEqual(result.writeStopReason, .saveResultUnknown)
        XCTAssertEqual(calls.close, 2, "1回だけ閉じ直す")
        XCTAssertEqual(calls.open, 0, "古い接続を持ったまま、開き直さない")
        assertConsistent(observed)
        try await assertNextSaveIsRejected(database, reason: .saveResultUnknown)
        XCTAssertEqual(calls.close + calls.open, 2, "再試行を呼ぶまで、閉じる処理・開く処理は呼ばれない")

        // バックアップを終わらせてから再試行する
        // sqlite3_backup_finish は直前の sqlite3_backup_step のエラーを返す（公式ドキュメント）。戻り値は記録だけにする
        let finishCode = sqlite3_backup_finish(backup)
        print("DB-009-4c：sqlite3_backup_finish の結果 = \(finishCode)")
        backup = nil
        XCTAssertEqual(sqlite3_close(destination), SQLITE_OK)
        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))
        XCTAssertEqual(retried.outcome, .notCommitted(.confirmedAfterReopen(stage: .changes, code: 2067)))
        XCTAssertNil(retried.recoveryFailure)
        XCTAssertNil(retried.writeStopReason, "判定でき、読み直しが成功して書き込みが再開する")
        XCTAssertEqual(calls.close, 3)
        XCTAssertEqual(calls.open, 1)
        assertConsistent(observed)
        XCTAssertEqual(try stored(), before, "閉じたときに未確定の変更が取り消された")
        XCTAssertEqual(loaded(retried), before)
    }

    func testDB009_4d_InjectedBusyOnFirstCloseIsRetriedOnce() async throws {
        let calls = Calls()
        let observed = Observed()
        var operations = Self.failingRollback(observed)
        var closeCount = 0
        operations.close = { connection in
            closeCount += 1
            // 1回目だけ、本物の sqlite3_close() を呼ばずに SQLITE_BUSY を返す（接続は実際に開いたまま）
            let code = closeCount == 1 ? SQLITE_BUSY : connection.close()
            observed.closeResults.append((code, connection.isOpen))
            return code
        }
        let database = try makeDatabase(setUp: Self.setUpSalt, operations: Self.counting(calls, operations))
        let before = try stored()

        let result = await database.save(changes: Self.failingChanges, reload: Self.read)

        XCTAssertEqual(observed.closeResults.map(\.code), [SQLITE_BUSY, SQLITE_OK], "1回だけ閉じ直して閉じられる")
        assertConsistent(observed)
        XCTAssertEqual(calls.open, 1)
        XCTAssertEqual(result.outcome, .notCommitted(.confirmedAfterReopen(stage: .changes, code: 2067)))
        XCTAssertEqual(try stored(), before)
    }

    // MARK: - DB-009-5 ⑥から⑦に進む経路【注入】

    func testDB009_5a_InjectedReopenFailureStopsWritesUntilRetry() async throws {
        let calls = Calls()
        var failOpen = true
        var operations = Self.committingThenFailing()
        operations.open = { path in
            if failOpen { throw InjectedFailure() }
            return try DatabaseOperations.live.open(path)
        }
        let database = try makeDatabase(operations: Self.counting(calls, operations))

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(result.outcome, .unknown, "成功とも未保存とも判定しない")
        XCTAssertEqual(result.recoveryFailure, .reopenFailed)
        XCTAssertEqual(result.writeStopReason, .saveResultUnknown)
        guard case .notAttempted = result.reload else { return XCTFail("読み直さない") }
        try await assertNextSaveIsRejected(database, reason: .saveResultUnknown)
        XCTAssertEqual(calls.close, 1)
        XCTAssertEqual(calls.open, 1, "再試行を呼ぶまで、開く処理は呼ばれない")

        failOpen = false
        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))
        XCTAssertEqual(retried.outcome, .committed, "再試行で判定できる")
        XCTAssertNil(retried.recoveryFailure)
        XCTAssertNil(retried.writeStopReason, "読み直しが成功して書き込みが再開する")
        XCTAssertEqual(calls.close, 1, "古い接続は閉じ終わっているため、閉じ直さない")
        XCTAssertEqual(calls.open, 2)
        let expected = Snapshot(seasonings: ["塩"], revision: "1")
        XCTAssertEqual(loaded(retried), expected)
        XCTAssertEqual(try stored(), expected)

        let next = await database.save(changes: Self.insertSeasoning("醤油"), reload: Self.read)
        XCTAssertEqual(next.outcome, .committed)
    }

    // 外からの変更の再現：開き直す直前に、別の接続で user_version を変える（構成の確認は本物）
    func testDB009_5b_InjectedSchemaChangeBeforeReopenIsSchemaInvalid() async throws {
        let calls = Calls()
        var modifyBeforeOpen = true
        var operations = Self.committingThenFailing()
        let modify = { try self.modifyStored("PRAGMA user_version = 2") }
        operations.open = { path in
            if modifyBeforeOpen { try modify() }
            return try DatabaseOperations.live.open(path)
        }
        let database = try makeDatabase(operations: Self.counting(calls, operations))

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(result.outcome, .unknown)
        XCTAssertEqual(result.recoveryFailure, .schemaInvalid)
        XCTAssertEqual(result.writeStopReason, .saveResultUnknown)
        try await assertNextSaveIsRejected(database, reason: .saveResultUnknown)

        // 元に戻してから再試行する
        modifyBeforeOpen = false
        try modifyStored("PRAGMA user_version = 1")
        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))
        XCTAssertEqual(retried.outcome, .committed)
        XCTAssertNil(retried.writeStopReason)
        XCTAssertEqual(calls.close, 1, "構成の確認に失敗した新しい接続は持たないため、再試行で閉じる接続はない")
        XCTAssertEqual(calls.open, 2)
        XCTAssertEqual(loaded(retried), Snapshot(seasonings: ["塩"], revision: "1"))
    }

    // 外からの変更の再現：開き直す直前に、別の接続で revision の行を消す
    func testDB009_5c_InjectedMissingRevisionBeforeReopenIsRevisionUnreadable() async throws {
        let calls = Calls()
        var modifyBeforeOpen = true
        var operations = Self.committingThenFailing()
        let modify = { try self.modifyStored("DELETE FROM meta WHERE key = 'revision'") }
        operations.open = { path in
            if modifyBeforeOpen { try modify() }
            return try DatabaseOperations.live.open(path)
        }
        let database = try makeDatabase(operations: Self.counting(calls, operations))

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(result.outcome, .unknown)
        XCTAssertEqual(result.recoveryFailure, .revisionUnreadable)
        XCTAssertEqual(result.writeStopReason, .saveResultUnknown)
        try await assertNextSaveIsRejected(database, reason: .saveResultUnknown)

        // 行を戻してから再試行する（新しい接続を持っているため、閉じて開き直す）
        modifyBeforeOpen = false
        try modifyStored("INSERT INTO meta (key, value) VALUES ('revision', 1)")
        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))
        XCTAssertEqual(retried.outcome, .committed)
        XCTAssertNil(retried.writeStopReason)
        XCTAssertEqual(calls.close, 2)
        XCTAssertEqual(calls.open, 2)
        XCTAssertEqual(loaded(retried), Snapshot(seasonings: ["塩"], revision: "1"))
    }

    // 外からの変更の再現：開き直す直前に、別の接続で revision を保存前とも保存前＋1とも違う値にする
    func testDB009_5d_InjectedUnexpectedRevisionIsNotClearedByRetry() async throws {
        let calls = Calls()
        var operations = Self.committingThenFailing()
        var modified = false
        let modify = { try self.modifyStored("UPDATE meta SET value = 5 WHERE key = 'revision'") }
        operations.open = { path in
            if !modified { try modify(); modified = true }
            return try DatabaseOperations.live.open(path)
        }
        let database = try makeDatabase(operations: Self.counting(calls, operations))

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(result.outcome, .unknown, "保存の結果を決めつけない")
        XCTAssertEqual(result.recoveryFailure, .revisionUnexpected(5))
        XCTAssertEqual(result.writeStopReason, .saveResultUnknown)

        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))
        XCTAssertEqual(retried.outcome, .unknown, "再試行しても同じ判定になる")
        XCTAssertEqual(retried.recoveryFailure, .revisionUnexpected(5))
        XCTAssertEqual(retried.writeStopReason, .saveResultUnknown, "通常の再試行では解除しない")
        XCTAssertEqual(calls.close, 2)
        XCTAssertEqual(calls.open, 2)
        try await assertNextSaveIsRejected(database, reason: .saveResultUnknown)
    }

    func testDB009_5e_InjectedReloadFailureAfterJudgementIsReloadFailed() async throws {
        let database = try makeDatabase(operations: Self.committingThenFailing())

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: { _ -> Snapshot in throw ReloadFailure() })

        XCTAssertEqual(result.outcome, .committed, "⑥で判定した保存の結果が返る")
        guard case .failed = result.reload else { return XCTFail("読み直しの失敗が返る") }
        XCTAssertEqual(result.writeStopReason, .reloadFailed, "saveResultUnknown ではない")
        XCTAssertNil(result.recoveryFailure)
    }

    // MARK: - DB-009-8b 変更の処理がエラーを返さずに終わったのにトランザクションが終わっている

    func testDB009_8b_ChangesSwallowingRollbackErrorIsJudgedAfterReopen() async throws {
        let calls = Calls()
        let database = try makeDatabase(setUp: """
            CREATE TRIGGER test_raise_rollback BEFORE INSERT ON seasoning WHEN NEW.seasoning_name = '禁止'
            BEGIN SELECT RAISE(ROLLBACK, 'test rollback'); END
            """, operations: Self.counting(calls))
        let before = try stored()

        let result = await database.save(changes: { connection in
            try Self.insertSeasoning("醤油")(connection)
            // RAISE(ROLLBACK) のエラーを受け止め、エラーを返さずに終わる
            XCTAssertThrowsError(try Self.insertSeasoning("禁止")(connection))
        }, reload: Self.read)

        XCTAssertEqual(result.outcome, .notCommitted(.confirmedAfterReopen(stage: .changes, code: nil)))
        XCTAssertEqual(calls.close, 1)
        XCTAssertEqual(calls.open, 1)
        XCTAssertEqual(try stored(), before)
        XCTAssertEqual(loaded(result), before)
    }

    // MARK: - DB-009-10 reloadFailed からの再試行

    func testDB009_10a_RetryAfterReloadFailureResumesWrites() async throws {
        let calls = Calls()
        let database = try makeDatabase(operations: Self.counting(calls))
        var changesCalls = 0
        var reloads = 0
        let reload: (SQLiteConnection) throws -> Snapshot = { connection in
            reloads += 1
            if reloads == 1 { throw ReloadFailure() }
            return try Self.read(connection)
        }

        let result = await database.save(changes: { connection in
            changesCalls += 1
            try Self.insertSeasoning("塩")(connection)
        }, reload: reload)
        XCTAssertEqual(result.writeStopReason, .reloadFailed)

        let retried = try await XCTUnwrapAsync(await database.retry(reload: reload))
        XCTAssertEqual(retried.outcome, .committed, "判定した保存の結果は変わらない")
        XCTAssertNil(retried.recoveryFailure)
        XCTAssertNil(retried.writeStopReason, "読み直しが成功して書き込みが再開する")
        XCTAssertEqual(loaded(retried), Snapshot(seasonings: ["塩"], revision: "1"))
        XCTAssertEqual(changesCalls, 1, "再試行の中で変更の処理は呼ばれない")
        XCTAssertEqual(calls.close + calls.open, 0, "接続が健全なため、閉じて開き直さない")

        let nothing = await database.retry(reload: reload)
        XCTAssertNil(nothing, "書き込みを止めていなければ、再試行の対象がない")
        let next = await database.save(changes: Self.insertSeasoning("醤油"), reload: Self.read)
        XCTAssertEqual(next.outcome, .committed)
    }

    func testDB009_10b_RetryAfterReloadLeftTransactionOpenReconnects() async throws {
        let calls = Calls()
        let database = try makeDatabase(operations: Self.counting(calls))

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: { connection -> Snapshot in
            try connection.execute("BEGIN")
            return try Self.read(connection)
        })
        guard case let .failed(error) = result.reload else { return XCTFail("読み直しの失敗になる") }
        XCTAssertTrue(error is ReloadLeftTransactionOpen)
        XCTAssertEqual(result.writeStopReason, .reloadFailed)

        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))
        XCTAssertEqual(calls.close, 1, "その接続を通常の処理に戻さず、閉じる")
        XCTAssertEqual(calls.open, 1, "開き直す")
        XCTAssertEqual(retried.outcome, .committed)
        XCTAssertNil(retried.writeStopReason)
        XCTAssertEqual(loaded(retried), Snapshot(seasonings: ["塩"], revision: "1"))
    }

    // 外からの変更の再現：reloadFailed のあと、再試行の前に別の接続で revision を書き換える
    func testDB009_10c_RetryWithRevisionMismatchKeepsOutcomeAndStaysStopped() async throws {
        let database = try makeDatabase()
        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: { _ -> Snapshot in throw ReloadFailure() })
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(result.writeStopReason, .reloadFailed)

        try modifyStored("UPDATE meta SET value = 7 WHERE key = 'revision'")
        let retried = try await XCTUnwrapAsync(await database.retry(reload: Self.read))

        XCTAssertEqual(retried.recoveryFailure, .revisionMismatch(expected: 1, actual: 7))
        XCTAssertEqual(retried.outcome, .committed, "元の保存の結果は変わらない")
        XCTAssertEqual(retried.writeStopReason, .reloadFailed, "reloadFailed のまま止まる")
        guard case .notAttempted = retried.reload else { return XCTFail("読み直さない") }
        try await assertNextSaveIsRejected(database, reason: .reloadFailed)
    }

    func testDB009_10d_RetryWithReloadFailingAgainStaysStopped() async throws {
        let database = try makeDatabase(setUp: Self.setUpSalt)
        let failingReload: (SQLiteConnection) throws -> Snapshot = { _ in throw ReloadFailure() }
        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: failingReload)
        XCTAssertEqual(result.outcome, .notCommitted(.rolledBack(stage: .changes, code: 2067)))

        let retried = try await XCTUnwrapAsync(await database.retry(reload: failingReload))

        XCTAssertEqual(retried.outcome, .notCommitted(.rolledBack(stage: .changes, code: 2067)), "元の保存の結果は変わらない")
        guard case .failed = retried.reload else { return XCTFail("読み直しの失敗が返る") }
        XCTAssertEqual(retried.writeStopReason, .reloadFailed)
        try await assertNextSaveIsRejected(database, reason: .reloadFailed)
    }

    // MARK: - DB-009-11 確定の処理が成功を返したのにトランザクションが続く【注入】

    func testDB009_11_InjectedCommitReturningWithoutCommittingIsJudgedAfterReopen() async throws {
        let calls = Calls()
        let observed = Observed()
        var operations = DatabaseOperations.live
        operations.commit = { connection in
            // 何もせずに成功を返す（トランザクションは実際に続いたまま）
            observed.inTransactionAtInjection.append(Self.isInTransaction(connection))
        }
        let database = try makeDatabase(operations: Self.counting(calls, Self.recordingClose(observed, operations)))
        let before = try stored()

        let result = await database.save(changes: Self.insertSeasoning("塩"), reload: Self.read)

        XCTAssertEqual(observed.inTransactionAtInjection, [true], "commit の注入のとき、実際にトランザクションが続いていた")
        XCTAssertEqual(result.outcome, .notCommitted(.confirmedAfterReopen(stage: .commit, code: nil)), "戻り値を信用せず⑥で判定する")
        XCTAssertEqual(calls.close, 1)
        XCTAssertEqual(calls.open, 1)
        assertConsistent(observed)
        XCTAssertEqual(try stored(), before, "別の接続で読んだ保存先に、未確定の変更が残っていない")
        XCTAssertEqual(loaded(result), before)
    }

    // MARK: - DB-009-12 終了していないSQL文が残った接続での保存

    func testDB009_12_OutstandingStatementRejectsSaveUntilFinalized() async throws {
        let database = try makeDatabase()
        var leaked: OpaquePointer?

        // 読み直しの処理でSQL文を準備し、終了させずに残す。①で拒まれるため Database は終了させず、テストの側で1回だけ終了させる
        let first = await database.save(changes: Self.insertSeasoning("塩"), reload: { connection -> Snapshot in
            XCTAssertEqual(sqlite3_prepare_v2(connection.handle, "SELECT 1", -1, &leaked, nil), SQLITE_OK)
            return try Self.read(connection)
        })
        XCTAssertEqual(first.outcome, .committed)
        XCTAssertNotNil(leaked)

        var calls = 0
        let rejected = await database.save(changes: { _ in calls += 1 }, reload: Self.read)
        XCTAssertEqual(rejected.outcome, .notCommitted(.rejectedBeforeStart(.statementsOutstanding)))
        XCTAssertEqual(calls, 0, "変更の処理は呼ばれない")
        XCTAssertNil(rejected.writeStopReason, "書き込みの停止の状態は変わらない")
        XCTAssertEqual(try stored(), Snapshot(seasonings: ["塩"], revision: "1"))

        XCTAssertEqual(sqlite3_finalize(leaked), SQLITE_OK)
        leaked = nil
        let next = await database.save(changes: Self.insertSeasoning("醤油"), reload: Self.read)
        XCTAssertEqual(next.outcome, .committed, "SQL文を終了させたあとの保存は成功する")
        XCTAssertEqual(try stored(), Snapshot(seasonings: ["塩", "醤油"], revision: "2"))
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

// async の値を取り出す（XCTUnwrap は async の式を受け取れないため）
private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}
