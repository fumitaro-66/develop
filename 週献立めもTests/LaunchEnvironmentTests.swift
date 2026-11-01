//
//  LaunchEnvironmentTests.swift
//  週献立めも
//
//  L-007：実際の単体テストの起動での起動の種類（technical-design 4.6「起動の処理」「画面への接続」）
//
//  単体テストは、アプリを動かしたまま実行する設定（TEST_HOST）のため、テストはアプリのプロセスの中で動く。
//  まずアプリのプロセスの中で動いていることを確かめ、そのうえで、Xcode が実際にそのプロセスへ渡した起動の引数と環境変数から決めた起動の種類を確かめる。
//  ファイルには何も作らず、何も削除しない。
//

import XCTest
@testable import WeeklyMenu

final class LaunchEnvironmentTests: XCTestCase {

    func testL007_HostProcessIsUnitTestHost() throws {
        // アプリのプロセスであること
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.example.weeklymenu")
        XCTAssertEqual(Bundle.main.bundleURL.lastPathComponent, "週献立めも.app")
        // テストのバンドルが、そのアプリの PlugIns の中にあること
        let testBundle = Bundle(for: Self.self).bundleURL.standardizedFileURL
        let plugIns = try XCTUnwrap(Bundle.main.builtInPlugInsURL).standardizedFileURL
        XCTAssertEqual(testBundle.lastPathComponent, "週献立めもTests.xctest")
        XCTAssertEqual(testBundle.deletingLastPathComponent(), plugIns, "テストのバンドル: \(testBundle.path)")

        XCTAssertEqual(LaunchMode.current, .unitTestHost)
        print("L-007：アプリ = \(Bundle.main.bundleURL.path)、テストのバンドル = \(testBundle.path)、起動の種類 = \(LaunchMode.current)")
    }
}
