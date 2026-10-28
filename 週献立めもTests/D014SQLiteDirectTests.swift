//
//  D014SQLiteDirectTests.swift
//  週献立めも
//
//  D-014：保存方式の代替案 E（SQLiteを直接使い、トランザクションを自分で管理する）の診断テスト
//  test-design D-014、technical-design 4.1・4.2・4.4
//
//  保存の仕組みはこのテストの中だけで試作する。アプリ本体には組み込まない。
//  D-014-1（正常）、D-014-2（RAISE(ROLLBACK)）、D-014-3（RAISE(ABORT)）、D-014-4（RAISE(FAIL)）、D-014-5（SQLITE_INTERRUPT）、D-014-6（SQLITE_FULL）、D-014-7（COMMIT の失敗）を実装している。
//
//  診断テスト。通常のユニットテストの実行ではスキップする。実行するときは環境変数 RUN_D014_DIAGNOSTICS=1 を渡す
//  （xcodebuild では TEST_RUNNER_RUN_D014_DIAGNOSTICS=1 を付けて実行する）。-only-testing で1件ずつ実行する。
//  使うのはシミュレーター内の一時ディレクトリにある使い捨てのデータベースだけで、アプリのデータには触れない。
//

import XCTest
import SQLite3

// MARK: - 試作：SQLiteを直接使う保存（テスト専用）

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// 1回の保存に含める変更
private enum D014Change {
    case update(label: String, value: String)
    case delete(label: String)
    case insert(label: String, value: String)
}

// トランザクションの状態（sqlite3_get_autocommit と sqlite3_txn_state の結果）
private struct D014TransactionState: CustomStringConvertible {
    let autocommit: Int32
    let txnState: Int32

    var description: String {
        let state: String
        switch txnState {
        case SQLITE_TXN_NONE: state = "NONE"
        case SQLITE_TXN_READ: state = "READ"
        case SQLITE_TXN_WRITE: state = "WRITE"
        default: state = "\(txnState)"
        }
        return "autocommit=\(autocommit) txn_state=\(state)"
    }
}

// 保存の結果。失敗した場合は、どの段階で失敗したか、エラー直後のトランザクションの状態、ROLLBACK の結果を持つ
private struct D014SaveResult {
    var succeeded: Bool
    var failedStep: String?
    var errorCode: Int32?
    var errorMessage: String?
    var stateAfterError: D014TransactionState?
    var rollbackResult: String?
    var stateBeforeCommit: D014TransactionState?
    var stateAfterCommit: D014TransactionState?
}

private final class D014Store {
    private var db: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "開けませんでした"
            sqlite3_close(db)
            throw NSError(domain: "D014", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    deinit {
        sqlite3_progress_handler(db, 0, nil, nil)
        sqlite3_close(db)
    }

    // D-014-5：sqlite3_progress_handler で、準備したあとの最初の進行状況の呼び出しで一度だけ中断させる。
    // 中断を返したらすぐに準備を解く（そのあとの ROLLBACK まで中断しないため）。
    private var interruptArmed = false
    private(set) var interruptCount = 0

    func installInterruptHandler() {
        sqlite3_progress_handler(db, 1, { context in
            let store = Unmanaged<D014Store>.fromOpaque(context!).takeUnretainedValue()
            guard store.interruptArmed else { return 0 }
            store.interruptArmed = false
            store.interruptCount += 1
            return 1
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    func armInterrupt() {
        interruptArmed = true
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "D014", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    // 確認用：この接続で PRAGMA の値を読む（D-014-6）
    func pragma(_ name: String) -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(name)", -1, &statement, nil) == SQLITE_OK else {
            return "読み取れませんでした: \(String(cString: sqlite3_errmsg(db)))"
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return "値なし" }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL"
    }

    // 確認用：保存の処理とは別に、この接続で ROLLBACK を呼び、その結果と呼んだあとの状態を返す
    func probeRollback() -> String {
        let code = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        let outcome = code == SQLITE_OK
            ? "成功"
            : "失敗: code=\(sqlite3_extended_errcode(db)) \(String(cString: sqlite3_errmsg(db)))"
        return "\(outcome)（呼んだあと: \(transactionState)）"
    }

    var transactionState: D014TransactionState {
        D014TransactionState(autocommit: sqlite3_get_autocommit(db), txnState: sqlite3_txn_state(db, nil))
    }

    // 変更をまとめて保存する。BEGIN IMMEDIATE で開始し、最初のエラーで以後のSQLを実行しない。
    // エラーのあとはトランザクションが続いているかを記録し、続いていれば ROLLBACK する（ROLLBACK 自体の結果も記録する）。
    // beforeCommit は、COMMIT の直前に呼ぶ（テストで、COMMIT 前の状態を別の接続から確認するため）。
    // beforeChange は、各変更を実行する直前に変更の番号（0から）で呼ぶ（テストで、中断のタイミングを決めるため）。
    func save(
        _ changes: [D014Change], beforeCommit: () -> Void = {}, beforeChange: (Int) -> Void = { _ in }
    ) -> D014SaveResult {
        var result = D014SaveResult(succeeded: false)

        if sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) != SQLITE_OK {
            return fail(&result, step: "BEGIN IMMEDIATE")
        }
        for (index, change) in changes.enumerated() {
            beforeChange(index)
            if !run(change) {
                return fail(&result, step: "変更\(index + 1)（\(change)）")
            }
        }
        result.stateBeforeCommit = transactionState
        beforeCommit()
        if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK {
            return fail(&result, step: "COMMIT")
        }
        result.stateAfterCommit = transactionState
        result.succeeded = true
        return result
    }

    private func fail(_ result: inout D014SaveResult, step: String) -> D014SaveResult {
        result.failedStep = step
        result.errorCode = sqlite3_extended_errcode(db)
        result.errorMessage = String(cString: sqlite3_errmsg(db))
        let state = transactionState
        result.stateAfterError = state
        if state.autocommit == 0 {
            if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK {
                result.rollbackResult = "ROLLBACK 成功（\(transactionState)）"
            } else {
                result.rollbackResult = "ROLLBACK 失敗: code=\(sqlite3_extended_errcode(db)) \(String(cString: sqlite3_errmsg(db)))（\(transactionState)）"
            }
        } else {
            result.rollbackResult = "トランザクションはすでに終わっていたため ROLLBACK しなかった"
        }
        return result
    }

    private func run(_ change: D014Change) -> Bool {
        let sql: String
        let bindings: [String]
        switch change {
        case let .update(label, value):
            sql = "UPDATE record SET value = ? WHERE label = ?"
            bindings = [value, label]
        case let .delete(label):
            sql = "DELETE FROM record WHERE label = ?"
            bindings = [label]
        case let .insert(label, value):
            sql = "INSERT INTO record (label, value) VALUES (?, ?)"
            bindings = [label, value]
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, sqliteTransient)
        }
        return sqlite3_step(statement) == SQLITE_DONE
    }
}

// テストの中で用意する「画面の状態」（メモリ上のデータの写し）。保存が成功してから入れ替える
private struct D014ScreenState {
    var records: [String: String]

    func applying(_ changes: [D014Change]) -> D014ScreenState {
        var copy = records
        for change in changes {
            switch change {
            case let .update(label, value): copy[label] = value
            case let .delete(label): copy[label] = nil
            case let .insert(label, value): copy[label] = value
            }
        }
        return D014ScreenState(records: copy)
    }

    var sorted: [String] { records.map { "\($0.key)=\($0.value)" }.sorted() }
}

// MARK: - テスト

final class D014SQLiteDirectTests: XCTestCase {

    private var storeDirectory: URL!
    private var lines: [String] = []

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["RUN_D014_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("D-014の診断テスト（RUN_D014_DIAGNOSTICS=1 のときだけ、1件ずつ実行する）")
        }
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D014-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        lines = []
    }

    // 使い捨てのデータベースはテスト終了後も削除しない（ほかの診断テストと同じ。確認のため残す）。

    private func log(_ line: String) {
        print(line)
        lines.append(line)
    }

    private func attach() {
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // 別の接続で保存先を直接読む
    private func readFromOtherConnection(_ url: URL) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return ["SQLite: 開けませんでした"]
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT label, value FROM record ORDER BY label", -1, &statement, nil) == SQLITE_OK else {
            return ["SQLite: 読み取れませんでした: \(String(cString: sqlite3_errmsg(db)))"]
        }
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let label = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL"
            let value = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "NULL"
            rows.append("\(label)=\(value)")
            code = sqlite3_step(statement)
        }
        // 読み取りの途中のエラーを、正常に読み終えた場合と区別する（判定で必ず不一致になる）
        if code != SQLITE_DONE {
            rows.append("SQLite: 読み取りエラー: code=\(sqlite3_extended_errcode(db)) \(String(cString: sqlite3_errmsg(db)))")
        }
        return rows
    }

    // 初期データ（A、B）を作る
    private func makeStore(_ url: URL) throws -> D014Store {
        let store = try D014Store(url: url)
        try store.execute("CREATE TABLE record (label TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try store.execute("INSERT INTO record (label, value) VALUES ('A', 'initial'), ('B', 'initial')")
        return store
    }

    // MARK: D-014-1 正常

    func testD014_1_NormalSave() throws {
        let url = storeDirectory.appendingPathComponent("d014-1.sqlite")
        log("[D-014-1 E：SQLite直接・正常]")
        log("STORE_PATH: \(url.path)")
        let store = try makeStore(url)
        let initial = ["A=initial", "B=initial"]
        var screen = D014ScreenState(records: ["A": "initial", "B": "initial"])
        log("初期データ（別の接続）: \(readFromOtherConnection(url))")
        XCTAssertEqual(readFromOtherConnection(url), initial, "検証の前提：初期データ")

        let changes: [D014Change] = [
            .update(label: "A", value: "changed"),
            .delete(label: "B"),
            .insert(label: "C", value: "inserted"),
        ]
        log("変更: A更新・B削除・C挿入 を1回の保存で行う")

        var visibleBeforeCommit: [String] = []
        let result = store.save(changes) {
            // COMMIT の直前：別の接続からは、まだ変更が見えないはず（1つのトランザクションにまとまっていることの確認）
            visibleBeforeCommit = self.readFromOtherConnection(url)
        }
        log("COMMIT直前のトランザクションの状態: \(result.stateBeforeCommit.map { "\($0)" } ?? "記録なし")")
        log("COMMIT直前に別の接続から見えた内容: \(visibleBeforeCommit)")
        log("保存の結果: \(result.succeeded ? "成功" : "失敗") 失敗した段階=\(result.failedStep ?? "なし") エラー=\(result.errorCode.map { "code=\($0) \(result.errorMessage ?? "")" } ?? "なし")")
        log("COMMIT後のトランザクションの状態: \(result.stateAfterCommit.map { "\($0)" } ?? "記録なし")")

        // 画面の状態は、保存が成功してから入れ替える
        if result.succeeded {
            screen = screen.applying(changes)
        }
        let disk = readFromOtherConnection(url)
        log("保存後（別の接続）: \(disk)")
        log("画面の状態: \(screen.sorted)")
        attach()

        let expected = ["A=changed", "C=inserted"]
        XCTAssertTrue(result.succeeded, "保存が成功する")
        XCTAssertEqual(result.stateBeforeCommit?.autocommit, 0, "COMMIT直前はトランザクションの中にいる")
        XCTAssertEqual(result.stateBeforeCommit?.txnState, SQLITE_TXN_WRITE, "COMMIT直前は書き込みトランザクション")
        XCTAssertEqual(visibleBeforeCommit, initial, "COMMIT直前には、別の接続から変更が見えない")
        XCTAssertEqual(result.stateAfterCommit?.autocommit, 1, "COMMIT後はトランザクションが終わっている")
        XCTAssertEqual(disk, expected, "COMMIT後、別の接続から変更がすべて見える")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")
    }

    // MARK: 失敗するケースの共通の手順（D-014-2 以降）

    private static let baseChanges: [D014Change] = [
        .update(label: "A", value: "changed"),
        .delete(label: "B"),
        .insert(label: "C", value: "inserted"),
    ]
    private static let initialRecords = ["A=initial", "B=initial"]
    private static let afterRetry = ["A=changed", "C=inserted"]

    // 初期データにトリガーなどを仕込み、基本の操作のあとに失敗の原因となる変更を加えてまとめて保存する。
    // 「ROLLBACK を呼べたか」と「保存先が実際に変更前の状態に戻っているか」を分けて記録・判定する。
    // やり直しは、同じ接続で基本の操作だけを保存する（トリガーは値が boom のときだけ働くため、原因を取り除いたことになる）。
    // probeExtraRollback：失敗の処理のあと、確認のために同じ接続で ROLLBACK をもう一度呼び、結果を記録する（判定には使わない）
    private func runFailureCase(
        _ title: String, file: String, setupSQL: String, failingChange: D014Change, probeExtraRollback: Bool = false
    ) throws {
        let url = storeDirectory.appendingPathComponent(file)
        log("[\(title)]")
        log("STORE_PATH: \(url.path)")
        let store = try makeStore(url)
        try store.execute(setupSQL)
        log("SQLiteの変更: \(setupSQL)")
        var screen = D014ScreenState(records: ["A": "initial", "B": "initial"])
        XCTAssertEqual(readFromOtherConnection(url), Self.initialRecords, "検証の前提：初期データ")

        let changes = Self.baseChanges + [failingChange]
        log("変更: A更新・B削除・C挿入＋\(failingChange) を1回の保存で行う")
        let result = store.save(changes)
        log("(a) 保存の結果: \(result.succeeded ? "成功" : "失敗") 失敗した段階=\(result.failedStep ?? "なし") エラー=\(result.errorCode.map { "code=\($0) \(result.errorMessage ?? "")" } ?? "なし")")
        log("(b) エラー直後のトランザクションの状態: \(result.stateAfterError.map { "\($0)" } ?? "記録なし")")
        log("(b) ROLLBACK の結果: \(result.rollbackResult ?? "記録なし")")
        log("    ROLLBACK 後の接続の状態: \(store.transactionState)")

        guard !result.succeeded else {
            log("結果: 保存の失敗を起こせなかったため未検証")
            attach()
            throw XCTSkip("\(title)：保存の失敗を起こせなかったため未検証")
        }
        // fail の処理が記録項目を埋めていること（このケースで初めて実行される）
        XCTAssertNotNil(result.errorCode, "記録：エラーコード")
        XCTAssertNotNil(result.stateAfterError, "記録：エラー直後のトランザクションの状態")
        XCTAssertNotNil(result.rollbackResult, "記録：ROLLBACK の結果")
        XCTAssertEqual(store.transactionState.autocommit, 1, "失敗の処理のあと、接続はトランザクションの外にいる")

        if probeExtraRollback {
            // 確認用：終わったトランザクションに対して ROLLBACK をもう一度呼ぶ（保存の処理とは別。結果は記録のみ）
            log("(b) 追加の ROLLBACK（確認用）: \(store.probeRollback())")
            XCTAssertEqual(store.transactionState.autocommit, 1, "追加の ROLLBACK のあとも、接続はトランザクションの外にいる")
        }

        // 画面の状態は保存が失敗したので入れ替えない。保存先は別の接続で直接確認する
        let disk = readFromOtherConnection(url)
        log("(c) 失敗後の保存先（別の接続）: \(disk)")
        log("(c) 失敗後の画面の状態: \(screen.sorted)")
        XCTAssertEqual(disk, Self.initialRecords, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")

        // やり直し：基本の操作だけを保存する
        let retry = store.save(Self.baseChanges)
        if retry.succeeded {
            screen = screen.applying(Self.baseChanges)
        }
        let diskAfterRetry = readFromOtherConnection(url)
        log("(5) やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorCode.map { "code=\($0) \(retry.errorMessage ?? "")" } ?? "なし")")
        log("(5) やり直し後の保存先（別の接続）: \(diskAfterRetry)")
        log("(5) やり直し後の画面の状態: \(screen.sorted)")
        attach()
        XCTAssertTrue(retry.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(diskAfterRetry, Self.afterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, diskAfterRetry, "(5) 画面の状態と保存データが一致する")
    }

    // MARK: D-014-2 RAISE(ROLLBACK)

    func testD014_2_TriggerRaiseRollback() throws {
        try runFailureCase(
            "D-014-2 E：SQLite直接・トリガー BEFORE INSERT RAISE(ROLLBACK)", file: "d014-2.sqlite",
            setupSQL: "CREATE TRIGGER d014_rollback BEFORE INSERT ON record WHEN NEW.value = 'boom' BEGIN SELECT RAISE(ROLLBACK, 'D014 intentional failure'); END",
            failingChange: .insert(label: "E", value: "boom"),
            probeExtraRollback: true
        )
    }

    // MARK: D-014-3 RAISE(ABORT)

    func testD014_3_TriggerRaiseAbort() throws {
        try runFailureCase(
            "D-014-3 E：SQLite直接・トリガー BEFORE INSERT RAISE(ABORT)", file: "d014-3.sqlite",
            setupSQL: "CREATE TRIGGER d014_abort BEFORE INSERT ON record WHEN NEW.value = 'boom' BEGIN SELECT RAISE(ABORT, 'D014 intentional failure'); END",
            failingChange: .insert(label: "E", value: "boom")
        )
    }

    // MARK: D-014-4 RAISE(FAIL)

    func testD014_4_TriggerRaiseFail() throws {
        try runFailureCase(
            "D-014-4 E：SQLite直接・トリガー BEFORE INSERT RAISE(FAIL)", file: "d014-4.sqlite",
            setupSQL: "CREATE TRIGGER d014_fail BEFORE INSERT ON record WHEN NEW.value = 'boom' BEGIN SELECT RAISE(FAIL, 'D014 intentional failure'); END",
            failingChange: .insert(label: "E", value: "boom")
        )
    }

    // MARK: D-014-5 SQLITE_INTERRUPT

    // 基本の操作（A更新・B削除・C挿入）のうち、3番目の C の挿入の直前に中断を準備し、
    // 明示的なトランザクションの中の INSERT を sqlite3_progress_handler で中断させる。
    func testD014_5_Interrupt() throws {
        let url = storeDirectory.appendingPathComponent("d014-5.sqlite")
        log("[D-014-5 E：SQLite直接・SQLITE_INTERRUPT（sqlite3_progress_handler）]")
        log("STORE_PATH: \(url.path)")
        let store = try makeStore(url)
        store.installInterruptHandler()
        var screen = D014ScreenState(records: ["A": "initial", "B": "initial"])
        XCTAssertEqual(readFromOtherConnection(url), Self.initialRecords, "検証の前提：初期データ")

        log("変更: A更新・B削除・C挿入 を1回の保存で行い、3番目（C の挿入）の直前に中断を準備する")
        let result = store.save(Self.baseChanges, beforeChange: { index in
            if index == 2 { store.armInterrupt() }
        })
        log("    中断を返した回数: \(store.interruptCount)")
        log("(a) 保存の結果: \(result.succeeded ? "成功" : "失敗") 失敗した段階=\(result.failedStep ?? "なし") エラー=\(result.errorCode.map { "code=\($0) \(result.errorMessage ?? "")" } ?? "なし")")
        log("(b) エラー直後のトランザクションの状態: \(result.stateAfterError.map { "\($0)" } ?? "記録なし")")
        log("(b) ROLLBACK の結果: \(result.rollbackResult ?? "記録なし")")
        log("    ROLLBACK 後の接続の状態: \(store.transactionState)")

        guard !result.succeeded else {
            log("結果: 中断を起こせなかったため未検証")
            attach()
            throw XCTSkip("D-014-5：中断を起こせなかったため未検証")
        }
        XCTAssertEqual(store.interruptCount, 1, "中断は一度だけ返した")
        XCTAssertEqual(result.errorCode, SQLITE_INTERRUPT, "SQLITE_INTERRUPT が発生した")
        XCTAssertNotNil(result.stateAfterError, "記録：エラー直後のトランザクションの状態")
        XCTAssertNotNil(result.rollbackResult, "記録：ROLLBACK の結果")
        XCTAssertEqual(store.transactionState.autocommit, 1, "失敗の処理のあと、接続はトランザクションの外にいる")

        let disk = readFromOtherConnection(url)
        log("(c) 失敗後の保存先（別の接続）: \(disk)")
        log("(c) 失敗後の画面の状態: \(screen.sorted)")
        XCTAssertEqual(disk, Self.initialRecords, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")

        // やり直し：中断の準備はしない
        let retry = store.save(Self.baseChanges)
        if retry.succeeded {
            screen = screen.applying(Self.baseChanges)
        }
        let diskAfterRetry = readFromOtherConnection(url)
        log("(5) やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorCode.map { "code=\($0) \(retry.errorMessage ?? "")" } ?? "なし")")
        log("(5) やり直し後の保存先（別の接続）: \(diskAfterRetry)")
        log("(5) やり直し後の画面の状態: \(screen.sorted)")
        log("    やり直しで中断を返した回数（累計）: \(store.interruptCount)")
        attach()
        XCTAssertTrue(retry.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(diskAfterRetry, Self.afterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, diskAfterRetry, "(5) 画面の状態と保存データが一致する")
    }

    // MARK: D-014-7 COMMIT の失敗（遅延させた外部キー制約）

    // record の B を参照する link を、遅延させた外部キー制約（DEFERRABLE INITIALLY DEFERRED）付きで作っておく。
    // 基本の操作の「B の削除」は実行できるが、COMMIT のときに制約違反になる見込み（実測で確認する）。
    // やり直しの前に、原因を取り除くため link の行を削除する（別に確定させる）。
    func testD014_7_CommitFailure() throws {
        let url = storeDirectory.appendingPathComponent("d014-7.sqlite")
        log("[D-014-7 E：SQLite直接・COMMIT の失敗（遅延させた外部キー制約）]")
        log("STORE_PATH: \(url.path)")
        let store = try makeStore(url)
        try store.execute("PRAGMA foreign_keys = ON")
        try store.execute("CREATE TABLE link (id TEXT PRIMARY KEY, record_label TEXT REFERENCES record(label) DEFERRABLE INITIALLY DEFERRED)")
        try store.execute("INSERT INTO link (id, record_label) VALUES ('L1', 'B')")
        log("準備: PRAGMA foreign_keys=\(store.pragma("foreign_keys"))、link（L1→B、DEFERRABLE INITIALLY DEFERRED）を作成")
        log("link（別の接続）: \(readLinks(url))")
        var screen = D014ScreenState(records: ["A": "initial", "B": "initial"])
        XCTAssertEqual(readFromOtherConnection(url), Self.initialRecords, "検証の前提：初期データ")
        XCTAssertEqual(store.pragma("foreign_keys"), "1", "検証の前提：外部キー制約が有効")

        log("変更: A更新・B削除・C挿入 を1回の保存で行う（B は link から参照されている）")
        let result = store.save(Self.baseChanges)
        log("(a) 保存の結果: \(result.succeeded ? "成功" : "失敗") 失敗した段階=\(result.failedStep ?? "なし") エラー=\(result.errorCode.map { "code=\($0) \(result.errorMessage ?? "")" } ?? "なし")")
        log("    COMMIT 直前のトランザクションの状態: \(result.stateBeforeCommit.map { "\($0)" } ?? "記録なし")")
        log("(b) COMMIT 失敗直後のトランザクションの状態: \(result.stateAfterError.map { "\($0)" } ?? "記録なし")")
        log("(b) ROLLBACK の結果: \(result.rollbackResult ?? "記録なし")")
        log("    ROLLBACK 後の接続の状態: \(store.transactionState)")

        guard !result.succeeded, result.failedStep == "COMMIT" else {
            log("結果: COMMIT の失敗を起こせなかったため未検証（\(result.succeeded ? "保存が成功した" : "COMMIT より前の段階で失敗した")）")
            attach()
            throw XCTSkip("D-014-7：COMMIT の失敗を起こせなかったため未検証")
        }
        XCTAssertNotNil(result.stateBeforeCommit, "変更はすべて実行でき、COMMIT まで進んだ")
        XCTAssertNotNil(result.stateAfterError, "記録：COMMIT 失敗直後のトランザクションの状態")
        XCTAssertNotNil(result.rollbackResult, "記録：ROLLBACK の結果")
        XCTAssertEqual(store.transactionState.autocommit, 1, "失敗の処理のあと、接続はトランザクションの外にいる")

        let disk = readFromOtherConnection(url)
        log("(c) 失敗後の保存先（別の接続）: \(disk) link=\(readLinks(url))")
        log("(c) 失敗後の画面の状態: \(screen.sorted)")
        XCTAssertEqual(disk, Self.initialRecords, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(readLinks(url), ["L1→B"], "(3) link も変わっていない")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")

        // やり直し：原因（B を参照する link の行）を取り除いてから、基本の操作だけを保存する
        try store.execute("DELETE FROM link WHERE id = 'L1'")
        log("原因の除去: link の L1 を削除 → link（別の接続）: \(readLinks(url))")
        let retry = store.save(Self.baseChanges)
        if retry.succeeded {
            screen = screen.applying(Self.baseChanges)
        }
        let diskAfterRetry = readFromOtherConnection(url)
        log("(5) やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorCode.map { "code=\($0) \(retry.errorMessage ?? "")" } ?? "なし")")
        log("(5) やり直し後の保存先（別の接続）: \(diskAfterRetry) link=\(readLinks(url))")
        log("(5) やり直し後の画面の状態: \(screen.sorted)")
        attach()
        XCTAssertTrue(retry.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(diskAfterRetry, Self.afterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, diskAfterRetry, "(5) 画面の状態と保存データが一致する")
    }

    // 別の接続で link を直接読む（D-014-7）
    private func readLinks(_ url: URL) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return ["SQLite: 開けませんでした"]
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, record_label FROM link ORDER BY id", -1, &statement, nil) == SQLITE_OK else {
            return ["SQLite: 読み取れませんでした: \(String(cString: sqlite3_errmsg(db)))"]
        }
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let id = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL"
            let label = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "NULL"
            rows.append("\(id)→\(label)")
            code = sqlite3_step(statement)
        }
        // 読み取りの途中のエラーを、正常に読み終えた場合と区別する（判定で必ず不一致になる）
        if code != SQLITE_DONE {
            rows.append("SQLite: 読み取りエラー: code=\(sqlite3_extended_errcode(db)) \(String(cString: sqlite3_errmsg(db)))")
        }
        return rows
    }

    // MARK: D-014-6 SQLITE_FULL（探索的・優先度低）

    // 使い捨てのデータベースで PRAGMA max_page_count を現在のページ数にして、大きなデータの挿入で SQLITE_FULL を起こせるかを確認する。
    // 起こせなければ「未検証」として終える（別の方法に切り替えない）。
    // max_page_count による容量不足は、実際の端末のストレージ不足を完全に再現したものではない。
    func testD014_6_DatabaseFull() throws {
        let url = storeDirectory.appendingPathComponent("d014-6.sqlite")
        log("[D-014-6 E：SQLite直接・SQLITE_FULL（PRAGMA max_page_count）]")
        log("STORE_PATH: \(url.path)")
        let store = try makeStore(url)
        var screen = D014ScreenState(records: ["A": "initial", "B": "initial"])
        XCTAssertEqual(readFromOtherConnection(url), Self.initialRecords, "検証の前提：初期データ")

        let pageCount = store.pragma("page_count")
        log("現在のページ数: page_count=\(pageCount) page_size=\(store.pragma("page_size")) 変更前の max_page_count=\(store.pragma("max_page_count"))")
        log("PRAGMA max_page_count = \(pageCount) の結果: \(store.pragma("max_page_count = \(pageCount)"))")
        log("設定後の max_page_count（同じ接続）: \(store.pragma("max_page_count"))")

        let large = String(repeating: "x", count: 200_000)
        let changes = Self.baseChanges + [.insert(label: "E", value: large)]
        log("変更: A更新・B削除・C挿入＋約200KBのデータ E の挿入 を1回の保存で行う")
        let result = store.save(changes)
        log("(a) 保存の結果: \(result.succeeded ? "成功" : "失敗") 失敗した段階=\(result.failedStep.map { $0.count > 80 ? String($0.prefix(80)) + "…" : $0 } ?? "なし") エラー=\(result.errorCode.map { "code=\($0) \(result.errorMessage ?? "")" } ?? "なし")")
        log("(b) エラー直後のトランザクションの状態: \(result.stateAfterError.map { "\($0)" } ?? "記録なし")")
        log("(b) ROLLBACK の結果: \(result.rollbackResult ?? "記録なし")")
        log("    ROLLBACK 後の接続の状態: \(store.transactionState)")

        guard !result.succeeded, result.errorCode.map({ $0 & 0xFF }) == SQLITE_FULL else {
            log("結果: SQLITE_FULL を起こせなかったため未検証（保存は\(result.succeeded ? "成功した" : "別のエラーで失敗した")）")
            log("保存先（別の接続）: \(readFromOtherConnection(url).map { $0.count > 40 ? String($0.prefix(40)) + "…" : $0 })")
            attach()
            throw XCTSkip("D-014-6：SQLITE_FULL を起こせなかったため未検証")
        }
        XCTAssertNotNil(result.stateAfterError, "記録：エラー直後のトランザクションの状態")
        XCTAssertNotNil(result.rollbackResult, "記録：ROLLBACK の結果")
        XCTAssertEqual(store.transactionState.autocommit, 1, "失敗の処理のあと、接続はトランザクションの外にいる")

        let disk = readFromOtherConnection(url)
        log("(c) 失敗後の保存先（別の接続）: \(disk)")
        log("(c) 失敗後の画面の状態: \(screen.sorted)")
        XCTAssertEqual(disk, Self.initialRecords, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")

        // やり直し：上限を引き上げて原因を取り除き、基本の操作だけを保存する
        log("PRAGMA max_page_count = 1073741823 の結果: \(store.pragma("max_page_count = 1073741823"))")
        let retry = store.save(Self.baseChanges)
        if retry.succeeded {
            screen = screen.applying(Self.baseChanges)
        }
        let diskAfterRetry = readFromOtherConnection(url)
        log("(5) やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorCode.map { "code=\($0) \(retry.errorMessage ?? "")" } ?? "なし")")
        log("(5) やり直し後の保存先（別の接続）: \(diskAfterRetry)")
        log("(5) やり直し後の画面の状態: \(screen.sorted)")
        attach()
        XCTAssertTrue(retry.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(diskAfterRetry, Self.afterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, diskAfterRetry, "(5) 画面の状態と保存データが一致する")
    }
}
