//
//  D012SaveFailureTests.swift
//  週献立めも
//
//  D-012：保存失敗時の4条件の検証（technical-design 4.2の設計上の要件、4.4）
//
//  テスト専用の保存先で save() の失敗を起こし、作業用コンテキスト（ModelContext(container)）を捨てる方式で
//  次を記録・判定する。
//    (1) 保存が実際に失敗したか、エラーの内容
//    (2) 保存先に変更の一部だけが残っていないか（データの完全性）
//    (3) 保存前からあったデータが維持されているか（既存データの保護）
//    (4) 作業用コンテキストを捨てたあと、画面用コンテキストの保存で変更が復活しないか（コンテキストの分離）
//    (5) やり直しで2重登録や意図しない変更が起きないか（再試行の安全性）
//  失敗を起こせなかった場合は XCTSkip で「未検証」とし、成功扱いにしない。
//  失敗を起こせたことと、4条件を満たしたことは別々に記録する。
//
//  実行の区分：
//    ①（SQLiteのトリガー）・②（SQLiteの一意の索引）は、保存の途中で失敗させる診断テスト。iOS 17.2シミュレーターでは、
//    save() がエラーを返さず、Core Data が保存を再試行したあとテストプロセスが異常終了した（signal ill）ため、
//    通常のユニットテストの実行ではスキップする。実行するときは環境変数 RUN_D012_DIAGNOSTICS=1 を渡す
//    （xcodebuild では TEST_RUNNER_RUN_D012_DIAGNOSTICS=1 を付けて実行する）。1件ずつ -only-testing で実行する。
//    ③（allowsSave: false）は通常のテストに含める。これは「save() がエラーを返した場合」のテストであり、
//    保存の途中での失敗を再現したテストではない（保存の途中で失敗した場合の安全性は確認できない）。
//
//  D-011の切り分けの結果に従い、検証対象のコンテナが開いている間は別の ModelContainer を開かず、
//  永続ストアの確認は SQLite の直接読み取りだけで行う。SQLite を直接変更する（トリガー・一意の索引の作成）のは、
//  どの ModelContainer も開いていないときだけとする。新しい ModelContainer での読み直しは最後に行う。
//

import XCTest
import SwiftData
import SQLite3

// 検証専用のモデル。アプリ本体のモデルではない。
@Model
final class D012Record {
    var label: String
    var value: String

    init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

@MainActor
final class D012SaveFailureTests: XCTestCase {

    private static let initialRecords = ["A=initial", "B=initial"]
    // 基本の操作（A更新・B削除・C挿入）が保存されたときの内容
    private static let expectedAfterRetry = ["A=changed", "C=inserted"]
    // 別のコンテキストの保存が画面用コンテキストに反映される機会を与えるため、メインのRunLoopを回す時間（秒）
    private static let mergeWaitSeconds: TimeInterval = 1

    private var storeDirectory: URL!

    override func setUpWithError() throws {
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D012-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
    }

    // 保存先はテスト終了後も削除しない（D-007と同じ理由。使用中のSQLiteファイルを削除しないため）。

    private func makeContainer(url: URL, allowsSave: Bool = true) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: url, allowsSave: allowsSave, cloudKitDatabase: .none)
        return try ModelContainer(for: D012Record.self, configurations: configuration)
    }

    // 初期データを保存し、コンテナを破棄する（以後、SQLiteで確認する）
    private func seed(url: URL) throws {
        do {
            let context = ModelContext(try makeContainer(url: url))
            context.insert(D012Record(label: "A", value: "initial"))
            context.insert(D012Record(label: "B", value: "initial"))
            try context.save()
        }
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "検証の前提：初期データ")
    }

    private func records(_ context: ModelContext) throws -> [String] {
        try context.fetch(FetchDescriptor<D012Record>()).map { "\($0.label)=\($0.value)" }.sorted()
    }

    private func fetchRecord(_ context: ModelContext, _ label: String) throws -> D012Record {
        try XCTUnwrap(context.fetch(FetchDescriptor<D012Record>(predicate: #Predicate { $0.label == label })).first)
    }

    // 基本の操作：A更新・B削除・C挿入
    private func applyBaseChanges(_ work: ModelContext) throws {
        try fetchRecord(work, "A").value = "changed"
        work.delete(try fetchRecord(work, "B"))
        work.insert(D012Record(label: "C", value: "inserted"))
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
        let underlying = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { " 原因: \($0.domain) Code=\($0.code) \($0.localizedDescription)" } ?? ""
        let sqlite = ns.userInfo["NSSQLiteErrorDomain"].map { " NSSQLiteErrorDomain=\($0)" } ?? ""
        return "\(ns.domain) Code=\(ns.code) \(ns.localizedDescription)\(sqlite)\(underlying)"
    }

    private func waitOnMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(Self.mergeWaitSeconds))
    }

    // 検証対象のコンテナが開いている間に使う（新しい ModelContainer は開かず、SQLite だけで確認する）
    private func state(_ title: String, main: ModelContext, url: URL) -> String {
        let memory = (try? records(main).description) ?? "fetchエラー"
        return "\(title): 画面用=\(memory) 画面用hasChanges=\(main.hasChanges) SQLite=\(sqliteRecords(storeURL: url))"
    }

    // MARK: - 共通の手順（①②：SQLiteで失敗の原因を仕込む）

    // 基本の操作に、失敗の原因となる操作を1つ加えてまとめて保存し、失敗後の各条件を確認する。
    // やり直しは、同じコンテナで新しい作業用コンテキストを作り、基本の操作だけを行う（原因となる操作を除く）。
    private func runFailureCase(
        _ title: String, url: URL, setupSQL: String,
        failingChange: String, applyFailingChange: (ModelContext) -> Void
    ) throws {
        try seed(url: url)
        // どの ModelContainer も開いていないときに、SQLite を直接変更する
        let setupError = sqliteExec(storeURL: url, setupSQL)
        var lines = [
            "[D-012 \(title)]",
            "保存先: \(url.path)",
            "SQLiteの変更（コンテナを開く前）: \(setupSQL) → \(setupError ?? "成功")",
        ]
        XCTAssertNil(setupError, "検証の前提：SQLiteの変更")
        lines.append(contentsOf: sqliteSchema(storeURL: url))

        let container = try makeContainer(url: url)
        let main = container.mainContext
        main.autosaveEnabled = false
        _ = try records(main)
        lines.append("コンテナを開いた: 成功（作業用: ModelContext(container)、画面用: mainContext、どちらも autosaveEnabled=false）")
        lines.append(state("作業前", main: main, url: url))

        // 作業用コンテキストで、基本の操作＋失敗の原因となる操作をまとめて保存する
        var saveError: Error?
        do {
            let work = makeWorkContext(container)
            try applyBaseChanges(work)
            applyFailingChange(work)
            saveError = saving(work)
            lines.append("作業用の操作: A更新・B削除・C挿入＋\(failingChange)")
            lines.append("(1) 作業用のsave()のエラー: \(describe(saveError))")
            lines.append("    失敗後の作業用: \((try? records(work).description) ?? "fetchエラー") hasChanges=\(work.hasChanges)")
            // 作業用コンテキストを捨てる（スコープを抜ける）
        }
        guard saveError != nil else {
            record(lines + ["結果: save() の失敗を起こせなかったため、この方法では未検証"])
            withExtendedLifetime(container) {}
            throw XCTSkip("D-012（\(title)）：save() の失敗を起こせなかったため未検証")
        }
        waitOnMainRunLoop()
        lines.append(state("(2)(3) 失敗・破棄後", main: main, url: url))
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(try records(main), Self.initialRecords, "(2)(3) 画面用")

        // (4) 画面用コンテキストを保存しても、捨てた変更が復活しない
        let mainSaveError = saving(main)
        lines.append("(4) 画面用のsave()のエラー: \(describe(mainSaveError))")
        lines.append(state("(4) 画面用save()後", main: main, url: url))
        XCTAssertNil(mainSaveError, "(4) 画面用のsave()")
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "(4) 捨てた変更が復活しない")

        // (5) やり直し：新しい作業用コンテキストで、基本の操作だけを保存する
        var retryError: Error?
        do {
            let retry = makeWorkContext(container)
            try applyBaseChanges(retry)
            retryError = saving(retry)
        }
        waitOnMainRunLoop()
        lines.append("(5) やり直し（基本の操作だけ）のsave()のエラー: \(describe(retryError))")
        lines.append(state("(5) やり直し後", main: main, url: url))
        XCTAssertNil(retryError, "(5) やり直しのsave()")
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.expectedAfterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(try records(main), Self.expectedAfterRetry, "(5) 画面用")
        withExtendedLifetime(container) {}

        // すべての保存が終わったあとに、新しい ModelContainer で読み直す
        let disk = try records(ModelContext(try makeContainer(url: url)))
        lines.append("最後に新しいコンテナで読み直し: \(disk)")
        record(lines)
        XCTAssertEqual(disk, Self.expectedAfterRetry, "(5) 新コンテナ")
    }

    // ①・②は診断テスト。RUN_D012_DIAGNOSTICS=1 のときだけ実行する（ファイル冒頭の「実行の区分」）
    private func requireDiagnostics() throws {
        guard ProcessInfo.processInfo.environment["RUN_D012_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("D-012の診断テスト（RUN_D012_DIAGNOSTICS=1 のときだけ実行する。異常終了するため1件ずつ実行する）")
        }
    }

    // ① SQLiteのトリガー：値が "boom" のデータの挿入をエラーで中断させる
    func testD012_1_SQLiteTrigger() throws {
        try requireDiagnostics()
        try runFailureCase(
            "① SQLiteのトリガー",
            url: storeDirectory.appendingPathComponent("d012-1-trigger.store"),
            setupSQL: "CREATE TRIGGER d012_fail BEFORE INSERT ON ZD012RECORD WHEN NEW.ZVALUE = 'boom' BEGIN SELECT RAISE(ABORT, 'D012 intentional failure'); END",
            failingChange: "値が boom のデータ E の挿入（トリガーで中断させる）",
            applyFailingChange: { $0.insert(D012Record(label: "E", value: "boom")) }
        )
    }

    // ② SQLiteの一意制約：ラベルに一意の索引を作り、既存の A と同じラベルのデータを挿入する
    func testD012_2_SQLiteUniqueIndex() throws {
        try requireDiagnostics()
        try runFailureCase(
            "② SQLiteの一意制約",
            url: storeDirectory.appendingPathComponent("d012-2-unique.store"),
            setupSQL: "CREATE UNIQUE INDEX d012_unique_label ON ZD012RECORD (ZLABEL)",
            failingChange: "既存の A と同じラベルのデータの挿入（一意の索引に違反させる）",
            applyFailingChange: { $0.insert(D012Record(label: "A", value: "duplicate")) }
        )
    }

    // MARK: - ③ allowsSave: false

    // 「save() がエラーを返した場合」のテスト（保存の途中での失敗を再現したテストではない）。
    // allowsSave: false のコンテナで基本の操作を保存する。
    // やり直しは、そのコンテナを使い終えてから allowsSave: true のコンテナで開き直して行う
    // （同じ保存先を同時に複数のコンテナで開かないため）。
    func testD012_3_AllowsSaveFalse() throws {
        let url = storeDirectory.appendingPathComponent("d012-3-readonly.store")
        try seed(url: url)
        var lines = ["[D-012 ③ allowsSave: false]", "保存先: \(url.path)"]

        var saveError: Error?
        var mainSaveError: Error?
        do {
            let container = try makeContainer(url: url, allowsSave: false)
            lines.append("allowsSave: false のコンテナを開いた: 成功")
            let main = container.mainContext
            main.autosaveEnabled = false
            _ = try records(main)
            lines.append(state("作業前", main: main, url: url))
            do {
                let work = makeWorkContext(container)
                try applyBaseChanges(work)
                saveError = saving(work)
                lines.append("作業用の操作: A更新・B削除・C挿入")
                lines.append("(1) 作業用のsave()のエラー: \(describe(saveError))")
                lines.append("    失敗後の作業用: \((try? records(work).description) ?? "fetchエラー") hasChanges=\(work.hasChanges)")
            }
            guard saveError != nil else {
                record(lines + ["結果: save() の失敗を起こせなかったため、この方法では未検証"])
                withExtendedLifetime(container) {}
                throw XCTSkip("D-012（③ allowsSave: false）：save() の失敗を起こせなかったため未検証")
            }
            waitOnMainRunLoop()
            lines.append(state("(2)(3) 失敗・破棄後", main: main, url: url))
            XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "(2)(3) 保存先")
            XCTAssertEqual(try records(main), Self.initialRecords, "(2)(3) 画面用")

            // (4) 変更のない画面用コンテキストを保存する。allowsSave: false では画面用の save() もエラーを返すため、
            // この保存では「捨てた変更が保存されない」ことは確認できない（エラーが返ることと、保存先・画面用が
            // 初期状態のままであることだけを確認する。エラーコードは記録のみで、判定には使わない）。
            mainSaveError = saving(main)
            lines.append("(4) 画面用のsave()（変更なし）のエラー: \(describe(mainSaveError))")
            lines.append(state("(4) 画面用save()後", main: main, url: url))
            XCTAssertNotNil(mainSaveError, "(4) allowsSave: false では画面用のsave()もエラーを返す")
            XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "(4) 画面用のsave()失敗後の保存先")
            XCTAssertEqual(try records(main), Self.initialRecords, "(4) 画面用のsave()失敗後の画面用")
            withExtendedLifetime(container) {}
        }

        // (5) やり直し：allowsSave: true のコンテナで開き直し、新しい作業用コンテキストで基本の操作だけを保存する
        let container = try makeContainer(url: url)
        let main = container.mainContext
        main.autosaveEnabled = false
        _ = try records(main)
        var retryError: Error?
        do {
            let retry = makeWorkContext(container)
            try applyBaseChanges(retry)
            retryError = saving(retry)
        }
        waitOnMainRunLoop()
        lines.append("(5) allowsSave: true で開き直してやり直し（基本の操作だけ）のsave()のエラー: \(describe(retryError))")
        lines.append(state("(5) やり直し後", main: main, url: url))
        XCTAssertNil(retryError, "(5) やり直しのsave()")
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.expectedAfterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(try records(main), Self.expectedAfterRetry, "(5) 画面用")
        withExtendedLifetime(container) {}

        let disk = try records(ModelContext(try makeContainer(url: url)))
        lines.append("最後に新しいコンテナで読み直し: \(disk)")
        lines.append("注：③の失敗が保存開始前か保存処理中かは、エラーの内容と保存先の状態から判断する（SQLの実行は観測していない）")
        record(lines)
        XCTAssertEqual(disk, Self.expectedAfterRetry, "(5) 新コンテナ")
    }

    // MARK: - SQLite

    private func sqliteRecords(storeURL: URL) -> [String] {
        query(storeURL: storeURL, "SELECT ZLABEL, ZVALUE FROM ZD012RECORD ORDER BY ZLABEL").map { "\($0[0])=\($0[1])" }
    }

    private func sqliteSchema(storeURL: URL) -> [String] {
        query(storeURL: storeURL, "SELECT type, name, sql FROM sqlite_master WHERE tbl_name = 'ZD012RECORD'")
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

    private func record(_ lines: [String]) {
        let text = lines.joined(separator: "\n")
        print(text)
        let attachment = XCTAttachment(string: text)
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
