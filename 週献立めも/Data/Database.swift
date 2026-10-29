//
//  Database.swift
//  週献立めも
//
//  データ層の書き込みの窓口（technical-design 4.6「接続の管理」「保存の流れと結果の判定」）
//  書き込みに使う接続を1つだけ持ち、actor の中で書き込みを直列化する。
//  第4段階a：保存の流れの①〜⑤と、判定のあとの読み直し、書き込みの停止までを実装する。
//  ⑥（閉じて判定）は第4段階bで実装する。それまでは、⑥に進むべき場合は「保存の結果が不明」として書き込みを止める。
//  この仮の扱いの経路（COMMIT の失敗のあとトランザクションが終わっている、ROLLBACK の失敗、③の失敗のときに
//  トランザクションが既に終わっている、changes の中でトランザクションが終わった）は未テスト・未検証である（test-design DB-009の第4段階aの範囲）。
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
    case rejectedBeforeStart(PreconditionFailure)        // ① 書き込まずに拒んだ
    case beginFailed(code: Int32?)                       // ② 開始の失敗（トランザクションの外のまま）
    case rolledBack(stage: SaveStage, code: Int32?)      // ③④で失敗し、⑤で取り消せた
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

actor Database {

    private let connection: SQLiteConnection

    // 書き込みを止めている理由。止めていなければ nil。
    // 再開の条件と手順は第4段階bで設計する（それまでは、止めたら再開しない）
    private(set) var writeStopReason: WriteStopReason?

    init(connection: SQLiteConnection) {
        self.connection = connection
    }

    // 1回の保存を行い、保存の結果と、判定のあとの読み直しの結果を返す。
    // changes はトランザクションの中で多くて1回だけ呼ぶ（自動で再実行しない）。changes の中でトランザクションを終えてはいけない。
    // 次の組み合わせを守る（technical-design 4.6）：
    //   保存の結果が不明 → 読み直さず、停止の理由は saveResultUnknown
    //   判定できたあとに読み直しに失敗 → 停止の理由は reloadFailed
    //   ①で拒んだ → 読み直さず、停止の状態を変えない
    func save<Snapshot>(changes: (SQLiteConnection) throws -> Void,
                        reload: (SQLiteConnection) throws -> Snapshot) -> SaveResult<Snapshot> {
        // ① 開始前
        if let failure = precondition() {
            return SaveResult(outcome: .notCommitted(.rejectedBeforeStart(failure)), reload: .notAttempted, writeStopReason: writeStopReason)
        }

        // ② 開始
        do {
            try connection.execute("BEGIN IMMEDIATE")
        } catch {
            guard isInTransaction else {
                return finish(.notCommitted(.beginFailed(code: Self.code(of: error))), reload: reload)
            }
            return finish(rollBack(stage: .changes, error: error), reload: reload)
        }

        // ③ 変更
        do {
            try changes(connection)
        } catch {
            return finish(rollBack(stage: .changes, error: error), reload: reload)
        }
        guard isInTransaction else {
            // changes の中でトランザクションが終わった。確定したかどうかを、ここでは確かめられない
            return finish(.unknown, reload: reload)
        }
        do {
            try connection.execute("UPDATE meta SET value = value + 1 WHERE key = 'revision'")
            guard let handle = connection.handle, sqlite3_changes(handle) == 1 else {
                return finish(rollBack(stage: .revision, error: nil), reload: reload)
            }
        } catch {
            return finish(rollBack(stage: .revision, error: error), reload: reload)
        }

        // ④ 確定
        do {
            try connection.execute("COMMIT")
        } catch {
            guard isInTransaction else {
                // トランザクションが終わっている：確定したかどうかがはっきりしない（⑥は第4段階bで実装する）
                return finish(.unknown, reload: reload)
            }
            return finish(rollBack(stage: .commit, error: error), reload: reload)
        }
        return finish(.committed, reload: reload)
    }

    // ① 書き込まずに拒む理由があれば返す
    private func precondition() -> PreconditionFailure? {
        if let writeStopReason { return .writesStopped(writeStopReason) }
        guard connection.isOpen else { return .closed }
        if isInTransaction { return .inTransaction }
        guard let values = try? connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'"),
              values.count == 1, let revision = Int64(values[0]) else {
            return .revisionUnreadable
        }
        return revision < Int64.max ? nil : .revisionAtLimit
    }

    // ⑤ 取り消し。トランザクションの外に戻れたら「確定していない」とする。
    // 戻れなかった場合と、失敗のときにトランザクションが既に終わっていた場合は、確定したかどうかを確かめられない
    // （⑥は第4段階bで実装する）
    private func rollBack(stage: SaveStage, error: Error?) -> SaveOutcome {
        let code = error.flatMap(Self.code(of:))
        guard isInTransaction else { return .unknown }
        try? connection.execute("ROLLBACK")
        return isInTransaction ? .unknown : .notCommitted(.rolledBack(stage: stage, code: code))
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

    private var isInTransaction: Bool {
        guard let handle = connection.handle else { return false }
        return sqlite3_get_autocommit(handle) == 0
    }

    private static func code(of error: Error) -> Int32? {
        if case let .statementFailed(code, _)? = error as? SQLiteConnectionError { return code }
        return nil
    }
}
