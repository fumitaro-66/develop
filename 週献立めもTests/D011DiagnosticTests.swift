//
//  D011DiagnosticTests.swift
//  週献立めも
//
//  D-011の切り分け：エラー134020の発生条件を調べる（記録のみ。挙動は合否に使わない）
//  モデル構成ごとに、
//    新規：保存先を作成したコンテナで、そのまま挿入して save()
//    開き直し：別のコンテナで初期データを保存して破棄したあと、新しいコンテナで開き直して挿入して save()
//  を、作業用コンテキスト（ModelContext(container)）と画面用コンテキスト（mainContext）で行い、エラーを記録する。
//

import XCTest
import SwiftData

// 切り分け専用：関連付けを持たない2つ目のモデル
@Model
final class D011DiagPlain {
    var name: String

    init(name: String) {
        self.name = name
    }
}

@MainActor
final class D011DiagnosticTests: XCTestCase {

    private var storeDirectory: URL!

    // 意図的にエラーを再現させる診断テストのため、通常のユニットテストの実行ではスキップする。
    // 実行するときは環境変数 RUN_D011_DIAGNOSTICS=1 を渡す
    // （xcodebuild では TEST_RUNNER_RUN_D011_DIAGNOSTICS=1 を付けて実行する）。
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["RUN_D011_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("D-011の診断テスト（RUN_D011_DIAGNOSTICS=1 のときだけ実行する）")
        }
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D011Diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
    }

    // 保存先はテスト終了後も削除しない（D-007と同じ理由）。

    private static let recordOnly: [any PersistentModel.Type] = [D011Record.self]
    private static let allFive: [any PersistentModel.Type] = [D011Record.self, D011Recipe.self, D011Ingredient.self, D011Plan.self, D011Dish.self]
    private static let recordAndPlain: [any PersistentModel.Type] = [D011Record.self, D011DiagPlain.self]
    private static let relationalOnly: [any PersistentModel.Type] = [D011Recipe.self, D011Ingredient.self, D011Plan.self, D011Dish.self]

    private func makeContainer(_ types: [any PersistentModel.Type], url: URL) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: Schema(types), configurations: configuration)
    }

    private func describe(_ error: Error?) -> String {
        guard let error else { return "なし" }
        let ns = error as NSError
        return "\(ns.domain) Code=\(ns.code) \(ns.localizedDescription)"
    }

    private func saving(_ context: ModelContext) -> Error? {
        do {
            try context.save()
            return nil
        } catch {
            return error
        }
    }

    // 作業用と画面用で、それぞれ1件挿入して save() する
    private func insertAndSave(
        _ container: ModelContainer, label: String,
        insert: (ModelContext, String) -> Void
    ) -> [String] {
        var lines: [String] = []
        do {
            let work = ModelContext(container)
            work.autosaveEnabled = false
            insert(work, "\(label)-work")
            lines.append("  作業用コンテキストで挿入して save(): エラー=\(describe(saving(work)))")
        }
        let main = container.mainContext
        main.autosaveEnabled = false
        insert(main, "\(label)-main")
        lines.append("  画面用コンテキストで挿入して save(): エラー=\(describe(saving(main)))")
        return lines
    }

    private func run(
        _ title: String, types: [any PersistentModel.Type],
        seed: (ModelContext) -> Void,
        insert: @escaping (ModelContext, String) -> Void
    ) throws {
        let names = types.map { "\($0)" }.joined(separator: "、")
        var lines = ["[D-011 切り分け] \(title)", "モデル構成: \(names)"]

        // 新規：保存先を作成したコンテナで、そのまま挿入して保存
        let freshURL = storeDirectory.appendingPathComponent("fresh.store")
        do {
            let container = try makeContainer(types, url: freshURL)
            lines.append("新規（保存先を作成したコンテナのまま）:")
            lines.append(contentsOf: insertAndSave(container, label: "fresh", insert: insert))
            withExtendedLifetime(container) {}
        }

        // 開き直し：初期データを別のコンテナで保存して破棄したあと、新しいコンテナで開き直す
        let reopenURL = storeDirectory.appendingPathComponent("reopen.store")
        var seedError: Error?
        do {
            let context = ModelContext(try makeContainer(types, url: reopenURL))
            seed(context)
            seedError = saving(context)
        }
        lines.append("開き直し（初期データを別のコンテナで保存。エラー=\(describe(seedError))。そのコンテナを破棄して新しいコンテナで開く）:")
        let reopened = try makeContainer(types, url: reopenURL)
        lines.append(contentsOf: insertAndSave(reopened, label: "reopen", insert: insert))
        withExtendedLifetime(reopened) {}

        record(lines)
    }

    // 1. D011Record だけ
    func testDiag1_RecordOnly() throws {
        try run("1. D011Record だけ", types: Self.recordOnly,
                seed: { $0.insert(D011Record(label: "seed", value: "initial")) },
                insert: { context, label in context.insert(D011Record(label: label, value: "inserted")) })
    }

    // 2. 5種類（D-011と同じ構成）で D011Record を挿入
    func testDiag2_AllFive_InsertRecord() throws {
        try run("2. 5種類（D-011と同じ構成）で D011Record を挿入", types: Self.allFive,
                seed: { $0.insert(D011Record(label: "seed", value: "initial")) },
                insert: { context, label in context.insert(D011Record(label: label, value: "inserted")) })
    }

    // 3a. 関連付けのあるモデルを外す（D011Record ＋ 関連付けのない D011DiagPlain）
    func testDiag3a_RecordAndPlain_InsertRecord() throws {
        try run("3a. 関連付けのあるモデルを外す（D011Record ＋ D011DiagPlain）で D011Record を挿入", types: Self.recordAndPlain,
                seed: { $0.insert(D011Record(label: "seed", value: "initial")) },
                insert: { context, label in context.insert(D011Record(label: label, value: "inserted")) })
    }

    // 3b. 関連付けのある4種類だけで、関連付けのあるモデル（D011Recipe）を挿入
    func testDiag3b_RelationalOnly_InsertRecipe() throws {
        try run("3b. 関連付けのある4種類だけで D011Recipe を挿入", types: Self.relationalOnly,
                seed: { $0.insert(D011Recipe(name: "seed")) },
                insert: { context, label in context.insert(D011Recipe(name: label)) })
    }

    // 3c. 5種類で、関連付けのあるモデル（D011Recipe）を挿入
    func testDiag3c_AllFive_InsertRecipe() throws {
        try run("3c. 5種類で D011Recipe を挿入", types: Self.allFive,
                seed: { $0.insert(D011Record(label: "seed", value: "initial")) },
                insert: { context, label in context.insert(D011Recipe(name: label)) })
    }

    // MARK: - 2回目の切り分け：元のD-011に固有の操作を、基準の手順に1つずつ加える
    //
    // 基準：5種類のモデル、Schemaで初期化。初期データを別のコンテナで保存して破棄し、
    // 検証対象のコンテナで開き直して、作業用・画面用の順に挿入して save() する（1回目の「開き直し」と同じ）。

    // 元のD-011と同じ初期化方法（モデルの型を並べて渡す）
    private func makeContainerVariadic(url: URL) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        return try ModelContainer(
            for: D011Record.self, D011Recipe.self, D011Ingredient.self, D011Plan.self, D011Dish.self,
            configurations: configuration
        )
    }

    private func reopenCase(
        _ title: String, variadic: Bool = false, types: [any PersistentModel.Type] = allFive,
        afterSeed: (URL) throws -> [String] = { _ in [] },
        beforeInsert: (ModelContainer, URL) throws -> [String] = { _, _ in [] }
    ) throws {
        let url = storeDirectory.appendingPathComponent("case.store")
        let make: (URL) throws -> ModelContainer = variadic ? makeContainerVariadic : { try self.makeContainer(types, url: $0) }
        var lines = [
            "[D-011 切り分け2] \(title)",
            "モデル構成: \(types.map { "\($0)" }.joined(separator: "、"))",
            "初期化方法: \(variadic ? "ModelContainer(for: D011Record.self, ...)（元のD-011と同じ）" : "ModelContainer(for: Schema(types), ...)（基準）")",
        ]
        var seedError: Error?
        do {
            let context = ModelContext(try make(url))
            context.insert(D011Record(label: "seed", value: "initial"))
            seedError = saving(context)
        }
        lines.append("初期データを別のコンテナで保存して破棄: エラー=\(describe(seedError))")
        lines.append(contentsOf: try afterSeed(url))

        let container = try make(url)
        lines.append("検証対象のコンテナで開き直し")
        lines.append(contentsOf: try beforeInsert(container, url))
        lines.append(contentsOf: insertAndSave(container, label: "case", insert: { context, label in
            context.insert(D011Record(label: label, value: "inserted"))
        }))
        withExtendedLifetime(container) {}
        record(lines)
    }

    // 同じ保存先を別のコンテナで開き、そのコンテナで取得する
    private func openAndFetch(_ url: URL, types: [any PersistentModel.Type] = allFive) throws -> (ModelContainer, Int) {
        let other = try makeContainer(types, url: url)
        let count = try ModelContext(other).fetch(FetchDescriptor<D011Record>()).count
        return (other, count)
    }

    func testDiag2_0_Baseline() throws {
        try reopenCase("基準（1回目の「開き直し」と同じ手順）")
    }

    // A1：挿入・保存の間も、別のコンテナを開いたまま使える状態にしておく
    func testDiag2_A1_OtherContainerOpenDuringSave() throws {
        var other: ModelContainer?
        try reopenCase("A1. 別のコンテナで同じ保存先を開いて取得し、そのコンテナを保持したまま挿入・保存", beforeInsert: { _, url in
            let (container, count) = try openAndFetch(url)
            other = container
            return ["別のコンテナで同じ保存先を開いて取得（D011Record \(count)件）。保存の間も保持する"]
        })
        withExtendedLifetime(other) {}
    }

    // A2：別のコンテナで取得したあと、そのコンテナは以後使わない（スコープを抜けて参照をなくす）
    func testDiag2_A2_OtherContainerUsedThenReleased() throws {
        try reopenCase("A2. 別のコンテナで同じ保存先を開いて取得し、そのコンテナを使い終えてから挿入・保存", beforeInsert: { _, url in
            let count = try openAndFetch(url).1
            return ["別のコンテナで同じ保存先を開いて取得（D011Record \(count)件）。そのコンテナは以後使わず、参照も残さない"]
        })
    }

    // A3：検証対象のコンテナを作る前に、別のコンテナで開いて取得し、使い終える（元のD-011の初期データ確認と同じ順序）
    func testDiag2_A3_OtherContainerBeforeReopen() throws {
        try reopenCase("A3. 初期データの保存後、検証対象のコンテナを作る前に、別のコンテナで開いて取得し、使い終える", afterSeed: { url in
            let count = try openAndFetch(url).1
            return ["別のコンテナで同じ保存先を開いて取得（D011Record \(count)件）。そのコンテナは以後使わない"]
        })
    }

    // B1：挿入の前に、画面用コンテキストで #Predicate による取得をする（元のD-011と同じ取得）
    func testDiag2_B1_PredicateFetchBeforeInsert() throws {
        try reopenCase("B1. 挿入の前に、画面用コンテキストで #Predicate による取得", beforeInsert: { container, _ in
            let label = "seed"
            let found = try container.mainContext.fetch(FetchDescriptor<D011Record>(predicate: #Predicate { $0.label == label })).count
            return ["画面用コンテキストで #Predicate { $0.label == \"seed\" } の取得（\(found)件）"]
        })
    }

    // B2：比較用。挿入の前に、画面用コンテキストで条件なしの取得をする
    func testDiag2_B2_PlainFetchBeforeInsert() throws {
        try reopenCase("B2. 挿入の前に、画面用コンテキストで条件なしの取得", beforeInsert: { container, _ in
            let found = try container.mainContext.fetch(FetchDescriptor<D011Record>()).count
            return ["画面用コンテキストで条件なしの取得（\(found)件）"]
        })
    }

    // C1：元のD-011と同じ初期化方法（モデルの型を並べて渡す）
    func testDiag2_C1_VariadicInit() throws {
        try reopenCase("C1. 初期化方法を元のD-011と同じにする", variadic: true)
    }

    // D：モデル数の影響（A1・A2で差が出たため、D011Record だけの構成で同じ操作をする）
    func testDiag2_D_A1_RecordOnly() throws {
        var other: ModelContainer?
        try reopenCase("D-A1. D011Record だけの構成で A1 と同じ操作", types: Self.recordOnly, beforeInsert: { _, url in
            let (container, count) = try openAndFetch(url, types: Self.recordOnly)
            other = container
            return ["別のコンテナで同じ保存先を開いて取得（D011Record \(count)件）。保存の間も保持する"]
        })
        withExtendedLifetime(other) {}
    }

    func testDiag2_D_A2_RecordOnly() throws {
        try reopenCase("D-A2. D011Record だけの構成で A2 と同じ操作", types: Self.recordOnly, beforeInsert: { _, url in
            let count = try openAndFetch(url, types: Self.recordOnly).1
            return ["別のコンテナで同じ保存先を開いて取得（D011Record \(count)件）。そのコンテナは以後使わず、参照も残さない"]
        })
    }

    private func record(_ lines: [String]) {
        let text = lines.joined(separator: "\n")
        print(text)
        let attachment = XCTAttachment(string: text)
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
