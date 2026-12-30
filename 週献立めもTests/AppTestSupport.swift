//
//  AppTestSupport.swift
//  週献立めも
//
//  第1段階の残り〜第5段階の単体テストで共通に使う補助
//  テストごとに独立した一時ディレクトリにデータベースを作り、本物の AppModel を起動する。終了時にそのディレクトリだけを削除する。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

@MainActor
final class AppTestEnvironment {
    let root: URL
    let choice: DatabaseLocation.Choice
    let model: AppModel

    // seedInitialData：新しいデータベースに初期の調味料を入れるか（アプリの起動と同じにするなら true）
    init(seedInitialData: Bool = false, operations: DatabaseOperations = .live) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AppTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let directory = root.appendingPathComponent("WeeklyMenu", isDirectory: true)
        choice = DatabaseLocation.Choice(directory: directory, file: directory.appendingPathComponent("weekly-menu.sqlite"), isUITest: false)
        let choice = self.choice
        model = AppModel(mode: .normal, chooseLocation: { choice },
                         openDatabase: { try Database(path: $0, operations: operations, seedInitialData: seedInitialData) })
        await model.launch()
        XCTAssertEqual(model.state, .loaded)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    // 確認用の別の接続で、保存先を直接読む
    func query(_ sql: String) throws -> [[String?]] {
        let connection = try SQLiteConnection.open(path: choice.file.path, create: false)
        defer { _ = connection.close() }
        return try connection.queryRows(sql)
    }

    // 確認用の別の接続で SQL を実行する（テストのための準備や、不正な値を直接入れるため）
    func execute(_ sql: String) throws {
        let connection = try SQLiteConnection.open(path: choice.file.path, create: false)
        defer { _ = connection.close() }
        try connection.execute(sql)
    }

    // 保存先から読み直して画面の状態を作り直す（直接 SQL で入れたデータを AppModel に読ませる）
    func reload() async throws {
        let database = try XCTUnwrap(model.database)
        model.apply(try await database.read(AppDataStore.load))
    }
}

enum TestData {
    static func id(_ n: Int) -> String { String(format: "00000000-0000-0000-0000-%012d", n) }

    static func numeric(_ n: Int, _ name: String, _ amount: String, _ unit: String, order: Int) -> RecipeIngredientRecord {
        RecipeIngredientRecord(id: id(n), ingredientName: name, quantityType: "numeric", numericAmount: amount, unit: unit,
                               textAmount: nil, displayOrder: order)
    }

    static func text(_ n: Int, _ name: String, _ amount: String, order: Int) -> RecipeIngredientRecord {
        RecipeIngredientRecord(id: id(n), ingredientName: name, quantityType: "text", numericAmount: nil, unit: nil,
                               textAmount: amount, displayOrder: order)
    }

    static func recipe(_ n: Int, _ name: String, servings: Int = 2, _ ingredients: [RecipeIngredientRecord] = []) -> RecipeRecord {
        RecipeRecord(id: id(n), name: name, baselineServings: servings, referenceURL: nil, notes: nil, ingredients: ingredients)
    }
}
