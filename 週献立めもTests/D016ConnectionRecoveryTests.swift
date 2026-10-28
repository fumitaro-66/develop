//
//  D016ConnectionRecoveryTests.swift
//  週献立めも
//
//  D-016：保存方式E（SQLiteを直接使う方式）で、DELETE方式での接続の終了と再接続による復旧を確かめる診断テスト
//  test-design D-016、technical-design 4.1・4.2a・4.4
//
//  接続の終了・再接続・保存結果の判定・再試行の仕組みは、このテストの中だけで試作する。アプリ本体には組み込まない。
//  トランザクションの途中で ROLLBACK を呼ばずに接続を閉じる手順は失敗注入であり、ROLLBACK 自体が実際に失敗した場合の再現ではない。
//
//  診断テスト。通常のユニットテストの実行ではスキップする。実行するときは環境変数 RUN_D016_DIAGNOSTICS=1 を渡す
//  （xcodebuild では TEST_RUNNER_RUN_D016_DIAGNOSTICS=1 を付けて実行する）。-only-testing で1件ずつ実行する。
//  使うのはシミュレーター内の一時ディレクトリにある使い捨てのデータベースだけで、アプリのデータには触れない。
//

import XCTest
import SQLite3

// MARK: - 試作：接続の終了と再接続（テスト専用）

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// 1回の保存に含める変更
private enum D016Change {
    case update(label: String, value: String)
    case delete(label: String)
    case insert(label: String, value: String)
}

// 保存先を読み直した結果（データと版番号）。読み込みエラーは error に入れる
private struct D016Snapshot: Equatable, CustomStringConvertible {
    var records: [String]
    var revision: Int?
    var error: String?

    var description: String {
        if let error { return "読み込みエラー: \(error)" }
        return "\(records) revision=\(revision.map(String.init) ?? "なし")"
    }
}

// 保存結果の判定
private enum D016Judgement: String {
    case notCommitted = "確定していない"
    case committed = "確定した"
    case inconsistent = "不整合または判定不能"
}

private final class D016Connection {
    private(set) var db: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "開けませんでした"
            sqlite3_close(db)
            throw NSError(domain: "D016", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    deinit {
        // テストが閉じなかった場合の後始末（判定には使わない）
        if db != nil { sqlite3_close_v2(db) }
    }

    var isOpen: Bool { db != nil }

    // sqlite3_close を呼ぶ。SQLITE_OK のときだけ接続を閉じたものとして扱う（sqlite3_close_v2 は使わない）
    func close() -> Int32 {
        let code = sqlite3_close(db)
        if code == SQLITE_OK { db = nil }
        return code
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "D016", code: Int(sqlite3_extended_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    func pragma(_ text: String) -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(text)", -1, &statement, nil) == SQLITE_OK else {
            return "読み取れませんでした: \(String(cString: sqlite3_errmsg(db)))"
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return "値なし" }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL"
    }

    var transactionState: String {
        guard let db else { return "接続は閉じている" }
        let state: String
        switch sqlite3_txn_state(db, nil) {
        case SQLITE_TXN_NONE: state = "NONE"
        case SQLITE_TXN_READ: state = "READ"
        case SQLITE_TXN_WRITE: state = "WRITE"
        default: state = "\(sqlite3_txn_state(db, nil))"
        }
        return "autocommit=\(sqlite3_get_autocommit(db)) txn_state=\(state)"
    }

    var autocommit: Int32? { db.map { sqlite3_get_autocommit($0) } }

    // 終了処理をしていないSQL文が残っているか（sqlite3_next_stmt）
    var hasUnfinalizedStatements: Bool { db.map { sqlite3_next_stmt($0, nil) != nil } ?? false }

    // D-016-4：SQL文を準備して1回だけ実行し、終了処理をせずに返す
    func prepareLeftoverStatement() -> (statement: OpaquePointer?, stepResult: Int32) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT label FROM record ORDER BY label", -1, &statement, nil) == SQLITE_OK else {
            return (nil, sqlite3_errcode(db))
        }
        return (statement, sqlite3_step(statement))
    }

    // 変更と版番号の更新を、1つのトランザクションで行う。commit が false なら COMMIT せずにトランザクションを残す
    func save(_ changes: [D016Change], commit: Bool) -> (succeeded: Bool, step: String?, error: String?) {
        if sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) != SQLITE_OK { return failure("BEGIN IMMEDIATE") }
        for (index, change) in changes.enumerated() where !run(change) {
            return failure("変更\(index + 1)（\(change)）")
        }
        if sqlite3_exec(db, "UPDATE meta SET value = value + 1 WHERE key = 'revision'", nil, nil, nil) != SQLITE_OK || sqlite3_changes(db) != 1 {
            return failure("版番号の更新")
        }
        guard commit else { return (true, nil, nil) }
        if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK { return failure("COMMIT") }
        return (true, nil, nil)
    }

    private func failure(_ step: String) -> (succeeded: Bool, step: String?, error: String?) {
        (false, step, "code=\(sqlite3_extended_errcode(db)) \(String(cString: sqlite3_errmsg(db)))")
    }

    private func run(_ change: D016Change) -> Bool {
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

// テストの中で用意する「画面の状態」（メモリ上のデータの写し）。保存先を読み直したデータから作り直す
private struct D016ScreenState {
    var records: [String]

    init(_ snapshot: D016Snapshot) {
        records = snapshot.error == nil ? snapshot.records : []
    }
}

// MARK: - テスト

final class D016ConnectionRecoveryTests: XCTestCase {

    private var storeDirectory: URL!
    private var lines: [String] = []

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["RUN_D016_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("D-016の診断テスト（RUN_D016_DIAGNOSTICS=1 のときだけ、1件ずつ実行する）")
        }
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D016-\(UUID().uuidString)", isDirectory: true)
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

    private static let baseChanges: [D016Change] = [
        .update(label: "A", value: "changed"),
        .delete(label: "B"),
        .insert(label: "C", value: "inserted"),
    ]
    private static let initialRecords = ["A=initial", "B=initial"]
    private static let afterRetry = ["A=changed", "C=inserted"]

    // 開き直した別の接続（読み取り専用）で、データと版番号を読む
    private func readFromOtherConnection(_ url: URL) -> D016Snapshot {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return D016Snapshot(records: [], revision: nil, error: "開けませんでした")
        }
        defer { sqlite3_close(db) }

        var records: [String] = []
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT label, value FROM record ORDER BY label", -1, &statement, nil) == SQLITE_OK else {
            return D016Snapshot(records: [], revision: nil, error: String(cString: sqlite3_errmsg(db)))
        }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let label = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL"
            let value = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "NULL"
            records.append("\(label)=\(value)")
            code = sqlite3_step(statement)
        }
        sqlite3_finalize(statement)
        // 読み取りの途中のエラーを、正常に読み終えた場合と区別する
        if code != SQLITE_DONE {
            return D016Snapshot(records: records, revision: nil, error: "record の読み取りエラー: code=\(sqlite3_extended_errcode(db)) \(String(cString: sqlite3_errmsg(db)))")
        }

        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'revision'", -1, &statement, nil) == SQLITE_OK else {
            return D016Snapshot(records: records, revision: nil, error: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return D016Snapshot(records: records, revision: nil, error: "版番号を読み取れない: code=\(sqlite3_extended_errcode(db))")
        }
        let revision = Int(sqlite3_column_int64(statement, 0))
        guard sqlite3_step(statement) == SQLITE_DONE else {
            return D016Snapshot(records: records, revision: revision, error: "版番号の行が1行ではない、または読み取りエラー")
        }
        return D016Snapshot(records: records, revision: revision, error: nil)
    }

    // 保存結果の判定：データと版番号の組み合わせで決める（版番号だけでは決めない）
    private func judge(_ snapshot: D016Snapshot, before: D016Snapshot, expected: [String]) -> D016Judgement {
        guard snapshot.error == nil, before.error == nil, let revision = snapshot.revision, let beforeRevision = before.revision else {
            return .inconsistent
        }
        if snapshot.records == before.records && revision == beforeRevision { return .notCommitted }
        if snapshot.records == expected && revision == beforeRevision + 1 { return .committed }
        return .inconsistent
    }

    private func journalExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path + "-journal")
    }

    // 初期データ（A、B、revision=0）を作る。DELETE方式を明示し、その結果を記録する
    private func makeStore(_ url: URL) throws -> D016Connection {
        let connection = try D016Connection(url: url)
        log("PRAGMA journal_mode=DELETE の戻り値: \(connection.pragma("journal_mode=DELETE")) 読み直した値: \(connection.pragma("journal_mode"))")
        XCTAssertEqual(connection.pragma("journal_mode"), "delete", "検証の前提：DELETE方式")
        try connection.execute("CREATE TABLE record (label TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try connection.execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value INTEGER NOT NULL)")
        try connection.execute("INSERT INTO record (label, value) VALUES ('A', 'initial'), ('B', 'initial')")
        try connection.execute("INSERT INTO meta (key, value) VALUES ('revision', 0)")
        return connection
    }

    // MARK: D-016-1 既定値の記録

    func testD016_1_DefaultJournalModeAndSynchronous() throws {
        let url = storeDirectory.appendingPathComponent("d016-1.sqlite")
        log("[D-016-1 E：既定のジャーナル方式・同期設定の記録]")
        log("STORE_PATH: \(url.path)")
        // D-014 と同じ開き方（sqlite3_open_v2 の READWRITE・CREATE）。PRAGMA は何も設定しない
        let connection = try D016Connection(url: url)
        log("SQLite のバージョン: \(String(cString: sqlite3_libversion()))")
        log("記録: 既定の journal_mode=\(connection.pragma("journal_mode")) synchronous=\(connection.pragma("synchronous"))")
        try connection.execute("CREATE TABLE record (label TEXT PRIMARY KEY, value TEXT NOT NULL)")
        log("記録: 表を作ったあとの journal_mode=\(connection.pragma("journal_mode")) synchronous=\(connection.pragma("synchronous"))")
        log("（D-014と同じ開き方・同じ環境での実測値。D-014の実行時の値そのものではない。合否の判定には使わない）")
        attach()
    }

    // MARK: D-016-2 DELETE方式の明示

    func testD016_2_ExplicitDeleteJournalMode() throws {
        let url = storeDirectory.appendingPathComponent("d016-2.sqlite")
        log("[D-016-2 E：DELETE方式の明示]")
        log("STORE_PATH: \(url.path)")
        let connection = try D016Connection(url: url)
        let returned = connection.pragma("journal_mode=DELETE")
        let reread = connection.pragma("journal_mode")
        log("PRAGMA journal_mode=DELETE の戻り値: \(returned)")
        log("PRAGMA journal_mode で読み直した値: \(reread)")
        attach()
        XCTAssertEqual(returned, "delete", "設定の戻り値が delete")
        XCTAssertEqual(reread, "delete", "読み直した値が delete")
    }

    // MARK: D-016-3〜D-016-5b 共通の手順

    private enum ClosePath {
        case closeInTransaction  // D-016-3・D-016-5a：すべてのSQL文を終了させてから、トランザクションの途中で閉じる
        case busyThenClose       // D-016-4・D-016-5b：SQL文を残したまま閉じて SQLITE_BUSY を確かめ、終了させてから閉じ直す
    }

    // 基本の操作と版番号の更新を COMMIT せずに残し、接続を閉じる（失敗注入）。
    // 開き直した別の接続でデータと版番号を読み、判定する。retry が true なら、未保存の入力で保存をやり直す。
    private func runCloseCase(_ title: String, file: String, path: ClosePath, retry: Bool) throws {
        let url = storeDirectory.appendingPathComponent(file)
        log("[\(title)]")
        log("STORE_PATH: \(url.path)")
        let connection = try makeStore(url)
        let before = readFromOtherConnection(url)
        log("保存前（別の接続）: \(before)")
        XCTAssertEqual(before, D016Snapshot(records: Self.initialRecords, revision: 0, error: nil), "検証の前提：初期データと版番号")
        var screen = D016ScreenState(before)
        // 未保存の入力は、画面の状態とは別に持つ
        let pendingChanges = Self.baseChanges

        log("変更: A更新・B削除・C挿入と revision の更新を、COMMIT せずにトランザクションに残す（失敗注入）")
        let save = connection.save(pendingChanges, commit: false)
        log("変更の実行: \(save.succeeded ? "成功" : "失敗 段階=\(save.step ?? "") \(save.error ?? "")")")
        log("閉じる前の状態: \(connection.transactionState) ジャーナルファイル=\(journalExists(url) ? "あり" : "なし")")
        XCTAssertTrue(save.succeeded, "検証の前提：変更を実行できた")
        XCTAssertEqual(connection.autocommit, 0, "検証の前提：トランザクションの途中")

        switch path {
        case .closeInTransaction:
            log("終了処理をしていないSQL文: \(connection.hasUnfinalizedStatements ? "あり" : "なし")")
            XCTAssertFalse(connection.hasUnfinalizedStatements, "検証の前提：すべてのSQL文を終了させている")
            let code = connection.close()
            log("(a) sqlite3_close の戻り値: \(code)（SQLITE_OK=\(SQLITE_OK)）")
            XCTAssertEqual(code, SQLITE_OK, "sqlite3_close が SQLITE_OK を返す")
        case .busyThenClose:
            let leftover = connection.prepareLeftoverStatement()
            log("残したSQL文: 準備=\(leftover.statement == nil ? "失敗" : "成功") 1回目の step=\(leftover.stepResult)（SQLITE_ROW=\(SQLITE_ROW)）")
            log("終了処理をしていないSQL文: \(connection.hasUnfinalizedStatements ? "あり" : "なし")")
            XCTAssertNotNil(leftover.statement, "検証の前提：SQL文を準備できた")
            let firstCode = connection.close()
            log("(a) 1回目の sqlite3_close の戻り値: \(firstCode)（SQLITE_BUSY=\(SQLITE_BUSY)）")
            log("(b) 1回目のあとの接続: \(connection.isOpen ? "開いたまま" : "閉じた") \(connection.transactionState)")
            guard firstCode == SQLITE_BUSY, connection.isOpen else {
                attach()
                throw XCTSkip("\(title)：SQLITE_BUSY を起こせなかったため未確認")
            }
            sqlite3_finalize(leftover.statement)
            log("SQL文を終了させたあと、終了処理をしていないSQL文: \(connection.hasUnfinalizedStatements ? "あり" : "なし")")
            let secondCode = connection.close()
            log("(a) 閉じ直した sqlite3_close の戻り値: \(secondCode)（SQLITE_OK=\(SQLITE_OK)）")
            XCTAssertEqual(secondCode, SQLITE_OK, "SQL文を終了させたあとの閉じ直しは SQLITE_OK を返す")
        }
        log("閉じたあと: 接続=\(connection.isOpen ? "開いたまま" : "閉じた") ジャーナルファイル=\(journalExists(url) ? "あり" : "なし")（記録のみ）")
        XCTAssertFalse(connection.isOpen, "接続を閉じられた")

        // 開き直した別の接続で読み直す。閉じられたことと、元に戻ったことは分けて確かめる
        let afterClose = readFromOtherConnection(url)
        let judgement = judge(afterClose, before: before, expected: Self.afterRetry)
        screen = D016ScreenState(afterClose)
        log("(c) 閉じたあとの保存先（別の接続）: \(afterClose)")
        log("(c) 判定: \(judgement.rawValue)")
        log("(c) 読み直したデータから作り直した画面の状態: \(screen.records)")
        XCTAssertEqual(afterClose, before, "(2)(3) データも版番号も保存前のまま")
        XCTAssertEqual(judgement, .notCommitted, "判定は「確定していない」")
        XCTAssertEqual(screen.records, afterClose.records, "画面の状態と保存データが一致する")

        guard retry else {
            attach()
            return
        }

        // 再試行：判定が「確定していない」ことを確かめたうえで、開き直した接続で、未保存の入力を使って保存する
        guard judgement == .notCommitted else {
            log("結果: 判定が「確定していない」ではないため、再試行しない")
            attach()
            return
        }
        let reopened = try D016Connection(url: url)
        log("開き直した接続: journal_mode=\(reopened.pragma("journal_mode")) \(reopened.transactionState)")
        let retried = reopened.save(pendingChanges, commit: true)
        let afterRetry = readFromOtherConnection(url)
        let retryJudgement = judge(afterRetry, before: before, expected: Self.afterRetry)
        if retried.succeeded { screen = D016ScreenState(afterRetry) }
        log("(5) やり直しの結果: \(retried.succeeded ? "成功" : "失敗 段階=\(retried.step ?? "") \(retried.error ?? "")") 接続=\(reopened.transactionState)")
        log("(5) やり直し後の保存先（別の接続）: \(afterRetry)")
        log("(5) 判定: \(retryJudgement.rawValue)")
        log("(5) やり直し後の画面の状態: \(screen.records)")
        log("やり直したあとの閉じる処理: sqlite3_close=\(reopened.close())")
        attach()
        XCTAssertTrue(retried.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(afterRetry, D016Snapshot(records: Self.afterRetry, revision: 1, error: nil), "(5) データは変更後のとおりで、版番号は1増え、2重登録や意図しない変更がない")
        XCTAssertEqual(retryJudgement, .committed, "(5) 判定は「確定した」")
        XCTAssertEqual(screen.records, afterRetry.records, "(5) 画面の状態と保存データが一致する")
    }

    // MARK: D-016-3 トランザクションの途中での接続の終了

    func testD016_3_CloseInTransaction() throws {
        try runCloseCase("D-016-3 E：トランザクションの途中での接続の終了（失敗注入）", file: "d016-3.sqlite", path: .closeInTransaction, retry: false)
    }

    // MARK: D-016-4 SQL文を終了させないままの接続の終了

    func testD016_4_BusyThenClose() throws {
        try runCloseCase("D-016-4 E：SQL文を終了させないままの接続の終了", file: "d016-4.sqlite", path: .busyThenClose, retry: false)
    }

    // MARK: D-016-5a トランザクションの途中で閉じたあとの再接続・判定・再試行

    func testD016_5a_RetryAfterCloseInTransaction() throws {
        try runCloseCase("D-016-5a E：トランザクションの途中で閉じたあとの再接続・判定・再試行", file: "d016-5a.sqlite", path: .closeInTransaction, retry: true)
    }

    // MARK: D-016-5b SQLITE_BUSY のあと閉じ直したあとの再接続・判定・再試行

    func testD016_5b_RetryAfterBusyThenClose() throws {
        try runCloseCase("D-016-5b E：SQLITE_BUSY のあと閉じ直したあとの再接続・判定・再試行", file: "d016-5b.sqlite", path: .busyThenClose, retry: true)
    }
}
