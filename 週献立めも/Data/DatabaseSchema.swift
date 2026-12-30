//
//  DatabaseSchema.swift
//  週献立めも
//
//  データベースの構成（スキーマ v1）と、構成の版（PRAGMA user_version）による初期化の判定
//  technical-design 4.5（表の設計）・4.6「構成の版」
//  表の定義は technical-design 4.5 の SQL と同じ内容にする（変えるときは設計書と同時に変える）。
//

import Foundation
import SQLite3

// 構成の版の判定で、データベースを使えないと判断した理由
enum DatabaseSchemaError: Error, Equatable {
    case tablesWithoutVersion(tables: [String])    // user_version が0なのに表がある（想定外の状態）
    case missingTables(tables: [String])           // user_version が1なのに必要な表がそろっていない
    case newerVersion(Int)                          // アプリが知っている版より新しい
    case notInitialized                             // user_version が0で表がない（構成を確かめるだけの処理では初期化しない）
}

enum DatabaseSchema {

    static let currentVersion = 1

    static let tableNames = [
        "recipe", "recipe_ingredient", "weekly_plan", "planned_dish", "seasoning",
        "shopping_list_week", "shopping_list_item", "shopping_list_item_state", "meta",
    ]

    // technical-design 4.5 の SQL
    static let version1SQL = """
        CREATE TABLE recipe (
          id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
          name TEXT NOT NULL CHECK (length(name) > 0 AND name = trim(name, ' ' || char(12288))),
          baseline_servings INTEGER NOT NULL CHECK (baseline_servings BETWEEN 1 AND 99),
          reference_url TEXT,
          notes TEXT,
          created_at TEXT,
          updated_at TEXT
        );
        CREATE TABLE recipe_ingredient (
          id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
          recipe_id TEXT NOT NULL REFERENCES recipe(id) ON DELETE RESTRICT,
          ingredient_name TEXT NOT NULL CHECK (length(ingredient_name) > 0 AND ingredient_name = trim(ingredient_name, ' ' || char(12288))),
          quantity_type TEXT NOT NULL CHECK (quantity_type IN ('numeric', 'text')),
          numeric_amount TEXT,
          unit TEXT,
          text_amount TEXT,
          display_order INTEGER NOT NULL CHECK (display_order >= 0),
          CHECK (
            (quantity_type = 'numeric'
              AND numeric_amount IS NOT NULL AND length(numeric_amount) > 0
              AND unit IS NOT NULL AND length(unit) > 0 AND unit = trim(unit, ' ' || char(12288))
              AND text_amount IS NULL)
            OR
            (quantity_type = 'text'
              AND text_amount IS NOT NULL AND length(text_amount) > 0 AND text_amount = trim(text_amount, ' ' || char(12288))
              AND numeric_amount IS NULL AND unit IS NULL)
          )
        );
        CREATE INDEX recipe_ingredient_recipe_id ON recipe_ingredient(recipe_id);

        CREATE TABLE weekly_plan (
          id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
          week_key TEXT NOT NULL UNIQUE CHECK (week_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]')
        );
        CREATE TABLE planned_dish (
          id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
          plan_id TEXT NOT NULL REFERENCES weekly_plan(id) ON DELETE RESTRICT,
          recipe_id TEXT NOT NULL REFERENCES recipe(id) ON DELETE RESTRICT,
          weekday INTEGER NOT NULL CHECK (weekday BETWEEN 1 AND 7),
          servings INTEGER NOT NULL CHECK (servings BETWEEN 1 AND 99),
          display_order INTEGER NOT NULL CHECK (display_order >= 0)
        );
        CREATE INDEX planned_dish_plan_id ON planned_dish(plan_id);
        CREATE INDEX planned_dish_recipe_id ON planned_dish(recipe_id);

        CREATE TABLE seasoning (
          id TEXT NOT NULL PRIMARY KEY CHECK (length(id) = 36),
          seasoning_name TEXT NOT NULL UNIQUE CHECK (length(seasoning_name) > 0 AND seasoning_name = trim(seasoning_name, ' ' || char(12288))),
          source_type TEXT NOT NULL CHECK (source_type IN ('initial', 'user'))
        );

        CREATE TABLE shopping_list_week (
          week_key TEXT NOT NULL PRIMARY KEY CHECK (week_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'),
          needs_recalculation INTEGER NOT NULL DEFAULT 0 CHECK (needs_recalculation IN (0, 1))
        );
        CREATE TABLE shopping_list_item (
          week_key TEXT NOT NULL REFERENCES shopping_list_week(week_key) ON DELETE RESTRICT,
          item_key TEXT NOT NULL CHECK (length(item_key) > 0),
          aggregation_name TEXT NOT NULL CHECK (length(aggregation_name) > 0 AND aggregation_name = trim(aggregation_name, ' ' || char(12288))),
          quantity_type TEXT NOT NULL CHECK (quantity_type IN ('numeric', 'text')),
          numeric_quantity TEXT,
          unit TEXT,
          text_quantity TEXT,
          PRIMARY KEY (week_key, item_key),
          CHECK (
            (quantity_type = 'numeric'
              AND numeric_quantity IS NOT NULL AND length(numeric_quantity) > 0
              AND unit IS NOT NULL AND length(unit) > 0 AND unit = trim(unit, ' ' || char(12288))
              AND text_quantity IS NULL)
            OR
            (quantity_type = 'text'
              AND text_quantity IS NOT NULL AND length(text_quantity) > 0 AND text_quantity = trim(text_quantity, ' ' || char(12288))
              AND numeric_quantity IS NULL AND unit IS NULL)
          )
        );
        CREATE TABLE shopping_list_item_state (
          week_key TEXT NOT NULL,
          item_key TEXT NOT NULL,
          manually_removed INTEGER NOT NULL DEFAULT 0 CHECK (manually_removed IN (0, 1)),
          purchased INTEGER NOT NULL DEFAULT 0 CHECK (purchased IN (0, 1)),
          PRIMARY KEY (week_key, item_key),
          FOREIGN KEY (week_key, item_key) REFERENCES shopping_list_item(week_key, item_key) ON DELETE RESTRICT
        );

        CREATE TABLE meta (
          key TEXT NOT NULL PRIMARY KEY,
          value INTEGER NOT NULL
        );
        """

    // データベースを開き、使える状態にして返す（technical-design 4.6「構成の版」）。
    // 開く前にファイルの有無を確かめ、新しいファイルを作る処理と、既存のファイルを開く処理を分ける。
    // 既存のファイルは作成を許さずに開くため、誤って新しいファイルとして作り直さない。
    // 失敗した場合は、接続を閉じてからエラーにする（使える状態とはみなさない）。
    // seedInitialData が true のときは、新しいデータベースの初期化と同じトランザクションで初期の調味料を入れる（data-design 7章）。
    // 初期化は新しいファイルのときだけ行うため、初期データを2回入れることはない
    static func openDatabase(path: String, seedInitialData: Bool = false) throws -> SQLiteConnection {
        if FileManager.default.fileExists(atPath: path) {
            let connection = try SQLiteConnection.open(path: path, create: false)
            do {
                try prepareExisting(connection, seedInitialData: seedInitialData)
            } catch {
                _ = connection.close()
                throw error
            }
            return connection
        }
        // ファイルがない：新しく作って初期化する。表が既にあれば CREATE TABLE が失敗するため、既存のデータを作り直すことはない
        let connection = try SQLiteConnection.open(path: path, create: true)
        do {
            try initialize(connection, statements: initialStatements(seedInitialData: seedInitialData))
        } catch {
            _ = connection.close()
            throw error
        }
        return connection
    }

    // 既存のファイルの構成の版と表の有無を読み、使える状態にする。
    // user_version が0で表が1つもない場合は、初期化の途中で失敗した空のファイルとみなし、初期化をやり直す（データがないため）。
    // それ以外の想定外の状態では、作り直さずにエラーにする（technical-design 4.6、D-002）。
    static func prepareExisting(_ connection: SQLiteConnection, seedInitialData: Bool = false) throws {
        if try userVersion(connection) == 0, try existingTables(connection).isEmpty {
            try initialize(connection, statements: initialStatements(seedInitialData: seedInitialData))
            return
        }
        try verifyExisting(connection)
    }

    // 既存のファイルの構成を確かめるだけで、表の作成や初期化はしない（technical-design 4.6 ⑥の4）。
    // 構成が正しくなければエラーにする。user_version が0で表がない空のファイルもエラーにする
    static func verifyExisting(_ connection: SQLiteConnection) throws {
        let version = try userVersion(connection)
        let tables = try existingTables(connection)
        switch version {
        case 0:
            throw tables.isEmpty ? DatabaseSchemaError.notInitialized : DatabaseSchemaError.tablesWithoutVersion(tables: tables)
        case currentVersion:
            let missing = tableNames.filter { !tables.contains($0) }
            guard missing.isEmpty else { throw DatabaseSchemaError.missingTables(tables: missing) }
        default:
            // 負の値も想定外の状態として扱う
            throw DatabaseSchemaError.newerVersion(version)
        }
    }

    // 1つのトランザクションの中で、表を作り、revision を0にし、user_version を1にする。
    // statements は、テストで初期化の途中の失敗を起こすために差し替えられる（通常は既定値を使う）
    static func initialize(_ connection: SQLiteConnection, statements: [String] = [version1SQL]) throws {
        try connection.execute("BEGIN IMMEDIATE")
        do {
            for statement in statements {
                try connection.execute(statement)
            }
            try connection.execute("INSERT INTO meta (key, value) VALUES ('revision', 0)")
            try connection.execute("PRAGMA user_version = \(currentVersion)")
            try connection.execute("COMMIT")
        } catch {
            // ROLLBACK 自体の失敗の扱いは保存処理の段階で決める。ここでは元のエラーを返し、
            // openDatabase がこの接続を閉じて、使える状態とはみなさない
            if let handle = connection.handle, sqlite3_get_autocommit(handle) == 0 {
                try? connection.execute("ROLLBACK")
            }
            throw error
        }
    }

    // ファイルが、初期化されていない空のデータベース（user_version が0で、アプリの表が1つもない）かどうか。
    // 起動の失敗が初回の作成の失敗かを判定するためだけに使う。読み取り専用で開き、設定も書き込みもしない。
    // 開けない、読めない、データベースでないなど、確かめられない場合は false（既存のデータがあるものとして扱う）
    static func isUninitializedFile(path: String) -> Bool {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else { return false }
        func integer(_ sql: String) -> Int32? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return sqlite3_column_int(statement, 0)
        }
        guard integer("PRAGMA user_version") == 0,
              integer("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'") == 0 else {
            return false
        }
        return true
    }

    // 初期の調味料（data-design 7章）。sourceType は initial
    static let initialSeasonings = ["塩", "砂糖", "こしょう", "しょうゆ", "みりん"]

    static func initialStatements(seedInitialData: Bool) -> [String] {
        guard seedInitialData else { return [version1SQL] }
        let values = initialSeasonings.map { "('\(UUID().uuidString)', '\($0)', 'initial')" }.joined(separator: ", ")
        return [version1SQL, "INSERT INTO seasoning (id, seasoning_name, source_type) VALUES \(values)"]
    }

    static func userVersion(_ connection: SQLiteConnection) throws -> Int {
        let text = try connection.readPragma("user_version")
        guard let value = Int(text) else {
            throw SQLiteConnectionError.statementFailed(code: SQLITE_MISMATCH, message: "user_version を読めない: \(text)")
        }
        return value
    }

    // アプリの表（sqlite_ で始まる内部の表を除く）の名前
    static func existingTables(_ connection: SQLiteConnection) throws -> [String] {
        try connection.queryStrings("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")
    }
}
