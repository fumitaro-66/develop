//
//  SQLiteConnectionQueryRowsTests.swift
//  週献立めも
//
//  SQLiteConnection.queryRows(_:binding:) の単体テスト（DB-012の読み込みで使う共通の関数）
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class SQLiteConnectionQueryRowsTests: XCTestCase {

    private var directory: URL?
    private var connection: SQLiteConnection?

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteConnectionQueryRowsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory
        let connection = try SQLiteConnection.open(path: directory.appendingPathComponent("test.sqlite").path, create: true)
        self.connection = connection
        try connection.execute("""
            CREATE TABLE sample (id INTEGER NOT NULL, label TEXT, amount REAL);
            INSERT INTO sample (id, label, amount) VALUES (1, 'a', 1.5), (2, NULL, NULL), (3, '', 0);
            """)
    }

    override func tearDownWithError() throws {
        if let connection { XCTAssertEqual(connection.close(), SQLITE_OK) }
        connection = nil
        // このテストが作ったディレクトリだけを削除する
        if let directory {
            try FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    func testMultipleRowsAndColumnsAreReadInOrder() throws {
        let rows = try XCTUnwrap(connection).queryRows("SELECT id, label, amount FROM sample ORDER BY id")
        XCTAssertEqual(rows, [["1", "a", "1.5"], ["2", nil, nil], ["3", "", "0.0"]],
                       "列の型によらず文字列で返り、NULL は nil、空の文字列は \"\" になる")
    }

    func testBoundValuesIncludingNullAreUsed() throws {
        let connection = try XCTUnwrap(connection)
        XCTAssertEqual(try connection.queryRows("SELECT id FROM sample WHERE label = ?", binding: ["a"]), [["1"]])
        XCTAssertEqual(try connection.queryRows("SELECT ? IS NULL, ?", binding: [nil, "x"]), [["1", "x"]], "nil は NULL として結び付けられる")
    }

    func testNoRowsReturnsEmptyArray() throws {
        XCTAssertEqual(try XCTUnwrap(connection).queryRows("SELECT id, label FROM sample WHERE id > 100"), [])
    }

    func testFailingSQLThrowsSQLiteError() throws {
        let connection = try XCTUnwrap(connection)
        XCTAssertThrowsError(try connection.queryRows("SELECT missing_column FROM sample")) { error in
            guard case .statementFailed(let code, _)? = error as? SQLiteConnectionError else {
                return XCTFail("SQLiteのエラーになる: \(error)")
            }
            XCTAssertEqual(code, SQLITE_ERROR)
        }
        // 読み取りの途中のエラー（sqlite3_step が SQLITE_DONE 以外を返す）
        XCTAssertThrowsError(try connection.queryRows("SELECT CASE WHEN id = 2 THEN abs(-9223372036854775807 - 1) ELSE id END FROM sample ORDER BY id")) { error in
            guard case .statementFailed? = error as? SQLiteConnectionError else {
                return XCTFail("SQLiteのエラーになる: \(error)")
            }
        }
    }
}
