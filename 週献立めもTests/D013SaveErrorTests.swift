//
//  D013SaveErrorTests.swift
//  週献立めも
//
//  D-013：保存失敗の種類ごとの切り分け（test-design D-013-1〜D-013-7、technical-design 4.1・4.4）
//
//  保存失敗の種類ごとに、(a) 失敗の再現、(b) エラーの受け取り（save() がエラーを返したか、異常終了したか）、
//  (c) データ保護（エラーを受け取れた場合だけ、D-012と同じ (2)〜(5)）を分けて記録する。
//  期待結果は実施前の仮説であり、失敗を起こせなかった場合は XCTSkip で「未検証」とする。
//
//  すべて診断テスト。通常のユニットテストの実行ではスキップする。実行するときは環境変数 RUN_D013_DIAGNOSTICS=1 を渡す
//  （xcodebuild では TEST_RUNNER_RUN_D013_DIAGNOSTICS=1 を付けて実行する）。異常終了する可能性があるため、
//  -only-testing で1件ずつ実行する。
//
//  異常終了に備え、経過は1行ごとにすぐ出力し、保存先のパスは「STORE_PATH: 」で始まる行として保存の前に出力する。
//  異常終了した場合は、Mac側から SQLite で保存先を直接読んで最終的な状態を確認する。
//
//  D-011の切り分けの結果に従い、検証対象のコンテナが開いている間は別の ModelContainer を開かず、
//  永続ストアの確認は SQLite の直接読み取りだけで行う。SQLite を直接変更するのは、どの ModelContainer も
//  開いていないときだけとする。新しい ModelContainer での読み直しは最後に行う。
//

import XCTest
import SwiftData
import SQLite3

// 検証専用のモデル。アプリ本体のモデルではない。
@Model
final class D013Record {
    var label: String
    var value: String

    init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

// D-013-1：削除ルール .deny の親子
@Model
final class D013DenyParent {
    var name: String
    @Relationship(deleteRule: .deny, inverse: \D013DenyChild.parent) var children: [D013DenyChild] = []

    init(name: String) {
        self.name = name
    }
}

@Model
final class D013DenyChild {
    var name: String
    var parent: D013DenyParent?

    init(name: String, parent: D013DenyParent) {
        self.name = name
        self.parent = parent
    }
}

// D-013-2：関連付けの件数制限（minimumModelCount: 1）の親子
@Model
final class D013MinParent {
    var name: String
    @Relationship(deleteRule: .nullify, minimumModelCount: 1, inverse: \D013MinChild.parent) var children: [D013MinChild] = []

    init(name: String) {
        self.name = name
    }
}

@Model
final class D013MinChild {
    var name: String
    var parent: D013MinParent?

    init(name: String, parent: D013MinParent) {
        self.name = name
        self.parent = parent
    }
}

@MainActor
final class D013SaveErrorTests: XCTestCase {

    private static let modelTypes: [any PersistentModel.Type] = [
        D013Record.self, D013DenyParent.self, D013DenyChild.self, D013MinParent.self, D013MinChild.self,
    ]
    // 別のコンテキストの保存が画面用コンテキストに反映される機会を与えるため、メインのRunLoopを回す時間（秒）
    private static let mergeWaitSeconds: TimeInterval = 1
    // D-013-7：書き込みロックを保持する上限（秒）と、テスト全体の上限（秒）
    private static let lockSeconds: TimeInterval = 180
    private static let testAllowanceSeconds: TimeInterval = 240

    private var storeDirectory: URL!
    private var lines: [String] = []

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["RUN_D013_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("D-013の診断テスト（RUN_D013_DIAGNOSTICS=1 のときだけ、1件ずつ実行する）")
        }
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D013-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        lines = []
    }

    // 保存先はテスト終了後も削除しない（D-007と同じ理由。使用中のSQLiteファイルを削除しないため）。

    private func makeContainer(url: URL) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: Schema(Self.modelTypes), configurations: configuration)
    }

    // 1行ごとにすぐ出力する（異常終了しても、そこまでの経過がログに残る）
    private func log(_ line: String) {
        print(line)
        lines.append(line)
    }

    private func attach() {
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - 共通の操作

    private func records(_ context: ModelContext) throws -> [String] {
        var result = try context.fetch(FetchDescriptor<D013Record>()).map { "R:\($0.label)=\($0.value)" }
        result += try context.fetch(FetchDescriptor<D013DenyParent>()).map { "DP:\($0.name)[\($0.children.count)]" }
        result += try context.fetch(FetchDescriptor<D013DenyChild>()).map { "DC:\($0.name)→\($0.parent?.name ?? "nil")" }
        result += try context.fetch(FetchDescriptor<D013MinParent>()).map { "MP:\($0.name)[\($0.children.count)]" }
        result += try context.fetch(FetchDescriptor<D013MinChild>()).map { "MC:\($0.name)→\($0.parent?.name ?? "nil")" }
        return result.sorted()
    }

    private func fetchRecord(_ context: ModelContext, _ label: String) throws -> D013Record {
        try XCTUnwrap(context.fetch(FetchDescriptor<D013Record>(predicate: #Predicate { $0.label == label })).first)
    }

    // 基本の操作：A更新・B削除・C挿入
    private func applyBaseChanges(_ work: ModelContext) throws {
        try fetchRecord(work, "A").value = "changed"
        work.delete(try fetchRecord(work, "B"))
        work.insert(D013Record(label: "C", value: "inserted"))
    }

    private func makeWorkContext(_ container: ModelContainer) -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func saving(_ context: ModelContext) -> Error? {
        do {
            try context.save()
            return nil
        } catch {
            return error
        }
    }

    private func describe(_ error: Error?) -> String {
        guard let error else { return "なし" }
        let ns = error as NSError
        var text = "\(ns.domain) Code=\(ns.code) \(ns.localizedDescription)"
        if let sqlite = ns.userInfo["NSSQLiteErrorDomain"] { text += " NSSQLiteErrorDomain=\(sqlite)" }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " 原因: \(underlying.domain) Code=\(underlying.code) \(underlying.localizedDescription)"
        }
        // Core Data の NSDetailedErrorsKey（複数の検証エラーをまとめたもの）。Core Data を import しないため文字列で参照する
        if let detailed = ns.userInfo["NSDetailedErrors"] as? [NSError] {
            text += " 詳細: " + detailed.map { "\($0.domain) Code=\($0.code) \($0.localizedDescription)" }.joined(separator: " / ")
        }
        return text
    }

    private func waitOnMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(Self.mergeWaitSeconds))
    }

    // 検証対象のコンテナが開いている間に使う（新しい ModelContainer は開かず、SQLite だけで確認する）
    private func state(_ title: String, main: ModelContext, url: URL) {
        let memory = (try? records(main).description) ?? "fetchエラー"
        log("\(title): 画面用=\(memory) 画面用hasChanges=\(main.hasChanges) SQLite=\(sqliteSnapshot(storeURL: url))")
    }

    // MARK: - 共通の手順（D-013-1〜D-013-6）

    // 初期データ（A、B と、ケースごとの追加分）を保存し、必要なら SQLite を直接変更してから（コンテナを開く前）、
    // 作業用コンテキストで基本の操作＋失敗の原因となる操作をまとめて保存する。
    // エラーを受け取れた場合だけ、(2)〜(5) を確認する。やり直しは、新しい作業用コンテキストで基本の操作だけを行う。
    private func runCase(
        _ title: String, file: String, setupSQL: String? = nil,
        seedExtra: (ModelContext) -> Void = { _ in },
        failingChange: String, applyFailingChange: (ModelContext) throws -> Void,
        afterRetry: [String]
    ) throws {
        let url = storeDirectory.appendingPathComponent(file)
        log("[D-013 \(title)]")
        log("STORE_PATH: \(url.path)")

        do {
            let context = ModelContext(try makeContainer(url: url))
            context.insert(D013Record(label: "A", value: "initial"))
            context.insert(D013Record(label: "B", value: "initial"))
            seedExtra(context)
            try context.save()
        }
        let initial = sqliteSnapshot(storeURL: url)
        log("初期データ（SQLite）: \(initial)")

        if let setupSQL {
            let setupError = sqliteExec(storeURL: url, setupSQL)
            log("SQLiteの変更（コンテナを開く前）: \(setupSQL) → \(setupError ?? "成功")")
            XCTAssertNil(setupError, "検証の前提：SQLiteの変更")
            sqliteSchema(storeURL: url).forEach(log)
        }

        let container = try makeContainer(url: url)
        let main = container.mainContext
        main.autosaveEnabled = false
        _ = try records(main)
        log("コンテナを開いた（作業用: ModelContext(container)、画面用: mainContext、どちらも autosaveEnabled=false）")
        state("作業前", main: main, url: url)

        var saveError: Error?
        do {
            let work = makeWorkContext(container)
            try applyBaseChanges(work)
            try applyFailingChange(work)
            log("作業用の操作: A更新・B削除・C挿入＋\(failingChange)。これから save() する")
            saveError = saving(work)
            log("(a)(b) 作業用のsave()のエラー: \(describe(saveError))")
            log("    失敗後の作業用: \((try? records(work).description) ?? "fetchエラー") hasChanges=\(work.hasChanges)")
            // 作業用コンテキストを捨てる（スコープを抜ける）
        }
        guard saveError != nil else {
            state("save()後（失敗を起こせなかった）", main: main, url: url)
            log("結果: save() の失敗を起こせなかったため、この方法では未検証")
            attach()
            withExtendedLifetime(container) {}
            throw XCTSkip("D-013（\(title)）：save() の失敗を起こせなかったため未検証")
        }

        waitOnMainRunLoop()
        state("(2)(3) 失敗・破棄後", main: main, url: url)
        XCTAssertEqual(sqliteSnapshot(storeURL: url), initial, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(try records(main), initial, "(2)(3) 画面用")

        let mainSaveError = saving(main)
        log("(4) 画面用のsave()のエラー: \(describe(mainSaveError))")
        state("(4) 画面用save()後", main: main, url: url)
        XCTAssertNil(mainSaveError, "(4) 画面用のsave()")
        XCTAssertEqual(sqliteSnapshot(storeURL: url), initial, "(4) 捨てた変更が復活しない")

        var retryError: Error?
        do {
            let retry = makeWorkContext(container)
            try applyBaseChanges(retry)
            retryError = saving(retry)
        }
        waitOnMainRunLoop()
        log("(5) やり直し（基本の操作だけ）のsave()のエラー: \(describe(retryError))")
        state("(5) やり直し後", main: main, url: url)
        XCTAssertNil(retryError, "(5) やり直しのsave()")
        XCTAssertEqual(sqliteSnapshot(storeURL: url), afterRetry.sorted(), "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(try records(main), afterRetry.sorted(), "(5) 画面用")
        withExtendedLifetime(container) {}

        let disk = try records(ModelContext(try makeContainer(url: url)))
        log("最後に新しいコンテナで読み直し: \(disk)")
        attach()
        XCTAssertEqual(disk, afterRetry.sorted(), "(5) 新コンテナ")
    }

    // MARK: - D-013-1 削除ルール .deny

    func testD013_1_DenyDeleteRule() throws {
        try runCase(
            "D-013-1 削除ルール .deny", file: "d013-1-deny.store",
            seedExtra: { context in
                let parent = D013DenyParent(name: "P1")
                context.insert(parent)
                context.insert(D013DenyChild(name: "C1", parent: parent))
            },
            failingChange: "子を持つ親 P1 の削除（deleteRule: .deny）",
            applyFailingChange: { work in
                let parent = try XCTUnwrap(work.fetch(FetchDescriptor<D013DenyParent>()).first)
                work.delete(parent)
            },
            afterRetry: ["R:A=changed", "R:C=inserted", "DP:P1[1]", "DC:C1→P1"]
        )
    }

    // MARK: - D-013-2 関連付けの件数制限

    func testD013_2_MinimumModelCount() throws {
        // 制約がスキーマに設定されたかを記録する（SwiftData のスキーマ上の設定。Core Data のモデルへの反映は確認していない）
        let relationship = Schema(Self.modelTypes).entitiesByName["D013MinParent"]?.relationshipsByName["children"]
        log("スキーマ上の設定: D013MinParent.children minimumModelCount=\(relationship?.minimumModelCount.map(String.init) ?? "nil") maximumModelCount=\(relationship?.maximumModelCount.map(String.init) ?? "nil") deleteRule=\(relationship.map { "\($0.deleteRule)" } ?? "nil")")
        try runCase(
            "D-013-2 関連付けの件数制限（minimumModelCount: 1）", file: "d013-2-mincount.store",
            failingChange: "子を1件も持たない親 M1 の挿入（minimumModelCount: 1）",
            applyFailingChange: { work in work.insert(D013MinParent(name: "M1")) },
            afterRetry: ["R:A=changed", "R:C=inserted"]
        )
    }

    // MARK: - D-013-3〜D-013-6 SQLite のトリガー

    func testD013_3_TriggerRaiseFail() throws {
        try runCase(
            "D-013-3 トリガー BEFORE INSERT RAISE(FAIL)", file: "d013-3-fail.store",
            setupSQL: "CREATE TRIGGER d013_fail BEFORE INSERT ON ZD013RECORD WHEN NEW.ZVALUE = 'boom' BEGIN SELECT RAISE(FAIL, 'D013 intentional failure'); END",
            failingChange: "値が boom のデータ E の挿入",
            applyFailingChange: { $0.insert(D013Record(label: "E", value: "boom")) },
            afterRetry: ["R:A=changed", "R:C=inserted"]
        )
    }

    func testD013_4_TriggerRaiseRollback() throws {
        try runCase(
            "D-013-4 トリガー BEFORE INSERT RAISE(ROLLBACK)", file: "d013-4-rollback.store",
            setupSQL: "CREATE TRIGGER d013_rollback BEFORE INSERT ON ZD013RECORD WHEN NEW.ZVALUE = 'boom' BEGIN SELECT RAISE(ROLLBACK, 'D013 intentional failure'); END",
            failingChange: "値が boom のデータ E の挿入",
            applyFailingChange: { $0.insert(D013Record(label: "E", value: "boom")) },
            afterRetry: ["R:A=changed", "R:C=inserted"]
        )
    }

    func testD013_5_TriggerOnUpdate() throws {
        try runCase(
            "D-013-5 トリガー BEFORE UPDATE RAISE(ABORT)", file: "d013-5-update.store",
            setupSQL: "CREATE TRIGGER d013_update BEFORE UPDATE ON ZD013RECORD WHEN NEW.ZVALUE = 'boom' BEGIN SELECT RAISE(ABORT, 'D013 intentional failure'); END",
            seedExtra: { $0.insert(D013Record(label: "F", value: "initial")) },
            failingChange: "データ F の値を boom に更新",
            applyFailingChange: { work in try self.fetchRecord(work, "F").value = "boom" },
            afterRetry: ["R:A=changed", "R:C=inserted", "R:F=initial"]
        )
    }

    func testD013_6_TriggerOnDelete() throws {
        try runCase(
            "D-013-6 トリガー BEFORE DELETE RAISE(ABORT)", file: "d013-6-delete.store",
            setupSQL: "CREATE TRIGGER d013_delete BEFORE DELETE ON ZD013RECORD WHEN OLD.ZLABEL = 'G' BEGIN SELECT RAISE(ABORT, 'D013 intentional failure'); END",
            seedExtra: { $0.insert(D013Record(label: "G", value: "initial")) },
            failingChange: "データ G の削除",
            applyFailingChange: { work in work.delete(try self.fetchRecord(work, "G")) },
            afterRetry: ["R:A=changed", "R:C=inserted", "R:G=initial"]
        )
    }

    // MARK: - D-013-7 書き込みロックの長時間保持（最後に実施）

    func testD013_7_LongWriteLock() throws {
        executionTimeAllowance = Self.testAllowanceSeconds
        let url = storeDirectory.appendingPathComponent("d013-7-lock.store")
        log("[D-013 D-013-7 書き込みロックの長時間保持（最大\(Int(Self.lockSeconds))秒）]")
        log("STORE_PATH: \(url.path)")
        do {
            let context = ModelContext(try makeContainer(url: url))
            context.insert(D013Record(label: "A", value: "initial"))
            context.insert(D013Record(label: "B", value: "initial"))
            try context.save()
        }
        let initial = sqliteSnapshot(storeURL: url)
        log("初期データ（SQLite）: \(initial)")

        let container = try makeContainer(url: url)
        let main = container.mainContext
        main.autosaveEnabled = false
        _ = try records(main)

        // ロックを保持する SQLite 接続は、このオブジェクトだけが所有する。通常の終了時は release() で解除して接続を閉じる。
        // 後片付けにも登録する（異常終了した場合は実行されないが、プロセスの終了で接続が閉じられる想定）。
        let lock = try XCTUnwrap(D013WriteLock(storeURL: url), "書き込みロックを取得できなかった")
        addTeardownBlock { lock.release() }
        log("書き込みロック（BEGIN EXCLUSIVE）: 取得。最大\(Int(Self.lockSeconds))秒で解除する")
        let released = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.lockSeconds) {
            lock.release()
            released.signal()
        }

        var saveError: Error?
        let start = Date()
        do {
            let work = makeWorkContext(container)
            try applyBaseChanges(work)
            log("作業用の操作: A更新・B削除・C挿入。これから save() する")
            saveError = saving(work)
        }
        let elapsed = Date().timeIntervalSince(start)
        let releasedBeforeReturn = released.wait(timeout: .now()) == .success
        log(String(format: "(a) save()が戻るまでの時間: %.1f秒。戻る前にロックが解除されていた: %@", elapsed, releasedBeforeReturn ? "はい" : "いいえ"))
        log("(b) 作業用のsave()のエラー: \(describe(saveError))")
        lock.release()
        log("書き込みロック: 解除。別の接続で書き込みロックを取得できるか: \(sqliteCanLock(storeURL: url) ? "できた（ロックは残っていない）" : "できなかった")")

        guard saveError != nil else {
            state("save()後（失敗を起こせなかった）", main: main, url: url)
            log("結果: save() の失敗を起こせなかったため未検証")
            attach()
            withExtendedLifetime(container) {}
            throw XCTSkip("D-013-7：save() の失敗を起こせなかったため未検証")
        }

        waitOnMainRunLoop()
        state("(2)(3) 失敗・破棄後", main: main, url: url)
        XCTAssertEqual(sqliteSnapshot(storeURL: url), initial, "(2)(3) 保存先")
        XCTAssertEqual(try records(main), initial, "(2)(3) 画面用")

        let mainSaveError = saving(main)
        log("(4) 画面用のsave()のエラー: \(describe(mainSaveError))")
        state("(4) 画面用save()後", main: main, url: url)
        XCTAssertNil(mainSaveError, "(4) 画面用のsave()")
        XCTAssertEqual(sqliteSnapshot(storeURL: url), initial, "(4) 捨てた変更が復活しない")

        var retryError: Error?
        do {
            let retry = makeWorkContext(container)
            try applyBaseChanges(retry)
            retryError = saving(retry)
        }
        waitOnMainRunLoop()
        log("(5) やり直し（ロック解除後、基本の操作だけ）のsave()のエラー: \(describe(retryError))")
        state("(5) やり直し後", main: main, url: url)
        let expected = ["R:A=changed", "R:C=inserted"]
        XCTAssertNil(retryError, "(5) やり直しのsave()")
        XCTAssertEqual(sqliteSnapshot(storeURL: url), expected, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(try records(main), expected, "(5) 画面用")
        withExtendedLifetime(container) {}

        let disk = try records(ModelContext(try makeContainer(url: url)))
        log("最後に新しいコンテナで読み直し: \(disk)")
        attach()
        XCTAssertEqual(disk, expected, "(5) 新コンテナ")
    }

    // MARK: - SQLite

    // すべてのテスト専用テーブルの内容を、records(_:) と同じ形式の文字列にする
    private func sqliteSnapshot(storeURL: URL) -> [String] {
        var result = query(storeURL: storeURL, "SELECT ZLABEL, ZVALUE FROM ZD013RECORD").map { "R:\($0[0])=\($0[1])" }
        result += query(storeURL: storeURL, "SELECT p.ZNAME, (SELECT COUNT(*) FROM ZD013DENYCHILD c WHERE c.ZPARENT = p.Z_PK) FROM ZD013DENYPARENT p").map { "DP:\($0[0])[\($0[1])]" }
        result += query(storeURL: storeURL, "SELECT c.ZNAME, p.ZNAME FROM ZD013DENYCHILD c LEFT JOIN ZD013DENYPARENT p ON c.ZPARENT = p.Z_PK").map { "DC:\($0[0])→\($0[1] == "NULL" ? "nil" : $0[1])" }
        result += query(storeURL: storeURL, "SELECT p.ZNAME, (SELECT COUNT(*) FROM ZD013MINCHILD c WHERE c.ZPARENT = p.Z_PK) FROM ZD013MINPARENT p").map { "MP:\($0[0])[\($0[1])]" }
        result += query(storeURL: storeURL, "SELECT c.ZNAME, p.ZNAME FROM ZD013MINCHILD c LEFT JOIN ZD013MINPARENT p ON c.ZPARENT = p.Z_PK").map { "MC:\($0[0])→\($0[1] == "NULL" ? "nil" : $0[1])" }
        return result.sorted()
    }

    private func sqliteSchema(storeURL: URL) -> [String] {
        query(storeURL: storeURL, "SELECT type, name, sql FROM sqlite_master WHERE tbl_name = 'ZD013RECORD'")
            .map { "SQLite定義: \($0[0]) \($0[1]): \($0[2])" }
    }

    // SQLite を直接変更する（どの ModelContainer も開いていないときだけ呼ぶ）。失敗した場合はエラーメッセージを返す
    private func sqliteExec(storeURL: URL, _ sql: String) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return "開けませんでした"
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            return String(cString: sqlite3_errmsg(db))
        }
        return nil
    }

    // 別の接続で書き込みロックを取得し、すぐに解除できるか（ロックが残っていないかの確認）
    private func sqliteCanLock(storeURL: URL) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return false
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return false }
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        return true
    }

    private func query(storeURL: URL, _ sql: String) -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [["SQLite: 開けませんでした"]] }
        defer { sqlite3_close(db) }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }

        var rows: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "NULL"
            })
        }
        return rows
    }
}

// 別のSQLite接続で書き込みロックを保持する（D-013-7専用）。接続はこのオブジェクトだけが所有する。
// release() は何回呼んでもよい（2回目以降は何もしない）。
private final class D013WriteLock: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?

    init?(storeURL: URL) {
        guard sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        sqlite3_close(db)
        self.db = nil
    }
}
