//
//  DatabaseSetupTests.swift
//  週献立めも
//
//  DB-001・DB-011：データベースの接続の設定の単体テスト（第1段階）
//  test-design DB-001・DB-011、technical-design 4.6「接続の管理」
//
//  通常のユニットテストとして毎回実行する（診断テスト D-004〜D-016 とは役割が異なる）。
//  テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  アプリの通常のデータベースやユーザーのデータには触れない。
//

import XCTest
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
        let connection = try SQLiteConnection.open(path: databasePath())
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
        XCTAssertThrowsError(try SQLiteConnection.open(path: ":memory:")) { error in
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
}
