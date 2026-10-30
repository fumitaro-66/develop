//
//  SQLiteConnection.swift
//  週献立めも
//
//  SQLiteの接続を薄く包む型（technical-design 4.6「接続の管理」）
//  接続を開くたびに journal_mode・foreign_keys・synchronous を設定し、読み直して期待値と一致することを確かめる。
//  一致しなければ接続を閉じ、開けなかった場合と同じエラーにする（利用可能として扱わない）。
//  保存の流れ・開き直し・SQL文の後片付けは、保存処理を実装する段階で加える。
//

import Foundation
import SQLite3

// 接続の失敗
enum SQLiteConnectionError: Error, Equatable {
    case openFailed(code: Int32, message: String)
    case settingMismatch(name: String, expected: String, actual: String)
    case statementFailed(code: Int32, message: String)
}

final class SQLiteConnection {

    // 接続を開くたびに設定する値と、読み直したときの期待値（technical-design 4.6）
    struct RequiredSetting: Equatable {
        let name: String
        let value: String
        let expected: String
    }

    static let requiredSettings = [
        RequiredSetting(name: "journal_mode", value: "DELETE", expected: "delete"),
        RequiredSetting(name: "foreign_keys", value: "ON", expected: "1"),
        RequiredSetting(name: "synchronous", value: "EXTRA", expected: "3"),
    ]

    private(set) var handle: OpaquePointer?

    var isOpen: Bool { handle != nil }

    private init(handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        // 閉じ忘れた場合の後始末。閉じた結果の判定には使わない
        if let handle { sqlite3_close_v2(handle) }
    }

    // 接続を開き、設定を確かめる。設定が期待値と一致しなければ、閉じてからエラーにする。
    // create が false のときは、ファイルがなければ作らずにエラーにする（既存のファイルを開く処理で、新しいファイルを作らないため）
    static func open(path: String, create: Bool) throws -> SQLiteConnection {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "開けませんでした"
            sqlite3_close(handle)
            throw SQLiteConnectionError.openFailed(code: code, message: message)
        }
        let connection = SQLiteConnection(handle: handle)
        do {
            try connection.configure()
        } catch {
            _ = connection.close()
            throw error
        }
        return connection
    }

    // 設定を行い、読み直して確かめる
    func configure() throws {
        for setting in Self.requiredSettings {
            try execute("PRAGMA \(setting.name) = \(setting.value)")
        }
        var actual: [String: String] = [:]
        for setting in Self.requiredSettings {
            actual[setting.name] = try readPragma(setting.name)
        }
        try Self.verify(actual)
    }

    // 読み直した設定が期待値と一致するかを確かめる
    static func verify(_ actual: [String: String]) throws {
        for setting in requiredSettings {
            let value = actual[setting.name] ?? ""
            guard value == setting.expected else {
                throw SQLiteConnectionError.settingMismatch(name: setting.name, expected: setting.expected, actual: value)
            }
        }
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw lastError()
        }
    }

    func readPragma(_ name: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA \(name)", -1, &statement, nil) == SQLITE_OK else {
            throw lastError()
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw lastError()
        }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
    }

    // 値を結び付けて1つのSQL文を実行し、変更した行の数を返す。SQL文は使い終わったらその場で終了させる
    @discardableResult
    func execute(_ sql: String, binding values: [String?]) throws -> Int32 {
        let statement = try prepare(sql, binding: values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
        return sqlite3_changes(handle)
    }

    // 1列目の値をすべて文字列で読む。最後まで読み終えなかった場合（読み取りの途中のエラー）はエラーにする
    func queryStrings(_ sql: String, binding values: [String?] = []) throws -> [String] {
        let statement = try prepare(sql, binding: values)
        defer { sqlite3_finalize(statement) }
        var results: [String] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            results.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw lastError() }
        return results
    }

    // すべての行の、すべての列を読む。NULL は nil、それ以外の値は列の型によらず文字列にする（sqlite3_column_text の変換）。
    // 最後まで読み終えなかった場合（読み取りの途中のエラー）はエラーにする
    func queryRows(_ sql: String, binding values: [String?] = []) throws -> [[String?]] {
        let statement = try prepare(sql, binding: values)
        defer { sqlite3_finalize(statement) }
        let columnCount = sqlite3_column_count(statement)
        var rows: [[String?]] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            rows.append((0..<columnCount).map { column in
                guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
                return sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw lastError() }
        return rows
    }

    // sqlite3_close を呼ぶ。SQLITE_OK のときだけ接続を閉じたものとして扱う（sqlite3_close_v2 は使わない）
    func close() -> Int32 {
        guard let handle else { return SQLITE_OK }
        let code = sqlite3_close(handle)
        if code == SQLITE_OK { self.handle = nil }
        return code
    }

    // SQL文を準備し、文字列の値を順に結び付ける（nil は NULL）。失敗したら終了させてからエラーにする
    private func prepare(_ sql: String, binding values: [String?]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw lastError()
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code = value.map { sqlite3_bind_text(statement, index, $0, -1, Self.transient) } ?? sqlite3_bind_null(statement, index)
            guard code == SQLITE_OK else {
                let error = lastError()
                sqlite3_finalize(statement)
                throw error
            }
        }
        return statement
    }

    // 結び付けた文字列を SQLite に写させる（SQLITE_TRANSIENT。Swiftに取り込まれないマクロのため値を直接書く）
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func lastError() -> SQLiteConnectionError {
        .statementFailed(code: sqlite3_extended_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
    }
}
