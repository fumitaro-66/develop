//
//  D011WorkContextTests.swift
//  週献立めも
//
//  D-011：作業用 ModelContext の破棄による取り消しの検証
//  technical-design 4.1・4.2・4.4
//
//  作業用コンテキスト（ModelContext(container)、autosaveEnabled = false）で変更し、
//  ①正常に保存した場合、②保存前に中止して破棄した場合、③破棄後に画面用コンテキスト（mainContext）を
//  保存した場合、④関連を含むデータの場合を、test-design D-011 の期待結果で判定する。
//  2つのコンテキストでモデルを共有せず、それぞれで取得し直して比較する。
//  本物の save() の失敗は発生させていない（未確認）。結果は「保存前に中止した場合」に限る。
//
//  検証対象のコンテナが開いている間に、同じ保存先を別の ModelContainer で開くと、そのあとの挿入の save() が
//  エラー134020になることを切り分けで確認した（D011DiagnosticTests）。このため、検証対象のコンテナが開いている間の
//  永続ストアの確認は SQLite の直接読み取りだけで行い、新しい ModelContainer での読み直しは、
//  すべての挿入・保存が終わったあとに行う。SQLite の直接読み取りはテストでの確認手段であり、アプリでは使わない。
//

import XCTest
import SwiftData
import SQLite3

// 検証専用のモデル。アプリ本体のモデルではない。
@Model
final class D011Record {
    var label: String
    var value: String

    init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

@Model
final class D011Recipe {
    var name: String
    @Relationship(inverse: \D011Ingredient.recipe) var ingredients: [D011Ingredient] = []
    @Relationship(inverse: \D011Dish.recipe) var dishes: [D011Dish] = []

    init(name: String) {
        self.name = name
    }
}

@Model
final class D011Ingredient {
    var name: String
    var recipe: D011Recipe?

    init(name: String, recipe: D011Recipe) {
        self.name = name
        self.recipe = recipe
    }
}

@Model
final class D011Plan {
    var weekKey: String
    @Relationship(inverse: \D011Dish.plan) var dishes: [D011Dish] = []

    init(weekKey: String) {
        self.weekKey = weekKey
    }
}

@Model
final class D011Dish {
    var servings: Int
    var plan: D011Plan?
    var recipe: D011Recipe?

    init(servings: Int, plan: D011Plan, recipe: D011Recipe) {
        self.servings = servings
        self.plan = plan
        self.recipe = recipe
    }
}

@MainActor
final class D011WorkContextTests: XCTestCase {

    private static let initialRecords = ["A=initial", "B=initial"]
    // 別のコンテキストの保存が画面用コンテキストに反映される機会を与えるため、メインのRunLoopを回す時間（秒）
    private static let mergeWaitSeconds: TimeInterval = 1

    private var storeDirectory: URL!

    override func setUpWithError() throws {
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D011-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
    }

    // 保存先はテスト終了後も削除しない（D-007と同じ理由。使用中のSQLiteファイルを削除しないため）。

    private func makeContainer(url: URL) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        return try ModelContainer(
            for: D011Record.self, D011Recipe.self, D011Ingredient.self, D011Plan.self, D011Dish.self,
            configurations: configuration
        )
    }

    private func makeWorkContext(_ container: ModelContainer) -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func makeMainContext(_ container: ModelContainer, url: URL) -> (ModelContext, [String]) {
        let context = container.mainContext
        let lines = [
            "保存先: \(url.path)",
            "画面用: container.mainContext（既定のautosaveEnabled=\(context.autosaveEnabled)）→ falseに設定",
            "作業用: ModelContext(container)（autosaveEnabled=false）",
        ]
        context.autosaveEnabled = false
        return (context, lines)
    }

    private func waitOnMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(Self.mergeWaitSeconds))
    }

    // MARK: - 単純なデータ（D011Record）

    private func seedRecords(url: URL) throws {
        do {
            let context = ModelContext(try makeContainer(url: url))
            context.insert(D011Record(label: "A", value: "initial"))
            context.insert(D011Record(label: "B", value: "initial"))
            try context.save()
        }
        XCTAssertEqual(try diskRecords(url: url), Self.initialRecords)
    }

    private func records(_ context: ModelContext) throws -> [String] {
        try context.fetch(FetchDescriptor<D011Record>()).map { "\($0.label)=\($0.value)" }.sorted()
    }

    private func diskRecords(url: URL) throws -> [String] {
        try records(ModelContext(try makeContainer(url: url)))
    }

    private func fetchRecord(_ context: ModelContext, _ label: String) throws -> D011Record {
        try XCTUnwrap(context.fetch(FetchDescriptor<D011Record>(predicate: #Predicate { $0.label == label })).first)
    }

    // 作業用コンテキストで、Aを更新・Bを削除・Cを挿入する
    private func applyMixedChanges(_ work: ModelContext) throws {
        try fetchRecord(work, "A").value = "changed"
        work.delete(try fetchRecord(work, "B"))
        work.insert(D011Record(label: "C", value: "inserted"))
    }

    // 検証対象のコンテナが開いている間に使う（新しい ModelContainer は開かず、SQLite だけで確認する）
    private func recordState(_ title: String, main: ModelContext, url: URL) -> String {
        let memory = (try? records(main).description) ?? "fetchエラー"
        return "\(title): 画面用=\(memory) 画面用hasChanges=\(main.hasChanges) SQLite=\(sqliteRecords(storeURL: url))"
    }

    // ① 正常に保存する
    func testD011_1_SaveInWorkContextSucceeds() throws {
        let url = storeDirectory.appendingPathComponent("d011-1.store")
        try seedRecords(url: url)
        let container = try makeContainer(url: url)
        let (main, setup) = makeMainContext(container, url: url)
        var lines = ["[D-011 ①] 作業用コンテキストで A更新・B削除・C挿入 を行い save()"] + setup

        // 画面が表示している想定で、画面用コンテキストに先に読み込んでおく
        let mainA = try fetchRecord(main, "A")
        lines.append(recordState("作業前", main: main, url: url))

        var saveError: Error?
        do {
            let work = makeWorkContext(container)
            try applyMixedChanges(work)
            do { try work.save() } catch { saveError = error }
        }
        lines.append("作業用のsave()のエラー: \(saveError.map { "\($0)" } ?? "なし")")
        lines.append(recordState("save()直後", main: main, url: url) + " 画面用で取得済みのA.value=\(mainA.value)")
        waitOnMainRunLoop()
        lines.append(recordState("\(Int(Self.mergeWaitSeconds))秒後", main: main, url: url) + " 画面用で取得済みのA.value=\(mainA.value)")
        let expected = ["A=changed", "C=inserted"]
        XCTAssertNil(saveError)
        XCTAssertEqual(sqliteRecords(storeURL: url), expected, "SQLite")
        XCTAssertEqual(try records(main), expected, "画面用コンテキストで取得し直した結果")

        // すべての挿入・保存が終わったあとに、新しい ModelContainer で読み直す
        let disk = try diskRecords(url: url)
        lines.append("最後に新しいコンテナで読み直し: \(disk)")
        record(lines)
        XCTAssertEqual(disk, expected, "新コンテナ")
        withExtendedLifetime(container) {}
    }

    // ② 保存前に中止し、作業用コンテキストを保存せずに破棄する
    // ③ そのあと画面用コンテキストを保存する（変更なし／別の正常な変更あり）
    func testD011_2_3_DiscardThenSaveMainContext() throws {
        let url = storeDirectory.appendingPathComponent("d011-2.store")
        try seedRecords(url: url)
        let container = try makeContainer(url: url)
        let (main, setup) = makeMainContext(container, url: url)
        var lines = ["[D-011 ②③] 作業用コンテキストで A更新・B削除・C挿入 を行い、保存せずに破棄。そのあと画面用を save()"] + setup

        _ = try records(main)
        do {
            let work = makeWorkContext(container)
            try applyMixedChanges(work)
            lines.append("破棄前の作業用: \(try records(work)) hasChanges=\(work.hasChanges)")
            // 保存せずにスコープを抜けて破棄する
        }
        waitOnMainRunLoop()
        lines.append(recordState("② 破棄後", main: main, url: url))
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "② SQLite")
        XCTAssertEqual(try records(main), Self.initialRecords, "② 画面用")
        XCTAssertFalse(main.hasChanges, "② 画面用hasChanges")

        // ③-1 変更がない状態で保存
        try main.save()
        lines.append(recordState("③-1 画面用save()後（変更なし）", main: main, url: url))
        XCTAssertEqual(sqliteRecords(storeURL: url), Self.initialRecords, "③-1 SQLite")

        // ③-2 別の正常な変更（Dの挿入）をして保存
        main.insert(D011Record(label: "D", value: "legit"))
        var saveError: Error?
        do { try main.save() } catch { saveError = error }
        lines.append("③-2 画面用save()のエラー: \(saveError.map { "\($0)" } ?? "なし")")
        lines.append(recordState("③-2 画面用save()後（Dを挿入）", main: main, url: url))

        let expected = ["A=initial", "B=initial", "D=legit"]
        XCTAssertNil(saveError, "③-2 画面用save()")
        XCTAssertEqual(sqliteRecords(storeURL: url), expected, "③-2 SQLite")
        XCTAssertEqual(try records(main), expected, "③-2 画面用")

        // すべての挿入・保存が終わったあとに、新しい ModelContainer で読み直す
        let disk = try diskRecords(url: url)
        lines.append("最後に新しいコンテナで読み直し: \(disk)")
        record(lines)
        XCTAssertEqual(disk, expected, "③-2 新コンテナ")
        withExtendedLifetime(container) {}
    }

    // MARK: - ④ 関連を含むデータ（レシピ・材料・週・献立登録）

    private static let initialRelational = [
        "献立 W1:R1×2", "献立 W2:R1×2", "献立 W2:R2×2",
        "材料 I1→R1", "材料 I2→R1", "材料 I3→R2",
        "週 W1[1件]", "週 W2[2件]",
        "レシピ R1[材料2・献立2]", "レシピ R2[材料1・献立1]",
    ].sorted()

    private func seedRelational(url: URL) throws {
        do {
            let context = ModelContext(try makeContainer(url: url))
            let r1 = D011Recipe(name: "R1"), r2 = D011Recipe(name: "R2")
            let w1 = D011Plan(weekKey: "W1"), w2 = D011Plan(weekKey: "W2")
            [r1, r2].forEach { context.insert($0) }
            [w1, w2].forEach { context.insert($0) }
            context.insert(D011Ingredient(name: "I1", recipe: r1))
            context.insert(D011Ingredient(name: "I2", recipe: r1))
            context.insert(D011Ingredient(name: "I3", recipe: r2))
            context.insert(D011Dish(servings: 2, plan: w1, recipe: r1))
            context.insert(D011Dish(servings: 2, plan: w2, recipe: r1))
            context.insert(D011Dish(servings: 2, plan: w2, recipe: r2))
            try context.save()
        }
        XCTAssertEqual(try diskRelational(url: url), Self.initialRelational)
    }

    // 関連を含むデータを、関連の両側から文字列にする
    private func relational(_ context: ModelContext) throws -> [String] {
        var lines: [String] = []
        for dish in try context.fetch(FetchDescriptor<D011Dish>()) {
            lines.append("献立 \(dish.plan?.weekKey ?? "nil"):\(dish.recipe?.name ?? "nil")×\(dish.servings)")
        }
        for ingredient in try context.fetch(FetchDescriptor<D011Ingredient>()) {
            lines.append("材料 \(ingredient.name)→\(ingredient.recipe?.name ?? "nil")")
        }
        for plan in try context.fetch(FetchDescriptor<D011Plan>()) {
            lines.append("週 \(plan.weekKey)[\(plan.dishes.count)件]")
        }
        for recipe in try context.fetch(FetchDescriptor<D011Recipe>()) {
            lines.append("レシピ \(recipe.name)[材料\(recipe.ingredients.count)・献立\(recipe.dishes.count)]")
        }
        return lines.sorted()
    }

    private func diskRelational(url: URL) throws -> [String] {
        try relational(ModelContext(try makeContainer(url: url)))
    }

    // 検証対象のコンテナが開いている間に使う（新しい ModelContainer は開かず、SQLite だけで確認する）
    private func relationalState(_ title: String, main: ModelContext, url: URL) -> [String] {
        [
            "\(title): 画面用hasChanges=\(main.hasChanges)",
            "  画面用=\((try? relational(main).description) ?? "fetchエラー")",
            "  SQLite=\(sqliteRelational(storeURL: url))",
            "  SQLite行数=\(sqliteCounts(storeURL: url))",
        ]
    }

    // レシピR1の削除（材料・関連する全週の献立登録を明示的に削除）、R2の献立の人数変更、R2への材料追加を
    // 作業用コンテキストでまとめて行い、保存せずに破棄する。そのあと画面用を保存する。
    func testD011_4_RelatedDataDiscardThenSaveMainContext() throws {
        let url = storeDirectory.appendingPathComponent("d011-4.store")
        try seedRelational(url: url)
        let container = try makeContainer(url: url)
        let (main, setup) = makeMainContext(container, url: url)
        var lines = ["[D-011 ④] 関連を含むデータを作業用コンテキストでまとめて変更し、保存せずに破棄。そのあと画面用を save()"] + setup

        _ = try relational(main)
        do {
            let work = makeWorkContext(container)
            let recipes = try work.fetch(FetchDescriptor<D011Recipe>())
            let r1 = try XCTUnwrap(recipes.first { $0.name == "R1" })
            let r2 = try XCTUnwrap(recipes.first { $0.name == "R2" })
            r1.dishes.forEach { work.delete($0) }
            r1.ingredients.forEach { work.delete($0) }
            work.delete(r1)
            r2.dishes.forEach { $0.servings = 4 }
            work.insert(D011Ingredient(name: "I4", recipe: r2))
            lines.append("破棄前の作業用: hasChanges=\(work.hasChanges) inserted=\(work.insertedModelsArray.count) changed=\(work.changedModelsArray.count) deleted=\(work.deletedModelsArray.count)")
            // 保存せずにスコープを抜けて破棄する
        }
        waitOnMainRunLoop()
        lines.append(contentsOf: relationalState("② 破棄後", main: main, url: url))
        XCTAssertEqual(sqliteRelational(storeURL: url), Self.initialRelational, "② SQLite")
        XCTAssertEqual(try relational(main), Self.initialRelational, "② 画面用")
        XCTAssertFalse(main.hasChanges, "② 画面用hasChanges")

        try main.save()
        lines.append(contentsOf: relationalState("③-1 画面用save()後（変更なし）", main: main, url: url))
        XCTAssertEqual(sqliteRelational(storeURL: url), Self.initialRelational, "③-1 SQLite")

        // ③-2 別の正常な変更（W1の献立の人数を3に変更）をして保存
        let w1Dish = try XCTUnwrap(main.fetch(FetchDescriptor<D011Dish>()).first { $0.plan?.weekKey == "W1" })
        w1Dish.servings = 3
        try main.save()
        lines.append(contentsOf: relationalState("③-2 画面用save()後（W1の献立を3人に変更）", main: main, url: url))

        let expected = Self.initialRelational.map { $0 == "献立 W1:R1×2" ? "献立 W1:R1×3" : $0 }.sorted()
        XCTAssertEqual(sqliteRelational(storeURL: url), expected, "③-2 SQLite")
        XCTAssertEqual(try relational(main), expected, "③-2 画面用")

        // すべての保存が終わったあとに、新しい ModelContainer で読み直す
        let disk = try diskRelational(url: url)
        lines.append("最後に新しいコンテナで読み直し: \(disk)")
        record(lines)
        XCTAssertEqual(disk, expected, "③-2 新コンテナ")
        withExtendedLifetime(container) {}
    }

    // MARK: - SQLite

    private func sqliteRecords(storeURL: URL) -> [String] {
        query(storeURL: storeURL, "SELECT ZLABEL, ZVALUE FROM ZD011RECORD ORDER BY ZLABEL").map { "\($0[0])=\($0[1])" }
    }

    // 関連を含むデータを、relational(_:) と同じ形式の文字列にする（SQLiteの直接読み取り）
    private func sqliteRelational(storeURL: URL) -> [String] {
        var lines: [String] = []
        lines += query(storeURL: storeURL, """
            SELECT p.ZWEEKKEY, r.ZNAME, d.ZSERVINGS FROM ZD011DISH d
            LEFT JOIN ZD011PLAN p ON d.ZPLAN = p.Z_PK LEFT JOIN ZD011RECIPE r ON d.ZRECIPE = r.Z_PK
            """).map { "献立 \($0[0]):\($0[1])×\($0[2])" }
        lines += query(storeURL: storeURL, """
            SELECT i.ZNAME, r.ZNAME FROM ZD011INGREDIENT i LEFT JOIN ZD011RECIPE r ON i.ZRECIPE = r.Z_PK
            """).map { "材料 \($0[0])→\($0[1])" }
        lines += query(storeURL: storeURL, """
            SELECT p.ZWEEKKEY, (SELECT COUNT(*) FROM ZD011DISH d WHERE d.ZPLAN = p.Z_PK) FROM ZD011PLAN p
            """).map { "週 \($0[0])[\($0[1])件]" }
        lines += query(storeURL: storeURL, """
            SELECT r.ZNAME, (SELECT COUNT(*) FROM ZD011INGREDIENT i WHERE i.ZRECIPE = r.Z_PK),
                   (SELECT COUNT(*) FROM ZD011DISH d WHERE d.ZRECIPE = r.Z_PK) FROM ZD011RECIPE r
            """).map { "レシピ \($0[0])[材料\($0[1])・献立\($0[2])]" }
        return lines.sorted()
    }

    private func sqliteCounts(storeURL: URL) -> String {
        ["ZD011RECIPE", "ZD011INGREDIENT", "ZD011PLAN", "ZD011DISH"].map { table in
            "\(table)=\(query(storeURL: storeURL, "SELECT COUNT(*) FROM \(table)").first?.first ?? "?")"
        }.joined(separator: " ")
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
