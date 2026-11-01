//
//  DatabaseLocationTests.swift
//  週献立めも
//
//  L-004：保存先の場所の選び方の単体テスト（technical-design 4.6「データベースのファイルの場所と起動」）
//  test-design L-004 (1)〜(7)
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、その中に偽の Application Support と偽の一時ディレクトリを作って渡す。
//  そのテストが作ったディレクトリだけを終了時に削除する。本物の Application Support とアプリの一時ディレクトリのUIテスト用のフォルダには触れない。
//  削除の処理は、呼ばれたパスを記録してから本物の削除を行うものに差し替える。
//

import XCTest
@testable import WeeklyMenu

final class DatabaseLocationTests: XCTestCase {

    private var root: URL?
    private var removed: [String] = []

    private static let uuidA = "11111111-1111-1111-1111-111111111111"
    private static let uuidB = "22222222-2222-2222-2222-222222222222"
    private static let uuidC = "33333333-3333-3333-3333-333333333333"

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseLocationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        self.root = root
        removed = []
    }

    override func tearDownWithError() throws {
        // このテストが作ったディレクトリだけを削除する
        if let root {
            try FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    // MARK: - 補助

    private func url(_ relativePath: String) throws -> URL {
        try XCTUnwrap(root).appendingPathComponent(relativePath)
    }

    private var applicationSupport: URL { get throws { try url("ApplicationSupport") } }
    private var temporary: URL { get throws { try url("tmp") } }
    private var base: URL { get throws { try url("tmp/WeeklyMenuUITest") } }

    private func makeFolder(_ relativePath: String) throws {
        try FileManager.default.createDirectory(at: url(relativePath), withIntermediateDirectories: true)
    }

    private func makeFile(_ relativePath: String) throws {
        let file = try url(relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data("test".utf8)))
    }

    private func makeLink(_ relativePath: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(at: url(relativePath), withDestinationURL: url(destination))
    }

    // テストの一時ディレクトリの中のすべての項目（シンボリックリンクはたどらない）
    private func snapshot() throws -> Set<String> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: XCTUnwrap(root).path))
    }

    // 呼ばれたパスを記録してから、本物の削除を行う
    private func recordingRemove(_ url: URL) throws {
        removed.append(url.path)
        try FileManager.default.removeItem(at: url)
    }

    private func choose(_ arguments: [String]) throws -> DatabaseLocation.Choice {
        try DatabaseLocation.choose(arguments: arguments, applicationSupport: applicationSupport, temporary: temporary,
                                    remove: recordingRemove)
    }

    private func chooseError(_ arguments: [String]) throws -> DatabaseLocationError? {
        do {
            _ = try choose(arguments)
            return nil
        } catch let error as DatabaseLocationError {
            return error
        }
    }

    private func assertStandard(_ choice: DatabaseLocation.Choice, file: StaticString = #filePath, line: UInt = #line) throws {
        let directory = try applicationSupport.appendingPathComponent("WeeklyMenu", isDirectory: true)
        XCTAssertEqual(choice.directory, directory, file: file, line: line)
        XCTAssertEqual(choice.file, directory.appendingPathComponent("weekly-menu.sqlite", isDirectory: false), file: file, line: line)
        XCTAssertFalse(choice.isUITest, file: file, line: line)
    }

    // 新しいUIテスト用の保存先であることを確かめ、新しいUUIDを返す
    private func assertNewUITestLocation(_ choice: DatabaseLocation.Choice,
                                         file: StaticString = #filePath, line: UInt = #line) throws -> String {
        XCTAssertTrue(choice.isUITest, file: file, line: line)
        XCTAssertEqual(choice.directory.deletingLastPathComponent().path, try base.path, "基準のフォルダの直下", file: file, line: line)
        XCTAssertEqual(choice.file, choice.directory.appendingPathComponent("weekly-menu.sqlite", isDirectory: false),
                       file: file, line: line)
        let name = choice.directory.lastPathComponent
        XCTAssertTrue(DatabaseLocation.isRunFolderName(name), "run- と UUID().uuidString の形式: \(name)", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: choice.directory.path), "フォルダは作られない", file: file, line: line)
        return String(name.dropFirst("run-".count))
    }

    // MARK: - 名前の判定

    func testRunFolderNameMatchesOnlyUppercaseUUID() {
        XCTAssertTrue(DatabaseLocation.isRunFolderName("run-\(Self.uuidA)"))
        XCTAssertTrue(DatabaseLocation.isRunFolderName("run-\(UUID().uuidString)"))
        XCTAssertFalse(DatabaseLocation.isRunFolderName("run-abcdef01-2345-6789-abcd-ef0123456789"), "小文字のUUID")
        XCTAssertFalse(DatabaseLocation.isRunFolderName("run-abc"))
        XCTAssertFalse(DatabaseLocation.isRunFolderName("run-"))
        XCTAssertFalse(DatabaseLocation.isRunFolderName(Self.uuidA))
        XCTAssertFalse(DatabaseLocation.isRunFolderName("Run-\(Self.uuidA)"))
        XCTAssertFalse(DatabaseLocation.isRunFolderName("run-\(Self.uuidA)x"))
        XCTAssertFalse(DatabaseLocation.isRunFolderName("run-\(Self.uuidA.replacingOccurrences(of: "-", with: ""))"))
    }

    // MARK: - L-004 (1)(2) 通常の起動

    func testL004_1_NoArgumentChoosesApplicationSupportWithoutRemoving() throws {
        try makeFolder("tmp/WeeklyMenuUITest/run-\(Self.uuidA)")
        try makeFile("tmp/WeeklyMenuUITest/run-\(Self.uuidA)/weekly-menu.sqlite")
        try makeFolder("tmp/WeeklyMenuUITest/other")
        try makeFolder("ApplicationSupport")
        let before = try snapshot()

        let choice = try choose(["/path/to/app"])

        try assertStandard(choice)
        XCTAssertEqual(removed, [], "削除の処理は呼ばれない")
        XCTAssertEqual(try snapshot(), before, "用意したものはすべて残り、新しいものも作られない")
    }

    func testL004_2_SimilarArgumentsChooseApplicationSupportWithoutRemoving() throws {
        try makeFolder("tmp/WeeklyMenuUITest/run-\(Self.uuidA)")
        let before = try snapshot()

        for argument in ["-WeeklyMenuUITestDatabaseX", "WeeklyMenuUITestDatabase", "-WeeklyMenuUITestDatabase=1"] {
            let choice = try choose(["/path/to/app", argument])
            try assertStandard(choice)
        }

        XCTAssertEqual(removed, [], "削除の処理は呼ばれない")
        XCTAssertEqual(try snapshot(), before)
    }

    // MARK: - L-004 (3) UIテスト用の起動の片付け

    func testL004_3_UITestArgumentRemovesOnlyRunFoldersDirectlyUnderBase() throws {
        // 消すもの
        try makeFolder("tmp/WeeklyMenuUITest/run-\(Self.uuidA)")
        try makeFile("tmp/WeeklyMenuUITest/run-\(Self.uuidA)/weekly-menu.sqlite")
        try makeFolder("tmp/WeeklyMenuUITest/run-\(Self.uuidB)")
        // 残すもの（基準のフォルダの直下）
        try makeFolder("tmp/WeeklyMenuUITest/run-abc")
        try makeFolder("tmp/WeeklyMenuUITest/run-cccccccc-cccc-cccc-cccc-cccccccccccc")   // 小文字のUUID
        try makeFolder("tmp/WeeklyMenuUITest/other")
        try makeFile("tmp/WeeklyMenuUITest/run-\(Self.uuidC)")
        try makeFolder("outside/linked")
        try makeFile("outside/linked/keep.txt")
        try makeLink("tmp/WeeklyMenuUITest/run-44444444-4444-4444-4444-444444444444", to: "outside/linked")
        try makeFolder("tmp/WeeklyMenuUITest/nested/run-\(Self.uuidA)")
        // 残すもの（範囲の外）
        try makeFolder("tmp/run-\(Self.uuidA)")
        try makeFile("ApplicationSupport/WeeklyMenu/weekly-menu.sqlite")
        let before = try snapshot()

        let choice = try choose(["/path/to/app", DatabaseLocation.uiTestArgument])

        let expectedRemoved = try [Self.uuidA, Self.uuidB].map { try base.appendingPathComponent("run-\($0)").path }
        XCTAssertEqual(removed, expectedRemoved, "削除されるのは基準のフォルダの直下の run-<UUID> フォルダの2つだけ")
        let expectedRemaining = before.subtracting([
            "tmp/WeeklyMenuUITest/run-\(Self.uuidA)",
            "tmp/WeeklyMenuUITest/run-\(Self.uuidA)/weekly-menu.sqlite",
            "tmp/WeeklyMenuUITest/run-\(Self.uuidB)",
        ])
        XCTAssertEqual(try snapshot(), expectedRemaining, "残すものとリンク先の中身はすべて残る")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try url("outside/linked/keep.txt").path))

        let newUUID = try assertNewUITestLocation(choice)
        XCTAssertFalse([Self.uuidA, Self.uuidB, Self.uuidC, "44444444-4444-4444-4444-444444444444"].contains(newUUID),
                       "新しいUUIDは用意したどのUUIDとも異なる")
    }

    // MARK: - L-004 (4)(5) 基準のフォルダが異常な場合

    func testL004_4_BaseFolderSymbolicLinkIsError() throws {
        try makeFolder("outside/run-\(Self.uuidA)")
        try makeFile("outside/run-\(Self.uuidA)/weekly-menu.sqlite")
        try makeFolder("tmp")
        try makeLink("tmp/WeeklyMenuUITest", to: "outside")
        let before = try snapshot()

        let error = try chooseError(["/path/to/app", DatabaseLocation.uiTestArgument])

        XCTAssertEqual(error, .baseFolderNotDirectory(path: try base.path))
        XCTAssertEqual(removed, [], "削除の処理は呼ばれない")
        XCTAssertEqual(try snapshot(), before, "リンク先の中身は残る")
    }

    func testL004_5_BaseFolderFileIsError() throws {
        try makeFile("tmp/WeeklyMenuUITest")
        let before = try snapshot()

        let error = try chooseError(["/path/to/app", DatabaseLocation.uiTestArgument])

        XCTAssertEqual(error, .baseFolderNotDirectory(path: try base.path))
        XCTAssertEqual(removed, [], "削除の処理は呼ばれない")
        XCTAssertEqual(try snapshot(), before, "ファイルは残る")
    }

    // MARK: - L-004 (6) 基準のフォルダがない場合

    func testL004_6_MissingBaseFolderReturnsNewLocationWithoutRemoving() throws {
        try makeFolder("tmp")
        let before = try snapshot()

        let choice = try choose(["/path/to/app", DatabaseLocation.uiTestArgument])

        _ = try assertNewUITestLocation(choice)
        XCTAssertEqual(removed, [], "削除の処理は呼ばれない")
        XCTAssertEqual(try snapshot(), before, "基準のフォルダも作られない")
    }

    // MARK: - L-004 (7) 削除の失敗

    private struct RemoveError: Error {}

    func testL004_7_RemovalFailureStopsAndReturnsNoLocation() throws {
        try makeFolder("tmp/WeeklyMenuUITest/run-\(Self.uuidA)")
        try makeFolder("tmp/WeeklyMenuUITest/run-\(Self.uuidB)")
        let before = try snapshot()
        var calls: [String] = []

        var returned: DatabaseLocation.Choice?
        var thrown: Error?
        do {
            returned = try DatabaseLocation.choose(arguments: ["/path/to/app", DatabaseLocation.uiTestArgument],
                                                   applicationSupport: applicationSupport, temporary: temporary,
                                                   remove: { calls.append($0.path); throw RemoveError() })
        } catch {
            thrown = error
        }

        let first = try base.appendingPathComponent("run-\(Self.uuidA)").path
        XCTAssertNil(returned, "新しい保存先は返らない")
        XCTAssertEqual(thrown as? DatabaseLocationError, .removalFailed(path: first))
        XCTAssertEqual(calls, [first], "2つ目の削除は呼ばれない")
        XCTAssertEqual(try snapshot(), before)
    }
}
