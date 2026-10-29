//
//  Database.swift
//  週献立めも
//
//  データ層の書き込みの窓口（technical-design 4.6「接続の管理」「保存の流れと結果の判定」）
//  書き込みに使う接続を1つだけ持ち、actor の中で書き込みを直列化する。
//  第4段階b-1：保存の流れの①〜⑥と、判定のあとの読み直し、書き込みの停止までを実装する。
//  ⑦の再試行（書き込みを止めたあとの再開）は第4段階b-2で実装する。それまでは、止めたら再開しない。
//  ⑥から⑦に進む経路（閉じられない、開き直せない、revision が想定外・読めない）と ROLLBACK の失敗は、
//  第4段階b-2（DB-009-4・DB-009-5）で確かめるまで未テスト・未検証である。
//

import Foundation
import SQLite3

// 保存の流れの段階（失敗した段階の記録に使う）
enum SaveStage: Equatable {
    case changes      // ③ 変更
    case revision     // ③ revision を1増やす
    case commit       // ④ 確定
}

// ①で、書き込まずに拒んだ理由
enum PreconditionFailure: Equatable {
    case writesStopped(WriteStopReason)   // 書き込みを止めている
    case closed                            // 接続が閉じている
    case inTransaction                     // トランザクションの中にいる
    case revisionUnreadable                // revision を読めない
    case revisionAtLimit                   // revision が64ビット整数の最大値
}

// 確定していないことを確かめられた理由
enum NotCommittedReason: Equatable {
    case rejectedBeforeStart(PreconditionFailure)            // ① 書き込まずに拒んだ
    case beginFailed(code: Int32?)                           // ② 開始の失敗（トランザクションの外のまま）
    case rolledBack(stage: SaveStage, code: Int32?)          // ③④で失敗し、⑤で取り消せた
    case confirmedAfterReopen(stage: SaveStage, code: Int32?) // ③④で失敗し、⑥で開き直した revision が保存前と同じだった
}

// 保存の結果の判定（読み直しの結果とは別の情報）
enum SaveOutcome: Equatable {
    case committed                          // 確定した
    case notCommitted(NotCommittedReason)   // 確定していないことを確かめた
    case unknown                            // 確定したかどうか分からない（書き込みを止める）
}

// 書き込みを止めた理由（technical-design 4.6）
enum WriteStopReason: Equatable {
    case saveResultUnknown   // 保存の結果が不明（⑦）
    case reloadFailed        // 保存の結果は判定できたが、読み直せない
}

// 判定のあとの読み直しの結果。保存の結果とは別に返す
enum ReloadResult<Snapshot> {
    case loaded(Snapshot)
    case failed(Error)
    case notAttempted   // ①で拒んだ場合と、保存の結果が不明な場合は読み直さない
}

struct SaveResult<Snapshot> {
    let outcome: SaveOutcome
    let reload: ReloadResult<Snapshot>
    let writeStopReason: WriteStopReason?   // この保存のあと書き込みを止めているなら、その理由
}

// 読み直しの処理がトランザクションを開いたまま終わった
struct ReloadLeftTransactionOpen: Error {}

// 差し替えられる操作（テスト専用の失敗の注入。technical-design 4.6「失敗の注入の契約」）。
// 既定値は本物の処理で、通常の動作では差し替えない。差し替えた操作も本物のSQLiteを呼び、返す結果に合う実際の状態を作る。
// Database は戻り値を信用せず、操作のあとに実際の状態（autocommit、接続が開いているか）を読んで判断する
struct DatabaseOperations {
    var commit: (SQLiteConnection) throws -> Void = { try $0.execute("COMMIT") }
    var rollback: (SQLiteConnection) throws -> Void = { try $0.execute("ROLLBACK") }
    // SQLITE_OK 以外を返すときは、接続を開いたままにする（SQLiteConnection を通さずに sqlite3_close() を呼ばない）
    var close: (SQLiteConnection) -> Int32 = { $0.close() }
    // ⑥で開き直す処理：作成を許さずに開き、設定と構成を確かめる。初期化はしない
    var open: (String) throws -> SQLiteConnection = { path in
        let connection = try SQLiteConnection.open(path: path, create: false)
        do {
            try DatabaseSchema.verifyExisting(connection)
        } catch {
            _ = connection.close()
            throw error
        }
        return connection
    }

    static let live = DatabaseOperations()
}

actor Database {

    private let path: String
    private let operations: DatabaseOperations
    private var connection: SQLiteConnection

    // 書き込みを止めている理由。止めていなければ nil。
    // 再開の条件と手順は第4段階b-2で実装する（それまでは、止めたら再開しない）
    private(set) var writeStopReason: WriteStopReason?

    // 起動時の開き方（構成の版の判定と初期化を含む。technical-design 4.6「構成の版」）
    init(path: String, operations: DatabaseOperations = .live) throws {
        self.path = path
        self.operations = operations
        self.connection = try DatabaseSchema.openDatabase(path: path)
    }

    // 1回の保存を行い、保存の結果と、判定のあとの読み直しの結果を返す。
    // changes はトランザクションの中で多くて1回だけ呼ぶ（自動で再実行しない）。changes の実行中は、トランザクション操作のSQLを拒む。
    // changes は、その中で準備したSQL文だけを使う（外で準備したSQL文は拒む仕組みの対象にならないため）。
    // 次の組み合わせを守る（technical-design 4.6）：
    //   保存の結果が不明 → 読み直さず、停止の理由は saveResultUnknown
    //   判定できたあとに読み直しに失敗 → 停止の理由は reloadFailed
    //   ①で拒んだ → 読み直さず、停止の状態を変えない
    func save<Snapshot>(changes: (SQLiteConnection) throws -> Void,
                        reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot> {
        // ① 開始前
        let before: Int64
        switch precondition() {
        case let .reject(failure):
            return SaveResult(outcome: .notCommitted(.rejectedBeforeStart(failure)), reload: .notAttempted, writeStopReason: writeStopReason)
        case let .proceed(revision):
            before = revision
        }

        // ② 開始
        do {
            try connection.execute("BEGIN IMMEDIATE")
        } catch {
            guard isInTransaction else {
                return finish(.notCommitted(.beginFailed(code: Self.code(of: error))), reload: reload)
            }
            return finish(recover(stage: .changes, error: error, before: before), reload: reload)
        }

        // ③ 変更
        do {
            try runChanges(changes)
        } catch {
            return finish(recover(stage: .changes, error: error, before: before), reload: reload)
        }
        guard isInTransaction else {
            // changes の中でトランザクションが終わった（SQLite自身が取り消した場合だけが想定される）
            return finish(closeAndJudge(stage: .changes, code: nil, before: before), reload: reload)
        }
        do {
            try connection.execute("UPDATE meta SET value = value + 1 WHERE key = 'revision'")
            guard let handle = connection.handle, sqlite3_changes(handle) == 1 else {
                return finish(recover(stage: .revision, error: nil, before: before), reload: reload)
            }
        } catch {
            return finish(recover(stage: .revision, error: error, before: before), reload: reload)
        }

        // ④ 確定
        do {
            try operations.commit(connection)
        } catch {
            guard isInTransaction else {
                // トランザクションが終わっている：確定したかどうかがはっきりしないため⑥へ
                return finish(closeAndJudge(stage: .commit, code: Self.code(of: error), before: before), reload: reload)
            }
            return finish(rollBack(stage: .commit, error: error, before: before), reload: reload)
        }
        guard !isInTransaction else {
            // 確定の処理が成功を返したのにトランザクションが続いている：戻り値を信用せず⑥へ
            return finish(closeAndJudge(stage: .commit, code: nil, before: before), reload: reload)
        }
        return finish(.committed, reload: reload)
    }

    private enum PreconditionCheck {
        case reject(PreconditionFailure)
        case proceed(revision: Int64)
    }

    // ① 書き込まずに拒む理由があれば返す。なければ保存前の revision を返す
    private func precondition() -> PreconditionCheck {
        if let writeStopReason { return .reject(.writesStopped(writeStopReason)) }
        guard connection.isOpen else { return .reject(.closed) }
        if isInTransaction { return .reject(.inTransaction) }
        guard let revision = readRevision() else { return .reject(.revisionUnreadable) }
        return revision < Int64.max ? .proceed(revision: revision) : .reject(.revisionAtLimit)
    }

    // ③ 変更の処理を、トランザクション操作のSQLを拒んだ状態で実行する。
    // 拒む仕組みは、どのように処理を抜けても必ず解除する
    private func runChanges(_ changes: (SQLiteConnection) throws -> Void) throws {
        guard let handle = connection.handle else {
            throw SQLiteConnectionError.statementFailed(code: SQLITE_MISUSE, message: "接続が閉じている")
        }
        sqlite3_set_authorizer(handle, { _, action, _, _, _, _ in
            // BEGIN・COMMIT（END）・ROLLBACK と、SAVEPOINT・RELEASE・ROLLBACK TO を拒む
            action == SQLITE_TRANSACTION || action == SQLITE_SAVEPOINT ? SQLITE_DENY : SQLITE_OK
        }, nil)
        defer { sqlite3_set_authorizer(handle, nil, nil) }
        try changes(connection)
    }

    // ③の失敗のあと：トランザクションが続いていれば⑤へ。既に終わっていれば、保存されていないとは確定できないため⑥へ
    private func recover(stage: SaveStage, error: Error?, before: Int64) -> SaveOutcome {
        guard isInTransaction else {
            return closeAndJudge(stage: stage, code: error.flatMap(Self.code(of:)), before: before)
        }
        return rollBack(stage: stage, error: error, before: before)
    }

    // ⑤ 取り消し。成功してトランザクションの外に戻れたら「確定していない」とする。
    // ROLLBACK が失敗した場合と、トランザクションが続いたままの場合は⑥へ
    private func rollBack(stage: SaveStage, error: Error?, before: Int64) -> SaveOutcome {
        let code = error.flatMap(Self.code(of:))
        do {
            try operations.rollback(connection)
        } catch {
            return closeAndJudge(stage: stage, code: code, before: before)
        }
        guard !isInTransaction else { return closeAndJudge(stage: stage, code: code, before: before) }
        return .notCommitted(.rolledBack(stage: stage, code: code))
    }

    // ⑥ 閉じて判定。閉じられない、開き直せない、revision が想定外・読めない場合は「不明」（⑦）にする
    private func closeAndJudge(stage: SaveStage, code: Int32?, before: Int64) -> SaveOutcome {
        guard closeConnection() else { return .unknown }
        do {
            connection = try operations.open(path)
        } catch {
            return .unknown
        }
        guard let revision = readRevision() else { return .unknown }
        if revision == before { return .notCommitted(.confirmedAfterReopen(stage: stage, code: code)) }
        if before < Int64.max, revision == before + 1 { return .committed }
        return .unknown
    }

    // ⑥の1〜3：終了していないSQL文を終了させて閉じる。閉じられなければ、もう一度終了させてから1回だけ閉じ直す。
    // 閉じる処理の戻り値と、接続が実際に開いているかが食い違う場合は、閉じられなかったものとする
    private func closeConnection() -> Bool {
        for _ in 0..<2 {
            finalizeStatements()
            let code = operations.close(connection)
            if code == SQLITE_OK {
                return !connection.isOpen
            }
            guard connection.isOpen else { return false }
        }
        return false
    }

    private func finalizeStatements() {
        guard let handle = connection.handle else { return }
        while let statement = sqlite3_next_stmt(handle, nil) {
            sqlite3_finalize(statement)
        }
    }

    // 判定のあとの処理：判定できた場合は読み直し、失敗したら書き込みを止める。不明な場合は読み直さずに止める
    private func finish<Snapshot>(_ outcome: SaveOutcome, reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot> {
        if outcome == .unknown || isInTransaction {
            writeStopReason = .saveResultUnknown
            return SaveResult(outcome: .unknown, reload: .notAttempted, writeStopReason: writeStopReason)
        }
        let reloadResult: ReloadResult<Snapshot>
        do {
            let snapshot = try reload(connection)
            if isInTransaction { throw ReloadLeftTransactionOpen() }
            reloadResult = .loaded(snapshot)
        } catch {
            writeStopReason = .reloadFailed
            reloadResult = .failed(error)
        }
        return SaveResult(outcome: outcome, reload: reloadResult, writeStopReason: writeStopReason)
    }

    // revision を読む。1行だけあり、64ビット整数として読める場合だけ値を返す
    private func readRevision() -> Int64? {
        guard let values = try? connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'"),
              values.count == 1 else { return nil }
        return Int64(values[0])
    }

    private var isInTransaction: Bool {
        guard let handle = connection.handle else { return false }
        return sqlite3_get_autocommit(handle) == 0
    }

    private static func code(of error: Error) -> Int32? {
        if case let .statementFailed(code, _)? = error as? SQLiteConnectionError { return code }
        return nil
    }
}
