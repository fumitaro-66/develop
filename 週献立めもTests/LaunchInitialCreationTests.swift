//
//  LaunchInitialCreationTests.swift
//  週献立めも
//
//  L-010：初回の作成の失敗の判定（2026-12-31 ユーザー承認。screen-design §8「初回起動でデータベースを作れない場合」）
//  保存されたデータがまだない状態でのフォルダの作成・データベースの作成の失敗だけを初回の作成の失敗とし、
//  既存のデータベースを開けない失敗（DBアクセスエラーなど）とは区別することを確かめる（ポップアップの表示は手動で確かめる）。
//

import XCTest
@testable import WeeklyMenu

@MainActor
final class LaunchInitialCreationTests: XCTestCase {

    private var root: URL?

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LaunchInitialCreationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        self.root = root
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
        root = nil
    }

    private struct TestError: Error {}

    private func choice() throws -> DatabaseLocation.Choice {
        let directory = try XCTUnwrap(root).appendingPathComponent("WeeklyMenu", isDirectory: true)
        return DatabaseLocation.Choice(directory: directory, file: directory.appendingPathComponent("weekly-menu.sqlite"), isUITest: false)
    }

    private func failure(_ model: AppModel) -> LaunchFailure? {
        if case let .failed(failure) = model.state { return failure }
        return nil
    }

    // ファイルがない状態でデータベースの作成に失敗した：初回の作成の失敗。再試行で作成できれば起動する
    func testCreationFailureWithoutFileIsInitial() async throws {
        let target = try choice()
        var attempts = 0
        let model = AppModel(mode: .normal, chooseLocation: { target }, openDatabase: { path in
            attempts += 1
            if attempts == 1 { throw TestError() }
            return try Database(path: path, seedInitialData: true)
        })
        await model.launch()
        XCTAssertEqual(failure(model)?.stage, .open)
        XCTAssertEqual(failure(model)?.isInitialCreation, true)

        await model.retry()
        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(model.data.seasonings.count, 5)
    }

    // 前回の作成の途中で失敗して空のまま残ったファイル：初回の作成の失敗として扱う
    func testEmptyLeftoverFileIsInitial() async throws {
        let target = try choice()
        try FileManager.default.createDirectory(at: target.directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: target.file.path, contents: Data()))
        XCTAssertTrue(DatabaseSchema.isUninitializedFile(path: target.file.path))
        let model = AppModel(mode: .normal, chooseLocation: { target }, openDatabase: { _ in throw TestError() })
        await model.launch()
        XCTAssertEqual(failure(model)?.isInitialCreation, true)
    }

    // 既存のデータベースを開けない（DBアクセスエラーなど）：初回の作成の失敗ではない（全画面のエラー）
    func testFailureWithExistingDatabaseIsNotInitial() async throws {
        let target = try choice()
        try FileManager.default.createDirectory(at: target.directory, withIntermediateDirectories: true)
        _ = try Database(path: target.file.path)
        XCTAssertFalse(DatabaseSchema.isUninitializedFile(path: target.file.path), "初期化済みのデータベース")
        let model = AppModel(mode: .normal, chooseLocation: { target }, openDatabase: { _ in throw TestError() })
        await model.launch()
        XCTAssertEqual(failure(model)?.stage, .open)
        XCTAssertEqual(failure(model)?.isInitialCreation, false)
    }

    // 壊れたファイル（データベースでない）：空かどうかを確かめられないため、既存のデータの失敗として扱う。上書きもしない
    func testCorruptFileIsNotInitialAndIsKept() async throws {
        let target = try choice()
        try FileManager.default.createDirectory(at: target.directory, withIntermediateDirectories: true)
        let garbage = Data(repeating: 0x41, count: 4096)
        XCTAssertTrue(FileManager.default.createFile(atPath: target.file.path, contents: garbage))
        XCTAssertFalse(DatabaseSchema.isUninitializedFile(path: target.file.path))
        let model = AppModel(mode: .normal, chooseLocation: { target })
        await model.launch()
        XCTAssertEqual(failure(model)?.stage, .open)
        XCTAssertEqual(failure(model)?.isInitialCreation, false)
        XCTAssertEqual(try Data(contentsOf: target.file), garbage, "既存のファイルを上書きしない")
    }

    // ファイルがない状態でフォルダを作れない：初回の作成の失敗
    func testFolderFailureWithoutFileIsInitial() async throws {
        let target = try choice()
        // フォルダの場所に同じ名前のファイルを置いて、フォルダの作成を失敗させる
        XCTAssertTrue(FileManager.default.createFile(atPath: target.directory.path, contents: Data()))
        let model = AppModel(mode: .normal, chooseLocation: { target })
        await model.launch()
        XCTAssertEqual(failure(model)?.stage, .folder)
        XCTAssertEqual(failure(model)?.isInitialCreation, true)
    }

    // 保存先を選べない・読み込めない失敗は、初回の作成の失敗にしない
    func testLocationFailureIsNotInitial() async throws {
        let model = AppModel(mode: .normal, chooseLocation: { throw TestError() })
        await model.launch()
        XCTAssertEqual(failure(model)?.stage, .location)
        XCTAssertEqual(failure(model)?.isInitialCreation, false)
    }
}
