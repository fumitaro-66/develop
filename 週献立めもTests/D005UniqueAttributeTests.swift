//
//  D005UniqueAttributeTests.swift
//  週献立めも
//
//  D-005：@Attribute(.unique) の重複時の動作の検証
//  technical-design 4.1・4.3・4.4
//
//  動作を記録するテスト。重複時の動作（エラー／上書き／その他）は合否に使わず、
//  テスト結果の添付に記録する。合否に使うのは、検証の前提（初期データの保存）だけ。
//  重複操作でプロセスが異常終了する可能性があるため、ケースごとに -only-testing で1件ずつ実行する。
//

import XCTest
import SwiftData
import SQLite3

// 検証専用のモデル。アプリ本体のモデルではない。
@Model
final class D005UniqueRecord {
    @Attribute(.unique) var id: UUID
    var value: String

    init(id: UUID, value: String) {
        self.id = id
        self.value = value
    }
}

// 比較用：.unique を付けないモデル
@Model
final class D005PlainRecord {
    var id: UUID
    var value: String

    init(id: UUID, value: String) {
        self.id = id
        self.value = value
    }
}

@MainActor
final class D005UniqueAttributeTests: XCTestCase {

    private let sharedID = UUID()
    private var storeDirectory: URL!

    override func setUpWithError() throws {
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D005-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
    }

    // 保存先はテスト終了後も削除しない（D-007と同じ理由。使用中のSQLiteファイルを削除しないため）。

    private func makeContainer(_ type: any PersistentModel.Type, url: URL) throws -> ModelContainer {
        let configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: type, configurations: configuration)
    }

    private func makeMainContext(_ type: any PersistentModel.Type, url: URL) throws -> (ModelContainer, ModelContext, [String]) {
        let container = try makeContainer(type, url: url)
        let context = container.mainContext
        let lines = [
            "保存先: \(url.path)",
            "コンテキスト: container.mainContext（既定のautosaveEnabled=\(context.autosaveEnabled)）→ falseに設定",
            "使用したID: \(sharedID.uuidString)",
        ]
        context.autosaveEnabled = false
        return (container, context, lines)
    }

    // MARK: - 状態の取得

    private func uniqueRecords(_ context: ModelContext) -> String {
        do {
            return try context.fetch(FetchDescriptor<D005UniqueRecord>())
                .map { "\($0.id == sharedID ? "共通ID" : $0.id.uuidString)=\($0.value)" }.sorted().description
        } catch {
            return "fetchエラー: \(error)"
        }
    }

    private func plainRecords(_ context: ModelContext) -> String {
        do {
            return try context.fetch(FetchDescriptor<D005PlainRecord>())
                .map { "\($0.id == sharedID ? "共通ID" : $0.id.uuidString)=\($0.value)" }.sorted().description
        } catch {
            return "fetchエラー: \(error)"
        }
    }

    // 別のModelContainer（別の永続ストア接続）で開いて読み直す
    private func diskRecords(_ type: any PersistentModel.Type, url: URL) -> String {
        do {
            let context = ModelContext(try makeContainer(type, url: url))
            return type == D005UniqueRecord.self ? uniqueRecords(context) : plainRecords(context)
        } catch {
            return "読み直しエラー: \(error)"
        }
    }

    private func state(_ title: String, _ type: any PersistentModel.Type, context: ModelContext, url: URL, table: String) -> String {
        let memory = type == D005UniqueRecord.self ? uniqueRecords(context) : plainRecords(context)
        return "\(title): メモリ=\(memory) hasChanges=\(context.hasChanges)"
            + " inserted=\(context.insertedModelsArray.count) changed=\(context.changedModelsArray.count) deleted=\(context.deletedModelsArray.count)"
            + " 新コンテナ=\(diskRecords(type, url: url)) SQLite=\(sqliteRows(storeURL: url, table: table))"
    }

    private func describe(_ error: Error?) -> String {
        error.map { "\(type(of: $0)): \($0)" } ?? "なし"
    }

    private func saveCatchingError(_ context: ModelContext) -> Error? {
        do {
            try context.save()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - ケース1：保存済みのIDと同じIDのデータを挿入して save()

    func testCase1_InsertDuplicateOfSaved() throws {
        let url = storeDirectory.appendingPathComponent("case1.store")
        try seedUnique(url: url, value: "saved")
        let (container, context, setup) = try makeMainContext(D005UniqueRecord.self, url: url)
        var lines = ["[D-005 ケース1] 保存済みのIDと同じIDのデータを挿入して save()（.unique あり）"] + setup
        lines.append(contentsOf: sqliteSchema(storeURL: url, table: "ZD005UNIQUERECORD"))

        context.insert(D005UniqueRecord(id: sharedID, value: "inserted"))
        lines.append(state("挿入後", D005UniqueRecord.self, context: context, url: url, table: "ZD005UNIQUERECORD"))
        lines.append("save()のエラー: \(describe(saveCatchingError(context)))")
        lines.append(state("save()後", D005UniqueRecord.self, context: context, url: url, table: "ZD005UNIQUERECORD"))
        record(lines)
        withExtendedLifetime(container) {}
    }

    // MARK: - ケース2：未保存の状態で同じIDのデータを2件挿入して save()

    func testCase2_InsertTwoDuplicatesUnsaved() throws {
        let url = storeDirectory.appendingPathComponent("case2.store")
        let (container, context, setup) = try makeMainContext(D005UniqueRecord.self, url: url)
        var lines = ["[D-005 ケース2] 未保存の状態で同じIDのデータを2件挿入して save()（.unique あり）"] + setup

        context.insert(D005UniqueRecord(id: sharedID, value: "first"))
        context.insert(D005UniqueRecord(id: sharedID, value: "second"))
        lines.append(state("挿入後", D005UniqueRecord.self, context: context, url: url, table: "ZD005UNIQUERECORD"))
        lines.append("save()のエラー: \(describe(saveCatchingError(context)))")
        lines.append(state("save()後", D005UniqueRecord.self, context: context, url: url, table: "ZD005UNIQUERECORD"))
        lines.append(contentsOf: sqliteSchema(storeURL: url, table: "ZD005UNIQUERECORD"))
        record(lines)
        withExtendedLifetime(container) {}
    }

    // MARK: - ケース3：保存済みのIDのデータを削除し、同じIDのデータを挿入して1回の save()（復元と同じ操作）

    func testCase3_DeleteAndInsertSameIDInOneSave() throws {
        let url = storeDirectory.appendingPathComponent("case3.store")
        try seedUnique(url: url, value: "old")
        let (container, context, setup) = try makeMainContext(D005UniqueRecord.self, url: url)
        var lines = ["[D-005 ケース3] 保存済みのIDのデータを削除し、同じIDのデータを挿入して1回の save()（.unique あり）"] + setup

        let old = try XCTUnwrap(context.fetch(FetchDescriptor<D005UniqueRecord>()).first)
        context.delete(old)
        context.insert(D005UniqueRecord(id: sharedID, value: "new"))
        lines.append(state("削除・挿入後", D005UniqueRecord.self, context: context, url: url, table: "ZD005UNIQUERECORD"))
        lines.append("save()のエラー: \(describe(saveCatchingError(context)))")
        lines.append(state("save()後", D005UniqueRecord.self, context: context, url: url, table: "ZD005UNIQUERECORD"))
        record(lines)
        withExtendedLifetime(container) {}
    }

    // MARK: - 比較：.unique なしで、ケース1と同じ操作

    func testControl_PlainInsertDuplicateOfSaved() throws {
        let url = storeDirectory.appendingPathComponent("control.store")
        do {
            let context = ModelContext(try makeContainer(D005PlainRecord.self, url: url))
            context.insert(D005PlainRecord(id: sharedID, value: "saved"))
            try context.save()
        }
        XCTAssertEqual(sqliteRows(storeURL: url, table: "ZD005PLAINRECORD").count, 1, "検証の前提：初期データ1件")

        let (container, context, setup) = try makeMainContext(D005PlainRecord.self, url: url)
        var lines = ["[D-005 比較] 保存済みのIDと同じIDのデータを挿入して save()（.unique なし）"] + setup
        lines.append(contentsOf: sqliteSchema(storeURL: url, table: "ZD005PLAINRECORD"))

        context.insert(D005PlainRecord(id: sharedID, value: "inserted"))
        lines.append("save()のエラー: \(describe(saveCatchingError(context)))")
        lines.append(state("save()後", D005PlainRecord.self, context: context, url: url, table: "ZD005PLAINRECORD"))
        record(lines)
        withExtendedLifetime(container) {}
    }

    // 初期データ（共通IDの1件）を保存し、ディスク上にあることを確認する（検証の前提）
    private func seedUnique(url: URL, value: String) throws {
        do {
            let context = ModelContext(try makeContainer(D005UniqueRecord.self, url: url))
            context.insert(D005UniqueRecord(id: sharedID, value: value))
            try context.save()
        }
        XCTAssertEqual(sqliteRows(storeURL: url, table: "ZD005UNIQUERECORD").count, 1, "検証の前提：初期データ1件")
    }

    // MARK: - SQLite

    // 保存されている行（Z_PK、ZIDの16進、ZVALUE）
    private func sqliteRows(storeURL: URL, table: String) -> [String] {
        query(storeURL: storeURL, "SELECT Z_PK, hex(ZID), ZVALUE FROM \(table) ORDER BY Z_PK")
            .map { "Z_PK=\($0[0]) ZID=\($0[1]) ZVALUE=\($0[2])" }
    }

    // テーブルと索引の定義（一意制約が付いたかを確認する）
    private func sqliteSchema(storeURL: URL, table: String) -> [String] {
        let rows = query(storeURL: storeURL, "SELECT type, name, sql FROM sqlite_master WHERE tbl_name = '\(table)'")
        return rows.isEmpty ? ["SQLite定義: \(table) が見つかりませんでした"] : rows.map { "SQLite定義: \($0[0]) \($0[1]): \($0[2])" }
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
