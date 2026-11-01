//
//  AppModelTests.swift
//  週献立めも
//
//  L-001〜L-003・L-005・L-006：起動の処理と起動の種類の単体テスト（technical-design 4.6「起動の処理」）
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  保存先を選ぶ処理と Database を開く処理は、呼ばれた回数と開いた Database を記録するものに差し替える。
//  注入（DatabaseOperations の差し替え）を使うテストは、テスト名に Injected を付け、結果の記録で区別する。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class AppModelTests: XCTestCase {

    private var root: URL?

    private struct TestError: Error {}

    // 呼ばれた回数と、開いた Database を記録する
    private final class Recorder {
        var chooseCount = 0
        var openCount = 0
        var opened: [Database] = []
    }

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        self.root = root
    }

    override func tearDownWithError() throws {
        // このテストが作ったディレクトリだけを削除する
        if let root {
            try FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    // MARK: - 補助

    private func choice(_ relativeDirectory: String) throws -> DatabaseLocation.Choice {
        let directory = try XCTUnwrap(root).appendingPathComponent(relativeDirectory, isDirectory: true)
        return DatabaseLocation.Choice(directory: directory, file: directory.appendingPathComponent("weekly-menu.sqlite"),
                                       isUITest: false)
    }

    private static func recipe(_ id: String, _ name: String) -> RecipeRecord {
        RecipeRecord(id: "00000000-0000-0000-0000-00000000000\(id)", name: name, baselineServings: 2,
                     referenceURL: nil, notes: nil, ingredients: [])
    }

    // 正しいデータベースを作り、レシピを保存の順に保存する（作った Database は返さずに手放す）
    private func makeDatabase(at choice: DatabaseLocation.Choice, recipes: [RecipeRecord]) async throws {
        try FileManager.default.createDirectory(at: choice.directory, withIntermediateDirectories: true)
        let database = try Database(path: choice.file.path)
        for recipe in recipes {
            let result = await database.save(changes: { try RecipeStore.addRecipe(recipe, in: $0) }, reload: { _ in () })
            XCTAssertEqual(result.outcome, .committed)
        }
    }

    // 確認用の別の接続で、保存先の状態を読む
    private struct Stored: Equatable {
        let recipes: [[String?]]
        let revision: String
    }

    private func stored(_ choice: DatabaseLocation.Choice) throws -> Stored {
        let connection = try SQLiteConnection.open(path: choice.file.path, create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        return Stored(
            recipes: try connection.queryRows("SELECT id, name, baseline_servings FROM recipe ORDER BY id"),
            revision: try XCTUnwrap(connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'").first))
    }

    @MainActor
    private func makeModel(mode: LaunchMode = .normal, recorder: Recorder,
                           choose: @escaping () throws -> DatabaseLocation.Choice,
                           operations: @escaping (Int) -> DatabaseOperations = { _ in .live },
                           openFails: @escaping (Int) -> Bool = { _ in false }) -> AppModel {
        AppModel(mode: mode,
                 chooseLocation: { recorder.chooseCount += 1; return try choose() },
                 openDatabase: { path in
                     recorder.openCount += 1
                     if openFails(recorder.openCount) { throw TestError() }
                     let database = try Database(path: path, operations: operations(recorder.openCount))
                     recorder.opened.append(database)
                     return database
                 })
    }

    @MainActor
    private func failedStage(_ model: AppModel) -> LaunchStage? {
        if case let .failed(failure) = model.state { return failure.stage }
        return nil
    }

    // MARK: - L-001 新しい保存先

    @MainActor
    func testL001_NewLocationCreatesFolderAndDatabase() async throws {
        let target = try choice("a/b/WeeklyMenu")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(root).appendingPathComponent("a").path))
        let recorder = Recorder()
        let model = makeModel(recorder: recorder, choose: { target })

        await model.launch()

        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(model.recipes, [])
        XCTAssertNotNil(model.database)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.file.path), "途中のフォルダを含めて作られる")
        let connection = try SQLiteConnection.open(path: target.file.path, create: false)
        XCTAssertEqual(try connection.readPragma("user_version"), "1", "構成の版が1")
        XCTAssertEqual(connection.close(), SQLITE_OK)
        XCTAssertEqual(recorder.chooseCount, 1)
        XCTAssertEqual(recorder.openCount, 1)
    }

    // MARK: - L-002 既存のデータと並び順

    private static func ids(_ suffixes: [String]) -> [String] {
        suffixes.map { "00000000-0000-0000-0000-00000000000\($0)" }
    }

    // Swift の文字列の比較（Unicode の順）のため、「ぶ」（U+3076）は「カ」（U+30AB）より前になる。五十音の順は保証しない
    func testL002_SortedByNameThenID() {
        let sorted = AppModel.sorted([Self.recipe("3", "カレー"), Self.recipe("2", "ぶり大根"), Self.recipe("1", "カレー"),
                                      Self.recipe("4", "Apple")])
        XCTAssertEqual(sorted.map(\.id), Self.ids(["4", "2", "1", "3"]))
    }

    @MainActor
    func testL002_ExistingDataIsLoadedInOrderWithoutChanges() async throws {
        let target = try choice("WeeklyMenu")
        try await makeDatabase(at: target, recipes: [Self.recipe("3", "カレー"), Self.recipe("2", "ぶり大根"),
                                                     Self.recipe("1", "カレー")])
        let before = try stored(target)
        let recorder = Recorder()
        let model = makeModel(recorder: recorder, choose: { target })

        await model.launch()

        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(model.recipes.map(\.id), Self.ids(["2", "1", "3"]), "レシピ名の昇順、同じ名前は ID の昇順")
        XCTAssertEqual(try stored(target), before, "データと revision は変わらない")
    }

    // MARK: - L-003 読み込みの失敗と再試行

    @MainActor
    func testL003a_OpenFailureThenRetryReopens() async throws {
        let target = try choice("WeeklyMenu")
        try FileManager.default.createDirectory(at: target.directory, withIntermediateDirectories: true)
        let garbage = Data(String(repeating: "not a database file. ", count: 200).utf8)
        try garbage.write(to: target.file)
        let recorder = Recorder()
        let model = makeModel(recorder: recorder, choose: { target })

        await model.launch()

        XCTAssertEqual(failedStage(model), .open)
        XCTAssertEqual(model.recipes, [], "空のレシピ一覧として表示する状態にしない（状態は起動の失敗）")
        XCTAssertNil(model.database)
        XCTAssertEqual(try Data(contentsOf: target.file), garbage, "壊れたファイルは上書きも作り直しもされない")

        // 正しいデータベースに置き換えてから再試行する
        try FileManager.default.removeItem(at: target.file)
        try await makeDatabase(at: target, recipes: [Self.recipe("1", "カレー")])
        await model.retry()

        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(model.recipes, [Self.recipe("1", "カレー")])
        XCTAssertEqual(recorder.chooseCount, 1, "再試行では保存先を選び直さない")
        XCTAssertEqual(recorder.openCount, 2, "再試行で新しく開き直す")
        XCTAssertTrue(model.database === recorder.opened.last)
    }

    @MainActor
    func testL003b_Injected_ReadFailureThenRetryUsesNewDatabase() async throws {
        let target = try choice("WeeklyMenu")
        try await makeDatabase(at: target, recipes: [Self.recipe("1", "カレー")])
        let before = try stored(target)
        let recorder = Recorder()
        // 1回目に開く Database だけ、拒む仕組みを外す処理が失敗する（注入。DB-013-5と同じ）
        let model = makeModel(recorder: recorder, choose: { target }, operations: { count in
            var operations = DatabaseOperations.live
            if count == 1 { operations.removeReadAuthorizer = { _ in SQLITE_ERROR } }
            return operations
        })

        await model.launch()

        XCTAssertEqual(failedStage(model), .read)
        XCTAssertEqual(model.recipes, [])
        XCTAssertNil(model.database, "1回目の Database は持たない")
        let first = try XCTUnwrap(recorder.opened.first)
        let firstIsUnusable = await first.isUnusable
        XCTAssertTrue(firstIsUnusable, "1回目の Database は使えない状態になっている")

        await model.retry()

        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(model.recipes, [Self.recipe("1", "カレー")])
        XCTAssertEqual(recorder.chooseCount, 1, "再試行では保存先を選び直さない")
        XCTAssertEqual(recorder.openCount, 2)
        let current = try XCTUnwrap(model.database)
        XCTAssertTrue(current === recorder.opened.last, "2回目に開いた Database を持つ")
        XCTAssertFalse(current === first, "1回目とは異なる新しいインスタンス")
        XCTAssertEqual(try stored(target), before, "データと revision は変わらない")
    }

    // MARK: - L-005 起動の種類

    func testL005_LaunchModeDecision() {
        let argument = DatabaseLocation.uiTestArgument
        let environment = ["XCTestConfigurationFilePath": "/path/to/test.xctestconfiguration"]
        XCTAssertEqual(LaunchMode.decide(arguments: ["/app", argument], environment: [:]), .uiTest)
        XCTAssertEqual(LaunchMode.decide(arguments: ["/app", argument], environment: environment), .uiTest, "引数を優先する")
        XCTAssertEqual(LaunchMode.decide(arguments: ["/app"], environment: environment), .unitTestHost)
        XCTAssertEqual(LaunchMode.decide(arguments: ["/app"], environment: [:]), .normal)
    }

    // MARK: - L-006 保存先を選べなかった場合の再試行

    @MainActor
    func testL006_LocationFailureThenRetryChoosesAgain() async throws {
        let target = try choice("WeeklyMenu")
        let recorder = Recorder()
        let model = makeModel(recorder: recorder, choose: {
            if recorder.chooseCount == 1 { throw TestError() }
            return target
        })

        await model.launch()

        XCTAssertEqual(failedStage(model), .location)
        XCTAssertNil(model.database)
        XCTAssertEqual(recorder.openCount, 0, "Database を開く処理は呼ばれない")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.path), "フォルダもデータベースも作られない")

        await model.retry()

        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(recorder.chooseCount, 2, "再試行で保存先をもう一度選ぶ")
        XCTAssertEqual(recorder.openCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.file.path))
    }

    // MARK: - 補助のテスト（IDなし）

    @MainActor
    func testLaunchTwiceAndRetryWhileLoadedDoNothing() async throws {
        let target = try choice("WeeklyMenu")
        let recorder = Recorder()
        let model = makeModel(recorder: recorder, choose: { target })

        await model.launch()
        await model.launch()
        await model.retry()

        XCTAssertEqual(model.state, .loaded)
        XCTAssertEqual(recorder.chooseCount, 1)
        XCTAssertEqual(recorder.openCount, 1)
    }

    @MainActor
    func testUnitTestHostDoesNotStartLaunch() async throws {
        let target = try choice("WeeklyMenu")
        let recorder = Recorder()
        let model = makeModel(mode: .unitTestHost, recorder: recorder, choose: { target })

        await model.launch()

        XCTAssertEqual(model.state, .launching, "起動の処理を始めない")
        XCTAssertEqual(recorder.chooseCount, 0, "保存先を選ぶ処理（既定では DatabaseLocation.current）は呼ばれない")
        XCTAssertEqual(recorder.openCount, 0, "Database は作られない")
        XCTAssertNil(model.database)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.path), "フォルダは作られない")
    }

    func testDatabaseLocationCurrentReturnsApplicationSupportWithoutCreating() throws {
        try XCTSkipIf(ProcessInfo.processInfo.arguments.contains(DatabaseLocation.uiTestArgument),
                      "UIテスト用の起動の引数があるため、片付けが動かないようにスキップする")
        let applicationSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: false)
        let folder = applicationSupport.appendingPathComponent("WeeklyMenu", isDirectory: true)
        let existedBefore = FileManager.default.fileExists(atPath: folder.path)

        let choice = try DatabaseLocation.current()

        XCTAssertEqual(choice.directory.standardizedFileURL, folder.standardizedFileURL)
        XCTAssertEqual(choice.file.lastPathComponent, "weekly-menu.sqlite")
        XCTAssertFalse(choice.isUITest)
        XCTAssertEqual(FileManager.default.fileExists(atPath: folder.path), existedBefore, "フォルダを作らない")
        print("補助：current() の保存先 = \(choice.file.path)、WeeklyMenu フォルダは呼ぶ前から \(existedBefore ? "あった" : "なかった")")
    }
}
