//
//  Database.swift
//  週献立めも
//
//  データ層の書き込みの窓口（technical-design 4.6「接続の管理」「保存の流れと結果の判定」「⑦と再試行」）
//  書き込みに使う接続を1つだけ持ち、actor の中で書き込みを直列化する。
//  第4段階b-2：保存の流れの①〜⑦と、判定のあとの読み直し、書き込みの停止と再試行を実装する。
//  第3段階a：保存を伴わない読み込みの入り口と、読み込みの後片付けに失敗したときの使えない状態を加える（technical-design 4.6「読み込みの入り口」）。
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
    case databaseUnusable                  // 使えない状態（読み込みの後片付けに失敗した。新しい Database を作って開き直す）
    case writesStopped(WriteStopReason)   // 書き込みを止めている
    case closed                            // 接続が閉じている
    case inTransaction                     // トランザクションの中にいる
    case statementsOutstanding             // 接続に終了していないSQL文がある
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

// 今回の保存または再試行で、判定や再開ができなかった理由。保存の結果を変えない（technical-design 4.6「⑦と再試行」）
enum RecoveryFailure: Equatable {
    case closeFailed                                       // 閉じ直しても閉じられない
    case reopenFailed                                      // 開けない
    case schemaInvalid                                     // 開いたあとの構成の確認の失敗
    case revisionUnreadable                                // revision を読めない
    case revisionUnexpected(Int64)                         // 保存前とも保存前＋1とも違う
    case revisionMismatch(expected: Int64, actual: Int64)  // reloadFailed からの再試行で、判定したときのあるべき値と違う
}

// 判定のあとの読み直しの結果。保存の結果とは別に返す
enum ReloadResult<Snapshot> {
    case loaded(Snapshot)
    case failed(Error)
    case notAttempted   // ①で拒んだ場合、保存の結果が不明な場合、再試行で読み直しまで進めなかった場合は読み直さない
}

struct SaveResult<Snapshot> {
    let outcome: SaveOutcome
    let reload: ReloadResult<Snapshot>
    let writeStopReason: WriteStopReason?     // この保存（または再試行）のあと書き込みを止めているなら、その理由
    let recoveryFailure: RecoveryFailure?     // 今回、判定や再開ができなかった理由
}

// 読み直しの処理がトランザクションを開いたまま終わった
struct ReloadLeftTransactionOpen: Error {}

// 読み込みの入り口の失敗（technical-design 4.6「読み込みの入り口」）。読み込みの処理そのもののエラーは、そのまま投げ直す
enum DatabaseReadError: Error, Equatable {
    case databaseUnusable                     // 使えない状態（新しい Database を作って開き直す）
    case writesStopped(WriteStopReason)       // 書き込みを止めている（先に retry で復旧する）
    case closed
    case inTransaction
    case statementsOutstanding
    case authorizerNotSet(code: Int32)        // 拒む仕組みを設定できなかった（読み込みの処理を呼ばない）
    case authorizerNotRemoved(code: Int32)    // 拒む仕組みを外せなかった（使えない状態にする）
    case closedDuringRead                     // 読み込みの処理の中で接続が閉じられた（使えない状態にする）
    case leftTransactionOpen                  // 読み込みのあともトランザクションの中にいた（使えない状態にする）
    case leftStatementsOutstanding            // 終了していないSQL文が残っていた（終了させた。確かめられなければ使えない状態にする）
}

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
    // 読み込みの入り口の拒む仕組みを外す。SQLITE_OK 以外を返すときは、本物の解除を行わず、拒む仕組みを実際に残す
    var removeReadAuthorizer: (OpaquePointer) -> Int32 = { sqlite3_set_authorizer($0, nil, nil) }

    static let live = DatabaseOperations()
}

actor Database {

    // 書き込みを止めている状態と、再試行に必要な情報
    private enum StopState {
        case saveResultUnknown(before: Int64, stage: SaveStage, code: Int32?)   // 次の⑥の判定に使う
        case reloadFailed(outcome: SaveOutcome, expectedRevision: Int64)       // 判定した結果と、revision のあるべき値
    }

    // ⑥の判定の結果
    private enum Judgement {
        case decided(SaveOutcome)                // 確定した／確定していない
        case undetermined(RecoveryFailure)       // 判定できない（⑦）
    }

    private enum PreconditionCheck {
        case reject(PreconditionFailure)
        case proceed(revision: Int64)
    }

    private let path: String
    private let operations: DatabaseOperations
    private var connection: SQLiteConnection
    private var stopState: StopState?
    // 使えない状態（読み込みの後片付けに失敗した）。retry では解除しない。⑦の停止の状態とは別
    private(set) var isUnusable = false

    // 書き込みを止めている理由。止めていなければ nil
    var writeStopReason: WriteStopReason? {
        switch stopState {
        case .saveResultUnknown?: return .saveResultUnknown
        case .reloadFailed?: return .reloadFailed
        case nil: return nil
        }
    }

    // 起動時の開き方（構成の版の判定と初期化を含む。technical-design 4.6「構成の版」）
    // seedInitialData：新しいデータベースに初期の調味料を入れる（アプリの起動では true。既存の単体テストは既定値の false）
    init(path: String, operations: DatabaseOperations = .live, seedInitialData: Bool = false) throws {
        self.path = path
        self.operations = operations
        self.connection = try DatabaseSchema.openDatabase(path: path, seedInitialData: seedInitialData)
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
            return SaveResult(outcome: .notCommitted(.rejectedBeforeStart(failure)), reload: .notAttempted,
                              writeStopReason: writeStopReason, recoveryFailure: nil)
        case let .proceed(revision):
            before = revision
        }

        // ② 開始
        do {
            try connection.execute("BEGIN IMMEDIATE")
        } catch {
            guard isInTransaction else {
                return finish(.decided(.notCommitted(.beginFailed(code: Self.code(of: error)))), before: before, stage: .changes, code: nil, reload: reload)
            }
            return finish(recover(stage: .changes, code: Self.code(of: error), before: before), before: before, stage: .changes, code: Self.code(of: error), reload: reload)
        }

        // ③ 変更
        do {
            try runChanges(changes)
        } catch {
            let code = Self.code(of: error)
            return finish(recover(stage: .changes, code: code, before: before), before: before, stage: .changes, code: code, reload: reload)
        }
        guard isInTransaction else {
            // changes の中でトランザクションが終わった（SQLite自身が取り消した場合だけが想定される）
            return finish(closeAndJudge(stage: .changes, code: nil, before: before), before: before, stage: .changes, code: nil, reload: reload)
        }
        do {
            try connection.execute("UPDATE meta SET value = value + 1 WHERE key = 'revision'")
            guard let handle = connection.handle, sqlite3_changes(handle) == 1 else {
                return finish(recover(stage: .revision, code: nil, before: before), before: before, stage: .revision, code: nil, reload: reload)
            }
        } catch {
            let code = Self.code(of: error)
            return finish(recover(stage: .revision, code: code, before: before), before: before, stage: .revision, code: code, reload: reload)
        }

        // ④ 確定
        do {
            try operations.commit(connection)
        } catch {
            let code = Self.code(of: error)
            guard isInTransaction else {
                // トランザクションが終わっている：確定したかどうかがはっきりしないため⑥へ
                return finish(closeAndJudge(stage: .commit, code: code, before: before), before: before, stage: .commit, code: code, reload: reload)
            }
            return finish(rollBack(stage: .commit, code: code, before: before), before: before, stage: .commit, code: code, reload: reload)
        }
        guard !isInTransaction else {
            // 確定の処理が成功を返したのにトランザクションが続いている：戻り値を信用せず⑥へ
            return finish(closeAndJudge(stage: .commit, code: nil, before: before), before: before, stage: .commit, code: nil, reload: reload)
        }
        return finish(.decided(.committed), before: before, stage: .commit, code: nil, reload: reload)
    }

    // ⑦の再試行。ユーザーの操作のたびに1回だけ呼ぶ（自動で繰り返さない）。変更の処理は決して呼ばない。
    // 書き込みを止めていなければ nil を返す（再試行の対象がない）
    func retry<Snapshot>(reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot>? {
        switch stopState {
        case nil:
            return nil
        case let .saveResultUnknown(before, stage, code)?:
            // ⑥を同じ手順と上限でやり直す
            return finish(closeAndJudge(stage: stage, code: code, before: before), before: before, stage: stage, code: code, reload: reload)
        case let .reloadFailed(outcome, expected)?:
            return retryReload(outcome: outcome, expected: expected, reload: reload)
        }
    }

    // 保存を伴わない読み込み。読み込みの処理の実行中は、読み込み（SELECT・READ・FUNCTION）以外の操作をすべて拒む。
    // 後片付けの結果を保持してから、最後に戻り値を決める（technical-design 4.6「読み込みの入り口」の優先の順）：
    //   拒む仕組みを外せない → トランザクションが残った → SQL文が残った → 読み込みの処理のエラー → 結果
    func read<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        if isUnusable { throw DatabaseReadError.databaseUnusable }
        if let writeStopReason { throw DatabaseReadError.writesStopped(writeStopReason) }
        guard let handle = connection.handle else { throw DatabaseReadError.closed }
        if isInTransaction { throw DatabaseReadError.inTransaction }
        if sqlite3_next_stmt(handle, nil) != nil { throw DatabaseReadError.statementsOutstanding }

        let setCode = sqlite3_set_authorizer(handle, { _, action, _, _, _, _ in
            action == SQLITE_SELECT || action == SQLITE_READ || action == SQLITE_FUNCTION ? SQLITE_OK : SQLITE_DENY
        }, nil)
        guard setCode == SQLITE_OK else { throw DatabaseReadError.authorizerNotSet(code: setCode) }

        let result = Result { try body(connection) }

        // 読み込みの処理の中で接続が閉じられた場合は、古いハンドルに触れずに使えない状態にする
        guard connection.handle == handle else {
            markUnusable()
            throw DatabaseReadError.closedDuringRead
        }
        let removeCode = operations.removeReadAuthorizer(handle)
        guard removeCode == SQLITE_OK else {
            markUnusable()
            throw DatabaseReadError.authorizerNotRemoved(code: removeCode)
        }
        guard sqlite3_get_autocommit(handle) != 0 else {
            markUnusable()
            throw DatabaseReadError.leftTransactionOpen
        }
        if sqlite3_next_stmt(handle, nil) != nil {
            // 残ったSQL文を終了させ、解放されたこととトランザクションの外にいることを確かめる。確かめられなければ使えない状態にする
            finalizeStatements()
            if connection.handle != handle || sqlite3_next_stmt(handle, nil) != nil || sqlite3_get_autocommit(handle) == 0 {
                markUnusable()
            }
            throw DatabaseReadError.leftStatementsOutstanding
        }
        return try result.get()
    }

    // 使えない状態にする。接続を閉じることを試み（閉じられれば拒む仕組みも接続とともになくなる）、閉じられなくても使えない状態のままにする
    private func markUnusable() {
        isUnusable = true
        if connection.isOpen { _ = closeConnection() }
    }

    // reloadFailed からの再試行：接続が健全でなければ閉じて開き直し、revision があるべき値と一致することを確かめてから読み直す。
    // 再開できない場合は reloadFailed のまま止め、判定した保存の結果は変えない
    private func retryReload<Snapshot>(outcome: SaveOutcome, expected: Int64,
                                       reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot> {
        func stillStopped(_ failure: RecoveryFailure?) -> SaveResult<Snapshot> {
            SaveResult(outcome: outcome, reload: .notAttempted, writeStopReason: writeStopReason, recoveryFailure: failure)
        }
        if !isHealthy {
            if let failure = reconnect() { return stillStopped(failure) }
        }
        guard let revision = readRevision() else { return stillStopped(.revisionUnreadable) }
        guard revision == expected else { return stillStopped(.revisionMismatch(expected: expected, actual: revision)) }
        return reloadAndResume(outcome: outcome, expected: expected, recoveryFailure: nil, reload: reload)
    }

    // ① 書き込まずに拒む理由があれば返す。なければ保存前の revision を返す
    private func precondition() -> PreconditionCheck {
        if isUnusable { return .reject(.databaseUnusable) }
        if let writeStopReason { return .reject(.writesStopped(writeStopReason)) }
        guard let handle = connection.handle else { return .reject(.closed) }
        if isInTransaction { return .reject(.inTransaction) }
        if sqlite3_next_stmt(handle, nil) != nil { return .reject(.statementsOutstanding) }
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
    private func recover(stage: SaveStage, code: Int32?, before: Int64) -> Judgement {
        guard isInTransaction else { return closeAndJudge(stage: stage, code: code, before: before) }
        return rollBack(stage: stage, code: code, before: before)
    }

    // ⑤ 取り消し。成功してトランザクションの外に戻れたら「確定していない」とする。
    // ROLLBACK が失敗した場合と、トランザクションが続いたままの場合は⑥へ
    private func rollBack(stage: SaveStage, code: Int32?, before: Int64) -> Judgement {
        do {
            try operations.rollback(connection)
        } catch {
            return closeAndJudge(stage: stage, code: code, before: before)
        }
        guard !isInTransaction else { return closeAndJudge(stage: stage, code: code, before: before) }
        return .decided(.notCommitted(.rolledBack(stage: stage, code: code)))
    }

    // ⑥ 閉じて判定。開いている接続があれば閉じてから開き直し、revision で判定する
    private func closeAndJudge(stage: SaveStage, code: Int32?, before: Int64) -> Judgement {
        if let failure = reconnect() { return .undetermined(failure) }
        guard let revision = readRevision() else { return .undetermined(.revisionUnreadable) }
        if revision == before { return .decided(.notCommitted(.confirmedAfterReopen(stage: stage, code: code))) }
        if revision == before + 1 { return .decided(.committed) }   // before は①で上限未満と確かめている
        return .undetermined(.revisionUnexpected(revision))
    }

    // ⑥の1〜4：開いている接続を閉じ（閉じられなければ、古い接続を持ったまま失敗を返す）、作成を許さずに開き直す
    private func reconnect() -> RecoveryFailure? {
        if connection.isOpen {
            guard closeConnection() else { return .closeFailed }
        }
        do {
            connection = try operations.open(path)
        } catch is DatabaseSchemaError {
            return .schemaInvalid
        } catch {
            return .reopenFailed
        }
        return nil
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

    // 判定のあとの処理：判定できた場合は読み直し、成功したら書き込みを再開し、失敗したら reloadFailed で止める。
    // 判定できない場合は読み直さずに saveResultUnknown で止める
    private func finish<Snapshot>(_ judgement: Judgement, before: Int64, stage: SaveStage, code: Int32?,
                                  reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot> {
        switch judgement {
        case let .undetermined(failure):
            stopState = .saveResultUnknown(before: before, stage: stage, code: code)
            return SaveResult(outcome: .unknown, reload: .notAttempted, writeStopReason: writeStopReason, recoveryFailure: failure)
        case let .decided(outcome):
            let expected = outcome == .committed ? before + 1 : before
            return reloadAndResume(outcome: outcome, expected: expected, recoveryFailure: nil, reload: reload)
        }
    }

    private func reloadAndResume<Snapshot>(outcome: SaveOutcome, expected: Int64, recoveryFailure: RecoveryFailure?,
                                           reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot> {
        let reloadResult: ReloadResult<Snapshot>
        do {
            let snapshot = try reload(connection)
            if isInTransaction { throw ReloadLeftTransactionOpen() }
            stopState = nil
            reloadResult = .loaded(snapshot)
        } catch {
            stopState = .reloadFailed(outcome: outcome, expectedRevision: expected)
            reloadResult = .failed(error)
        }
        return SaveResult(outcome: outcome, reload: reloadResult, writeStopReason: writeStopReason, recoveryFailure: recoveryFailure)
    }

    // revision を読む。1行だけあり、64ビット整数として読める場合だけ値を返す
    private func readRevision() -> Int64? {
        guard let values = try? connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'"),
              values.count == 1 else { return nil }
        return Int64(values[0])
    }

    // 接続を通常の処理に戻してよいか：開いていて、トランザクションの外にいて、終了していないSQL文がない
    private var isHealthy: Bool {
        guard let handle = connection.handle else { return false }
        return sqlite3_get_autocommit(handle) != 0 && sqlite3_next_stmt(handle, nil) == nil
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
