//
//  DatabaseShoppingListTests.swift
//  週献立めも
//
//  DB-008：買い物リストの保存の手順の単体テスト（データ層）
//  test-design DB-008-1〜DB-008-7、data-design 5章「削除・トランザクション」
//
//  通常のユニットテストとして毎回実行する。テストごとに独立した一時ディレクトリを作り、そのテストが作ったディレクトリだけを終了時に削除する。
//  計算済みの項目を直接渡す。失敗は本物のSQLiteの動作（テスト用の一時的なデータベースだけに作るトリガー、外部キー）と、データ層の固有のエラーで起こす。注入は使わない。
//  保存先の状態は、Database が使う接続とは別に開いた確認用の接続で読む。
//

import XCTest
import SQLite3
@testable import WeeklyMenu

final class DatabaseShoppingListTests: XCTestCase {

    private var directory: URL?
    private var database: Database?

    // 準備するデータ
    // 週A：週の行あり（needs_recalculation=1）。古い項目2件（購入済みの数値数量の項目と、手動削除の文字数量の項目）
    // 週B：週の行あり（needs_recalculation=0）。項目1件（状態は既定）
    // 週C：週の行なし
    private static let weekA = "2026-10-26"
    private static let weekB = "2026-11-02"
    private static let weekC = "2026-11-09"
    private static let sameKey = "牛肉|numeric|g"          // 週Aの古い項目と新しい項目で同じ固定キー
    private static let oldOnlyKey = "塩|text|ひとつまみ"     // 週Aの古い項目にだけある固定キー
    private static let newKey = "しょうゆ|text|少々"        // 週Aの新しい項目にだけある固定キー
    private static let weekBKey = "玉ねぎ|numeric|個"

    private static let setUpSQL = """
        INSERT INTO shopping_list_week (week_key, needs_recalculation) VALUES ('\(weekA)', 1), ('\(weekB)', 0);
        INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, numeric_quantity, unit, text_quantity) VALUES
          ('\(weekA)', '\(sameKey)', '牛肉', 'numeric', '200', 'g', NULL),
          ('\(weekA)', '\(oldOnlyKey)', '塩', 'text', NULL, NULL, 'ひとつまみ'),
          ('\(weekB)', '\(weekBKey)', '玉ねぎ', 'numeric', '2', '個', NULL);
        INSERT INTO shopping_list_item_state (week_key, item_key, manually_removed, purchased) VALUES
          ('\(weekA)', '\(sameKey)', 0, 1),
          ('\(weekA)', '\(oldOnlyKey)', 1, 0),
          ('\(weekB)', '\(weekBKey)', 0, 0);
        """

    // 週Aの新しい項目：古い項目と同じ固定キーの数値数量と、新しい固定キーの文字数量
    private static let newItemsA = [
        ShoppingListItemRecord(itemKey: sameKey, aggregationName: "牛肉", quantityType: "numeric", numericQuantity: "350", unit: "g", textQuantity: nil),
        ShoppingListItemRecord(itemKey: newKey, aggregationName: "しょうゆ", quantityType: "text", numericQuantity: nil, unit: nil, textQuantity: "少々"),
    ]
    private static let newItemsB = [
        ShoppingListItemRecord(itemKey: weekBKey, aggregationName: "玉ねぎ", quantityType: "numeric", numericQuantity: "3", unit: "個", textQuantity: nil),
    ]
    private static let itemsC = [
        ShoppingListItemRecord(itemKey: "にんじん|numeric|本", aggregationName: "にんじん", quantityType: "numeric", numericQuantity: "1.5", unit: "本", textQuantity: nil),
    ]

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseShoppingListTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory
    }

    override func tearDownWithError() throws {
        database = nil
        // このテストが作ったディレクトリだけを削除する
        if let directory {
            try FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    // MARK: - 補助

    private func databasePath() throws -> String {
        try XCTUnwrap(directory).appendingPathComponent("test.sqlite").path
    }

    // データベースを作り、準備するデータと、必要ならテスト用のトリガーを入れて閉じてから、Database で開く
    private func makeDatabase(trigger: String? = nil) throws -> Database {
        let connection = try DatabaseSchema.openDatabase(path: databasePath())
        try connection.execute(Self.setUpSQL)
        if let trigger { try connection.execute(trigger) }
        XCTAssertEqual(connection.close(), SQLITE_OK)
        let database = try Database(path: databasePath())
        self.database = database
        return database
    }

    // 確認用の別の接続で、保存先の状態を読む
    private struct Stored: Equatable {
        let weeks: [String]             // week_key|needs_recalculation|typeof(needs_recalculation)
        let items: [String]             // week_key|item_key|aggregation_name|quantity_type|numeric_quantity|unit|text_quantity（NULL は「NULL」）
        let states: [String]            // week_key|item_key|manually_removed|purchased
        let itemsWithoutState: [String] // 状態のない項目（week_key|item_key）
        let revision: String
    }

    private func stored() throws -> Stored {
        let connection = try SQLiteConnection.open(path: databasePath(), create: false)
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        return Stored(
            weeks: try connection.queryStrings("""
                SELECT week_key || '|' || needs_recalculation || '|' || typeof(needs_recalculation) FROM shopping_list_week ORDER BY week_key
                """),
            items: try connection.queryStrings("""
                SELECT week_key || '|' || item_key || '|' || aggregation_name || '|' || quantity_type || '|' ||
                  coalesce(numeric_quantity, 'NULL') || '|' || coalesce(unit, 'NULL') || '|' || coalesce(text_quantity, 'NULL')
                FROM shopping_list_item ORDER BY week_key, item_key
                """),
            states: try connection.queryStrings("""
                SELECT week_key || '|' || item_key || '|' || manually_removed || '|' || purchased FROM shopping_list_item_state ORDER BY week_key, item_key
                """),
            itemsWithoutState: try connection.queryStrings("""
                SELECT item.week_key || '|' || item.item_key FROM shopping_list_item AS item
                LEFT JOIN shopping_list_item_state AS state ON state.week_key = item.week_key AND state.item_key = item.item_key
                WHERE state.item_key IS NULL ORDER BY 1
                """),
            revision: try XCTUnwrap(connection.queryStrings("SELECT value FROM meta WHERE key = 'revision'").first))
    }

    private static func readWeeks(_ connection: SQLiteConnection) throws -> [String] {
        try connection.queryStrings("SELECT week_key FROM shopping_list_week ORDER BY week_key")
    }

    // ShoppingListStore が投げたエラーを受け止めて記録し、同じエラーを投げ直す（Database は保存の結果にメッセージを含めないため）
    private final class CapturedError {
        var error: Error?
    }

    private static func capturing(_ captured: CapturedError, _ body: @escaping (SQLiteConnection) throws -> Void) -> (SQLiteConnection) throws -> Void {
        { connection in
            do {
                try body(connection)
            } catch {
                captured.error = error
                throw error
            }
        }
    }

    private static func item(_ week: String, _ record: ShoppingListItemRecord) -> String {
        [week, record.itemKey, record.aggregationName, record.quantityType,
         record.numericQuantity ?? "NULL", record.unit ?? "NULL", record.textQuantity ?? "NULL"].joined(separator: "|")
    }

    private static let weekBItem = "\(weekB)|\(weekBKey)|玉ねぎ|numeric|2|個|NULL"

    // MARK: - DB-008-1 行のある週への反映

    func testDB008_1_ApplyingToExistingWeekReplacesItemsAndStates() async throws {
        let database = try makeDatabase()
        let before = try stored()
        let captured = CapturedError()

        let result = await database.save(changes: Self.capturing(captured) { connection in
            try ShoppingListStore.applyRecalculation([ShoppingListWeekRecord(weekKey: Self.weekA, items: Self.newItemsA)], in: connection)
        }, reload: Self.readWeeks)

        XCTAssertNil(captured.error)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertNil(result.writeStopReason)
        let after = try stored()
        XCTAssertEqual(after.items, [
            "\(Self.weekA)|\(Self.newKey)|しょうゆ|text|NULL|NULL|少々",
            "\(Self.weekA)|\(Self.sameKey)|牛肉|numeric|350|g|NULL",
            Self.weekBItem,
        ], "週Aの古い項目が残らず、新しい項目だけがある（数値数量の項目は text_quantity が、文字数量の項目は numeric_quantity と unit が NULL）")
        XCTAssertEqual(after.states, [
            "\(Self.weekA)|\(Self.newKey)|0|0",
            "\(Self.weekA)|\(Self.sameKey)|0|0",
            "\(Self.weekB)|\(Self.weekBKey)|0|0",
        ], "週Aの古い状態（購入済み・手動削除）が残らず、新しい項目の既定の状態だけがある。週Bは変わらない")
        XCTAssertEqual(after.itemsWithoutState, [], "状態のない項目が残らない")
        XCTAssertEqual(after.weeks, ["\(Self.weekA)|0|integer", "\(Self.weekB)|0|integer"], "週Aの印が0になり、週Bは変わらない")
        XCTAssertEqual(before.revision, "0")
        XCTAssertEqual(after.revision, "1", "revision が1だけ増える")
    }

    // MARK: - DB-008-2 行のない週への反映と0件の反映

    func testDB008_2_ApplyingToMissingWeekCreatesRowAndEmptyResultKeepsRow() async throws {
        let database = try makeDatabase()

        let created = await database.save(changes: { connection in
            try ShoppingListStore.applyRecalculation([ShoppingListWeekRecord(weekKey: Self.weekC, items: Self.itemsC)], in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(created.outcome, .committed)
        var after = try stored()
        XCTAssertEqual(after.weeks, ["\(Self.weekA)|1|integer", "\(Self.weekB)|0|integer", "\(Self.weekC)|0|integer"], "週Cの行が needs_recalculation=0 で作られる")
        XCTAssertTrue(after.items.contains(Self.item(Self.weekC, Self.itemsC[0])))
        XCTAssertTrue(after.states.contains("\(Self.weekC)|\(Self.itemsC[0].itemKey)|0|0"))
        XCTAssertEqual(after.itemsWithoutState, [])
        XCTAssertEqual(after.revision, "1")

        let emptied = await database.save(changes: { connection in
            try ShoppingListStore.applyRecalculation([ShoppingListWeekRecord(weekKey: Self.weekA, items: [])], in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(emptied.outcome, .committed)
        after = try stored()
        XCTAssertEqual(after.weeks, ["\(Self.weekA)|0|integer", "\(Self.weekB)|0|integer", "\(Self.weekC)|0|integer"], "0件の週Aも週の行が残り、印が0になる")
        XCTAssertFalse(after.items.contains { $0.hasPrefix("\(Self.weekA)|") }, "週Aの項目が0件になる")
        XCTAssertFalse(after.states.contains { $0.hasPrefix("\(Self.weekA)|") }, "週Aの状態が0件になる")
        XCTAssertEqual(after.items, [Self.weekBItem, Self.item(Self.weekC, Self.itemsC[0])], "週B・週Cの項目は変わらない")
        XCTAssertEqual(after.revision, "2")
    }

    // MARK: - DB-008-3 複数週の反映

    func testDB008_3_ApplyingMultipleWeeksInOneSaveAndRejectingDuplicateWeek() async throws {
        let database = try makeDatabase()

        let result = await database.save(changes: { connection in
            try ShoppingListStore.applyRecalculation([
                ShoppingListWeekRecord(weekKey: Self.weekA, items: Self.newItemsA),
                ShoppingListWeekRecord(weekKey: Self.weekC, items: Self.itemsC),
            ], in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(result.outcome, .committed)
        let applied = try stored()
        XCTAssertEqual(applied.weeks, ["\(Self.weekA)|0|integer", "\(Self.weekB)|0|integer", "\(Self.weekC)|0|integer"])
        XCTAssertEqual(applied.items, [
            Self.item(Self.weekA, Self.newItemsA[1]), Self.item(Self.weekA, Self.newItemsA[0]),
            Self.weekBItem, Self.item(Self.weekC, Self.itemsC[0]),
        ], "行のある週Aと行のない週Cが、1回の保存で両方反映される")
        XCTAssertEqual(applied.itemsWithoutState, [])
        XCTAssertEqual(applied.revision, "1", "1回の保存で revision は1だけ増える")

        let captured = CapturedError()
        let duplicate = await database.save(changes: Self.capturing(captured) { connection in
            try ShoppingListStore.applyRecalculation([
                ShoppingListWeekRecord(weekKey: Self.weekA, items: []),
                ShoppingListWeekRecord(weekKey: Self.weekB, items: Self.newItemsB),
                ShoppingListWeekRecord(weekKey: Self.weekA, items: Self.newItemsA),
            ], in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(captured.error as? ShoppingListStoreError, .duplicateWeek(weekKey: Self.weekA), "同じ週を2回指定するとデータ層の固有のエラーになる")
        XCTAssertEqual(duplicate.outcome, .notCommitted(.rolledBack(stage: .changes, code: nil)))
        XCTAssertNil(duplicate.writeStopReason)
        XCTAssertEqual(try stored(), applied, "データと revision は変わらない")
    }

    // MARK: - DB-008-4 状態の UPDATE

    func testDB008_4_UpdatingStatesChangesOnlyTargetRowAndRejectsMissingItem() async throws {
        let database = try makeDatabase()
        let before = try stored()

        // 値が変わる更新：週Aの oldOnlyKey の購入済み（0→1）、週Bの項目の手動削除（0→1）
        let changed = await database.save(changes: { connection in
            try ShoppingListStore.setPurchased(true, weekKey: Self.weekA, itemKey: Self.oldOnlyKey, in: connection)
            try ShoppingListStore.setManuallyRemoved(true, weekKey: Self.weekB, itemKey: Self.weekBKey, in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(changed.outcome, .committed)
        let afterChange = try stored()
        XCTAssertEqual(afterChange.states, [
            "\(Self.weekA)|\(Self.oldOnlyKey)|1|1",
            "\(Self.weekA)|\(Self.sameKey)|0|1",
            "\(Self.weekB)|\(Self.weekBKey)|1|0",
        ], "対象の状態の行の、対象の列だけが変わる")
        XCTAssertEqual(afterChange.items, before.items, "項目は変わらない")
        XCTAssertEqual(afterChange.weeks, before.weeks, "週の行は変わらない")
        XCTAssertEqual(afterChange.revision, "1")

        // 値が今と同じ更新：週Aの sameKey の購入済み（1→1）、oldOnlyKey の手動削除（1→1）
        let sameValue = await database.save(changes: { connection in
            try ShoppingListStore.setPurchased(true, weekKey: Self.weekA, itemKey: Self.sameKey, in: connection)
            try ShoppingListStore.setManuallyRemoved(true, weekKey: Self.weekA, itemKey: Self.oldOnlyKey, in: connection)
        }, reload: Self.readWeeks)

        print("DB-008-4: 値が今と同じ更新の保存の結果 = \(sameValue.outcome)")
        XCTAssertEqual(sameValue.outcome, .committed, "値が今と同じでも、条件に合う行を SQLite が更新した行として1行に数え、正常に終わる")
        let afterSame = try stored()
        XCTAssertEqual(afterSame.states, afterChange.states)
        XCTAssertEqual(afterSame.revision, "2")

        // 存在しない項目の状態の更新
        let captured = CapturedError()
        let missing = await database.save(changes: Self.capturing(captured) { connection in
            try ShoppingListStore.setPurchased(false, weekKey: Self.weekA, itemKey: Self.newKey, in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(captured.error as? ShoppingListStoreError, .stateNotFound(weekKey: Self.weekA, itemKey: Self.newKey),
                       "データ層の固有のエラーになる（SQLiteのエラーではない）")
        XCTAssertEqual(missing.outcome, .notCommitted(.rolledBack(stage: .changes, code: nil)))
        XCTAssertNil(missing.writeStopReason)
        XCTAssertEqual(try stored(), afterSame, "データと revision は変わらない")
    }

    // MARK: - DB-008-5 項目のない状態の挿入

    func testDB008_5_InsertingStateWithoutItemIsRejectedByForeignKey() throws {
        let connection = try DatabaseSchema.openDatabase(path: databasePath())
        defer { XCTAssertEqual(connection.close(), SQLITE_OK) }
        try connection.execute(Self.setUpSQL)

        XCTAssertThrowsError(try connection.execute("""
            INSERT INTO shopping_list_item_state (week_key, item_key, manually_removed, purchased) VALUES (?, ?, 0, 0)
            """, binding: [Self.weekA, Self.newKey])) { error in
            guard case let .statementFailed(code, message)? = error as? SQLiteConnectionError else {
                return XCTFail("SQLiteのエラーになる: \(error)")
            }
            print("DB-008-5: 拡張コード = \(code)、メッセージ = \(message)")
            XCTAssertEqual(code & 0xFF, SQLITE_CONSTRAINT, "基本コードは19")
            XCTAssertEqual(message, "FOREIGN KEY constraint failed")
        }
        XCTAssertEqual(try connection.queryStrings("SELECT count(*) FROM shopping_list_item_state WHERE item_key = ?", binding: [Self.newKey]), ["0"])
    }

    // MARK: - DB-008-6 複数週の反映の途中の失敗

    func testDB008_6_FailureWhileApplyingSecondWeekRollsBackAllWeeks() async throws {
        // 週Aの新しい項目（newKey）ができたあとにだけ、週Bの状態の挿入で失敗するトリガー
        let message = "DB-008-6: 週Bの状態の挿入で失敗"
        let database = try makeDatabase(trigger: """
            CREATE TRIGGER test_fail_week_b BEFORE INSERT ON shopping_list_item_state
            WHEN NEW.week_key = '\(Self.weekB)'
              AND (SELECT count(*) FROM shopping_list_item WHERE week_key = '\(Self.weekA)' AND item_key = '\(Self.newKey)') = 1
            BEGIN SELECT RAISE(ABORT, '\(message)'); END
            """)
        let before = try stored()
        let captured = CapturedError()

        let result = await database.save(changes: Self.capturing(captured) { connection in
            try ShoppingListStore.applyRecalculation([
                ShoppingListWeekRecord(weekKey: Self.weekA, items: Self.newItemsA),
                ShoppingListWeekRecord(weekKey: Self.weekB, items: Self.newItemsB),
            ], in: connection)
        }, reload: Self.readWeeks)

        print("\(message)：受け止めたエラー = \(String(describing: captured.error))、保存の結果 = \(result.outcome)")
        guard case let .statementFailed(_, errorMessage)? = captured.error as? SQLiteConnectionError else {
            return XCTFail("SQLiteのエラーを受け止める: \(String(describing: captured.error))")
        }
        XCTAssertEqual(errorMessage, message, "トリガーの固有のメッセージと一致する（週Aの新しい項目ができたあと、週Bの状態の挿入で失敗した）")
        guard case .notCommitted(.rolledBack(stage: .changes, _)) = result.outcome else {
            return XCTFail("Database の取り消し（⑤）で「確定していない」と判定される: \(result.outcome)")
        }
        XCTAssertNil(result.writeStopReason)
        XCTAssertEqual(try stored(), before, "先に反映した週Aを含め、両方の週の週の行、項目、状態、needs_recalculation、revision が保存の前のまま")
    }

    // MARK: - DB-008-7 計算が失敗したときの印の保存

    func testDB008_7_MarkingNeedsRecalculationKeepsItemsAndCreatesRowOnlyForMissingWeek() async throws {
        let database = try makeDatabase()
        // 週Aの印を0にしておき、1になることを確かめられるようにする
        let reset = await database.save(changes: { connection in
            try connection.execute("UPDATE shopping_list_week SET needs_recalculation = 0 WHERE week_key = ?", binding: [Self.weekA])
        }, reload: Self.readWeeks)
        XCTAssertEqual(reset.outcome, .committed)
        let before = try stored()
        XCTAssertEqual(before.weeks, ["\(Self.weekA)|0|integer", "\(Self.weekB)|0|integer"])

        // 週Aと週Cを1回の保存で。同じ週（週A）の重複指定はエラーにしない
        let result = await database.save(changes: { connection in
            try ShoppingListStore.markNeedsRecalculation(weekKeys: [Self.weekA, Self.weekC, Self.weekA], in: connection)
        }, reload: Self.readWeeks)

        XCTAssertEqual(result.outcome, .committed)
        XCTAssertNil(result.writeStopReason)
        let after = try stored()
        XCTAssertEqual(after.weeks, ["\(Self.weekA)|1|integer", "\(Self.weekB)|0|integer", "\(Self.weekC)|1|integer"],
                       "週Aの印が1になり、週Cの行が印1で作られる。週Bは変わらない")
        XCTAssertEqual(after.items, before.items, "項目は変わらない（週Cの項目は作られない）")
        XCTAssertEqual(after.states, before.states, "状態は変わらない（週Cの状態は作られない）")
        XCTAssertEqual(after.revision, String(Int(before.revision)! + 1), "重複指定があっても revision は1だけ増える")
    }
}
