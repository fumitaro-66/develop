//
//  D015FileReplaceTests.swift
//  週献立めも
//
//  D-015：保存方式の代替案 F（全データを1つのJSONファイルにして、ファイルごと置き換える）の診断テスト
//  test-design D-015、technical-design 4.1・4.2・4.4
//
//  保存の仕組みはこのテストの中だけで試作する。アプリ本体には組み込まない。
//  方式 (i) replaceItemAt と (ii) .atomic は、仕組みが異なるため別々のテストで評価する。
//  失敗注入（テスト側で指定した地点で意図的にエラーを返す）と、実際のエラー（JSONEncoder やファイル操作そのものの失敗）も別々のテストにする。
//  実際のエラーを起こせなかった場合は、失敗注入で代替せず「未確認」としてスキップする。
//
//  診断テスト。通常のユニットテストの実行ではスキップする。実行するときは環境変数 RUN_D015_DIAGNOSTICS=1 を渡す
//  （xcodebuild では TEST_RUNNER_RUN_D015_DIAGNOSTICS=1 を付けて実行する）。-only-testing で1件ずつ実行する。
//  使うのはシミュレーター内の一時ディレクトリにある使い捨てのファイルだけで、アプリのデータには触れない。
//

import XCTest
import CryptoKit

// MARK: - 試作：ファイル置き換えによる保存（テスト専用）

private struct D015Record: Codable, Equatable {
    var label: String
    var value: String
    var quantity: Double
}

// 保存する全データ
private struct D015Data: Codable, Equatable {
    var records: [D015Record]
}

// 1回の保存に含める変更
private enum D015Change {
    case update(label: String, value: String)
    case delete(label: String)
    case insert(label: String, value: String, quantity: Double)
}

private enum D015Method: String {
    case replaceItemAt = "(i) replaceItemAt"
    case atomic = "(ii) .atomic"
}

// 失敗注入の地点
private enum D015Injection {
    case encode             // JSONへの変換の段階（(i)・(ii)）
    case midWrite           // 一時ファイルへの書き込みの途中（(i) だけ。前半を書いたあと）
    case beforeWrite        // write を呼ぶ前（(ii) だけ）
    case afterWrite         // write が終わったあと（(ii) だけ）
    case beforeReplace      // 置き換えの直前（(i) だけ）
    case stopBeforeReplace  // 一時ファイルを書き終え、置き換える前に止まる（(i) だけ。後始末もしない。D-015-5）
}

private struct D015InjectedError: Error, CustomStringConvertible {
    let stage: String
    var description: String { "失敗注入（\(stage)）" }
}

// 保存の結果。失敗した場合は、どの段階で失敗したか、エラーの内容、失敗注入か実際のエラーか、一時ファイルの扱いを持つ
private struct D015SaveResult {
    var succeeded = false
    var stoppedBeforeReplace = false
    var failedStep: String?
    var error: Error?
    var tempDirectory: URL?
    var tempFileSizeAtFailure: String?
    var cleanupResult: String?

    var injected: Bool { error is D015InjectedError }

    var errorDescription: String {
        guard let error else { return "なし" }
        if let injectedError = error as? D015InjectedError { return injectedError.description }
        let nsError = error as NSError
        var text = "実際のエラー: \(type(of: error)) domain=\(nsError.domain) code=\(nsError.code) \(error)"
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " underlying=\(underlying.domain) code=\(underlying.code)"
        }
        // replaceItemAt の公式ドキュメントにある NSFileOriginalItemLocationKey は SDK のヘッダーで見つからず、キーの文字列を確かめられないため、
        // userInfo のキーをすべて記録する（元のファイルの場所は、別途ハッシュと新たな読み込みで確認する）
        text += " userInfoのキー=\(nsError.userInfo.keys.sorted())"
        return text
    }
}

private final class D015FileStore {
    let url: URL
    let method: D015Method
    private let fileManager = FileManager.default

    init(url: URL, method: D015Method) {
        self.url = url
        self.method = method
    }

    func load() throws -> D015Data {
        try JSONDecoder().decode(D015Data.self, from: Data(contentsOf: url))
    }

    // 全データを保存する。最初のエラーで以後の段階を実行しない。
    // (i) では、失敗したら自分で作った一時ディレクトリを削除する（削除の結果も記録する）。
    // afterTempDirectoryCreated は、(i) で一時ディレクトリを作った直後に呼ぶ（テストで、書き込み先にアクセス制限をかけるため）。
    func save(
        _ data: D015Data, inject: D015Injection? = nil, afterTempDirectoryCreated: (URL) -> Void = { _ in }
    ) -> D015SaveResult {
        var result = D015SaveResult()
        let bytes: Data
        do {
            if inject == .encode { throw D015InjectedError(stage: "JSONへの変換") }
            bytes = try JSONEncoder().encode(data)
        } catch {
            return fail(&result, step: "JSONへの変換", error)
        }
        switch method {
        case .replaceItemAt:
            return saveByReplacing(bytes, result: &result, inject: inject, afterTempDirectoryCreated: afterTempDirectoryCreated)
        case .atomic:
            do {
                if inject == .beforeWrite { throw D015InjectedError(stage: "write を呼ぶ前") }
                try bytes.write(to: url, options: .atomic)
            } catch {
                return fail(&result, step: "書き込み（.atomic）", error)
            }
            if inject == .afterWrite {
                return fail(&result, step: "write の完了後", D015InjectedError(stage: "write の完了後"))
            }
            result.succeeded = true
            return result
        }
    }

    private func saveByReplacing(
        _ bytes: Data, result: inout D015SaveResult, inject: D015Injection?, afterTempDirectoryCreated: (URL) -> Void
    ) -> D015SaveResult {
        let tempDirectory: URL
        do {
            tempDirectory = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        } catch {
            return fail(&result, step: "一時ディレクトリの作成", error)
        }
        result.tempDirectory = tempDirectory
        let tempFile = tempDirectory.appendingPathComponent(url.lastPathComponent)
        afterTempDirectoryCreated(tempDirectory)

        do {
            try writeTemp(bytes, to: tempFile, failMidway: inject == .midWrite)
        } catch {
            result.tempFileSizeAtFailure = fileSize(tempFile)
            removeTempDirectory(tempDirectory, result: &result)
            return fail(&result, step: "一時ファイルへの書き込み", error)
        }
        if inject == .stopBeforeReplace {
            // 中断の再現：置き換えも後始末もせずに終わる
            result.stoppedBeforeReplace = true
            return result
        }
        do {
            if inject == .beforeReplace { throw D015InjectedError(stage: "置き換えの直前") }
            _ = try fileManager.replaceItemAt(url, withItemAt: tempFile)
        } catch {
            result.tempFileSizeAtFailure = fileSize(tempFile)
            removeTempDirectory(tempDirectory, result: &result)
            return fail(&result, step: "置き換え（replaceItemAt）", error)
        }
        // 成功：一時ファイルは移動されているので、空になった一時ディレクトリを削除する
        removeTempDirectory(tempDirectory, result: &result)
        result.succeeded = true
        return result
    }

    // 一時ファイルを前半・後半に分けて書く（書き込みの途中で失敗させるため）
    private func writeTemp(_ bytes: Data, to tempFile: URL, failMidway: Bool) throws {
        try Data().write(to: tempFile)
        let handle = try FileHandle(forWritingTo: tempFile)
        defer { try? handle.close() }
        let half = bytes.count / 2
        try handle.write(contentsOf: bytes.prefix(half))
        if failMidway { throw D015InjectedError(stage: "一時ファイルへの書き込みの途中（\(half)/\(bytes.count)バイト）") }
        try handle.write(contentsOf: bytes.suffix(from: half))
        try handle.synchronize()
    }

    private func removeTempDirectory(_ directory: URL, result: inout D015SaveResult) {
        do {
            try fileManager.removeItem(at: directory)
            result.cleanupResult = "一時ディレクトリを削除した"
        } catch {
            result.cleanupResult = "一時ディレクトリを削除できなかった: \(error)"
        }
    }

    private func fileSize(_ file: URL) -> String {
        guard let size = (try? fileManager.attributesOfItem(atPath: file.path))?[.size] as? Int else { return "ファイルなし" }
        return "\(size)バイト"
    }

    private func fail(_ result: inout D015SaveResult, step: String, _ error: Error) -> D015SaveResult {
        result.failedStep = step
        result.error = error
        return result
    }
}

// テストの中で用意する「画面の状態」（メモリ上のデータの写し）。保存が成功してから入れ替える
private struct D015ScreenState {
    var data: D015Data

    func applying(_ changes: [D015Change]) -> D015ScreenState {
        var records = data.records
        for change in changes {
            switch change {
            case let .update(label, value):
                if let index = records.firstIndex(where: { $0.label == label }) { records[index].value = value }
            case let .delete(label):
                records.removeAll { $0.label == label }
            case let .insert(label, value, quantity):
                records.append(D015Record(label: label, value: value, quantity: quantity))
            }
        }
        return D015ScreenState(data: D015Data(records: records))
    }

    var sorted: [String] { data.records.map { "\($0.label)=\($0.value)" }.sorted() }
}

// MARK: - テスト

final class D015FileReplaceTests: XCTestCase {

    private var storeDirectory: URL!
    private var lines: [String] = []
    // アクセス制限など、テストの終わりに必ず元に戻す処理
    private var restoreActions: [() -> Void] = []

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["RUN_D015_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("D-015の診断テスト（RUN_D015_DIAGNOSTICS=1 のときだけ、1件ずつ実行する）")
        }
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("D015-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        lines = []
        restoreActions = []
    }

    override func tearDown() {
        restoreActions.reversed().forEach { $0() }
        restoreActions = []
        super.tearDown()
    }

    // 使い捨てのファイルはテスト終了後も削除しない（ほかの診断テストと同じ。確認のため残す）。

    private func log(_ line: String) {
        print(line)
        lines.append(line)
    }

    private func attach() {
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // 保存先を新たに読み込む（試作の load とは別に、毎回ファイルを読み直してデコードする）
    private func readStoreFile(_ url: URL) -> [String] {
        do {
            let decoded = try JSONDecoder().decode(D015Data.self, from: Data(contentsOf: url))
            return decoded.records.map { "\($0.label)=\($0.value)" }.sorted()
        } catch {
            return ["読み込みエラー: \(error)"]
        }
    }

    private func fileHash(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "読み込めない" }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "\(digest.prefix(16))…（\(data.count)バイト）"
    }

    private func directoryContents(_ directory: URL) -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        } catch {
            return ["一覧を取得できない: \(error)"]
        }
    }

    // 一時ディレクトリ（temporaryDirectory）以下のすべてのファイル。保存の前後の差で、残った一時ファイルを調べる
    // （.atomic の一時ファイルがこれ以外の場所に作られた場合は、ここでは確認できない）
    private func temporaryFiles() -> Set<String> {
        let root = FileManager.default.temporaryDirectory
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var files = Set<String>()
        for case let file as URL in enumerator where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            files.insert(file.path)
        }
        return files
    }

    private func tempDirectoryState(_ result: D015SaveResult) -> String {
        guard let directory = result.tempDirectory else { return "一時ディレクトリなし" }
        guard FileManager.default.fileExists(atPath: directory.path) else { return "残っていない（\(directory.path)）" }
        return "残っている（\(directory.path)） 中身=\(directoryContents(directory))"
    }

    private func tempDirectoryRemains(_ result: D015SaveResult) -> Bool {
        result.tempDirectory.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    private func logResult(_ result: D015SaveResult) {
        log("(a) 保存の結果: \(result.succeeded ? "成功" : "失敗") 失敗した段階=\(result.failedStep ?? "なし") 種類=\(result.error == nil ? "なし" : result.injected ? "失敗注入" : "実際のエラー")")
        log("(a) エラー: \(result.errorDescription)")
        if let size = result.tempFileSizeAtFailure { log("(b) 失敗した時点の一時ファイル: \(size)") }
        if let cleanup = result.cleanupResult { log("(b) 後始末: \(cleanup)") }
        log("(b) 一時ディレクトリ: \(tempDirectoryState(result))")
    }

    // 初期データ（A、B）を書いた保存先を作る（準備のため、置き換えを使わずに書く）
    private func makeStore(_ file: String, _ method: D015Method) throws -> D015FileStore {
        let url = storeDirectory.appendingPathComponent(file)
        try JSONEncoder().encode(Self.initialData).write(to: url)
        return D015FileStore(url: url, method: method)
    }

    private func setPermissions(_ permissions: Int, _ url: URL) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            log("アクセス権の変更: \(String(permissions, radix: 8)) \(url.path)")
        } catch {
            log("アクセス権を変更できなかった: \(error)")
        }
    }

    private func setImmutable(_ immutable: Bool, _ url: URL) {
        do {
            try FileManager.default.setAttributes([.immutable: immutable], ofItemAtPath: url.path)
            log("変更不可の設定: \(immutable) \(url.lastPathComponent)")
        } catch {
            log("変更不可を設定できなかった: \(error)")
        }
    }

    private static let initialData = D015Data(records: [
        D015Record(label: "A", value: "initial", quantity: 1),
        D015Record(label: "B", value: "initial", quantity: 1),
    ])
    private static let baseChanges: [D015Change] = [
        .update(label: "A", value: "changed"),
        .delete(label: "B"),
        .insert(label: "C", value: "inserted", quantity: 1),
    ]
    private static let initialRecords = ["A=initial", "B=initial"]
    private static let afterRetry = ["A=changed", "C=inserted"]

    // MARK: D-015-1 正常

    private func runNormalSave(_ method: D015Method, file: String) throws {
        log("[D-015-1 F：ファイル置き換え・正常 \(method.rawValue)]")
        let store = try makeStore(file, method)
        log("STORE_PATH: \(store.url.path)")
        var screen = D015ScreenState(data: Self.initialData)
        XCTAssertEqual(readStoreFile(store.url), Self.initialRecords, "検証の前提：初期データ")
        let hashBefore = fileHash(store.url)
        let temporaryBefore = temporaryFiles()

        log("変更: A更新・B削除・C挿入 を反映した全データを1回で保存する")
        let next = screen.applying(Self.baseChanges)
        let result = store.save(next.data)
        logResult(result)
        // 画面の状態は、保存が成功してから入れ替える
        if result.succeeded { screen = next }

        let disk = readStoreFile(store.url)
        let leftovers = temporaryFiles().subtracting(temporaryBefore).sorted()
        log("保存前のハッシュ: \(hashBefore) 保存後のハッシュ: \(fileHash(store.url))")
        log("保存後（新たに読み込み）: \(disk)")
        log("画面の状態: \(screen.sorted)")
        log("保存先のディレクトリ: \(directoryContents(storeDirectory))")
        log("temporaryDirectory 以下で増えたファイル: \(leftovers)")
        attach()

        XCTAssertTrue(result.succeeded, "保存が成功する")
        XCTAssertEqual(disk, Self.afterRetry, "保存先を新たに読み込んだ内容が、保存したデータと一致する")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")
        XCTAssertFalse(tempDirectoryRemains(result), "一時ディレクトリが残らない")
        XCTAssertEqual(directoryContents(storeDirectory), [file], "保存先のディレクトリに一時ファイルが残らない")
        XCTAssertEqual(leftovers, [], "temporaryDirectory 以下に一時ファイルが残らない")
    }

    func testD015_1_NormalSave_ReplaceItemAt() throws {
        try runNormalSave(.replaceItemAt, file: "d015-1i.json")
    }

    func testD015_1_NormalSave_Atomic() throws {
        try runNormalSave(.atomic, file: "d015-1ii.json")
    }

    // MARK: 失敗するケースの共通の手順（D-015-2〜D-015-4）

    // 基本の操作（＋失敗の原因となる変更）を反映した全データを保存し、失敗させる。
    // 「エラーが返ったか」と「保存先が実際に変更前のままか」を分けて記録・判定する。
    // expectReal：実際のエラーを確かめるケース。保存が成功した場合や失敗注入で失敗した場合は「未確認」としてスキップする。
    // expectNoTempLeft：一時ファイルが残らないことを判定する（D-015-2 の仮説）。それ以外のケースは記録だけにする。
    // removeCause：原因を取り除く処理。やり直しの前に呼ぶ。やり直しは基本の操作だけを保存する。
    private func runFailureCase(
        _ title: String, method: D015Method, file: String,
        extraChanges: [D015Change] = [], inject: D015Injection? = nil, expectReal: Bool,
        expectNoTempLeft: Bool = false,
        prepare: (D015FileStore) -> Void = { _ in },
        afterTempDirectoryCreated: @escaping (URL) -> Void = { _ in },
        removeCause: (D015FileStore) -> Void = { _ in }
    ) throws {
        log("[\(title) \(method.rawValue)]")
        let store = try makeStore(file, method)
        log("STORE_PATH: \(store.url.path)")
        var screen = D015ScreenState(data: Self.initialData)
        XCTAssertEqual(readStoreFile(store.url), Self.initialRecords, "検証の前提：初期データ")
        let hashBefore = fileHash(store.url)
        prepare(store)
        let temporaryBefore = temporaryFiles()

        log("変更: A更新・B削除・C挿入\(extraChanges.isEmpty ? "" : "＋\(extraChanges)") を反映した全データを1回で保存する")
        let next = screen.applying(Self.baseChanges + extraChanges)
        let result = store.save(next.data, inject: inject, afterTempDirectoryCreated: afterTempDirectoryCreated)
        logResult(result)
        let leftovers = temporaryFiles().subtracting(temporaryBefore).sorted()
        log("(b) temporaryDirectory 以下で増えたファイル: \(leftovers)")
        log("(b) 保存先のディレクトリ: \(directoryContents(storeDirectory))")

        guard !result.succeeded else {
            removeCause(store)
            log("結果: 保存の失敗を起こせなかったため未確認")
            attach()
            throw XCTSkip("\(title)：保存の失敗を起こせなかったため未確認")
        }
        if expectReal && result.injected {
            XCTFail("実際のエラーのケースで、失敗注入のエラーが返った")
        }

        // 画面の状態は保存が失敗したので入れ替えない。保存先は新たに読み込んで直接確認する
        let hashAfter = fileHash(store.url)
        let disk = readStoreFile(store.url)
        log("(b) 元のファイルのハッシュ: 失敗前 \(hashBefore) 失敗後 \(hashAfter)")
        log("(b) 失敗後の保存先（新たに読み込み）: \(disk)")
        log("(c) 失敗後の画面の状態: \(screen.sorted)")
        XCTAssertEqual(hashAfter, hashBefore, "(2)(3) 元のファイルの内容が変わっていない")
        XCTAssertEqual(disk, Self.initialRecords, "(2)(3) 保存先に変更の一部が残っていない・既存データが維持されている")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")
        if expectNoTempLeft {
            XCTAssertFalse(tempDirectoryRemains(result), "一時ディレクトリが残らない")
            XCTAssertEqual(directoryContents(storeDirectory), [file], "保存先のディレクトリに一時ファイルが残らない")
            XCTAssertEqual(leftovers, [], "temporaryDirectory 以下に一時ファイルが残らない")
        }

        // やり直し：原因を取り除き、基本の操作だけを保存する
        removeCause(store)
        let retryNext = screen.applying(Self.baseChanges)
        let retry = store.save(retryNext.data)
        if retry.succeeded { screen = retryNext }
        let diskAfterRetry = readStoreFile(store.url)
        log("(5) やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorDescription)")
        log("(5) やり直しの一時ディレクトリ: \(tempDirectoryState(retry))")
        log("(5) やり直し後の保存先（新たに読み込み）: \(diskAfterRetry)")
        log("(5) やり直し後の画面の状態: \(screen.sorted)")
        log("(5) やり直し後の保存先のディレクトリ: \(directoryContents(storeDirectory))")
        log("(5) temporaryDirectory 以下で増えたファイル（失敗の前から）: \(temporaryFiles().subtracting(temporaryBefore).sorted())")
        attach()
        XCTAssertTrue(retry.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(diskAfterRetry, Self.afterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, diskAfterRetry, "(5) 画面の状態と保存データが一致する")
        XCTAssertFalse(tempDirectoryRemains(retry), "(5) やり直しの一時ディレクトリが残らない")
        XCTAssertEqual(directoryContents(storeDirectory), [file], "(5) 保存先のディレクトリに一時ファイルが残らない")
    }

    // MARK: D-015-2 JSONへの変換の失敗

    // 事前確認：既定の設定の JSONEncoder で、NaN・無限大を含む値を単独でエンコードする。失敗しなければ「未確認」としてスキップする
    private func precheckEncodingError() throws {
        for (name, value) in [("NaN", Double.nan), ("無限大", Double.infinity)] {
            do {
                let data = try JSONEncoder().encode(D015Record(label: "E", value: "boom", quantity: value))
                log("事前確認: \(name) のエンコードは成功した（\(data.count)バイト）")
            } catch {
                log("事前確認: \(name) のエンコードは失敗した: \(type(of: error)) \(error)")
                continue
            }
            attach()
            throw XCTSkip("D-015-2：\(name) で JSONEncoder のエラーを再現できなかったため未確認")
        }
    }

    private func runRealEncodingError(_ method: D015Method, file: String) throws {
        log("[事前確認：既定の設定の JSONEncoder で NaN・無限大をエンコードする]")
        try precheckEncodingError()
        try runFailureCase(
            "D-015-2 F：JSONへの変換の失敗（実際のシリアライズエラー：NaN）", method: method, file: file,
            extraChanges: [.insert(label: "E", value: "boom", quantity: .nan)], expectReal: true, expectNoTempLeft: true
        )
    }

    func testD015_2_RealEncodingError_ReplaceItemAt() throws {
        try runRealEncodingError(.replaceItemAt, file: "d015-2i-real.json")
    }

    func testD015_2_RealEncodingError_Atomic() throws {
        try runRealEncodingError(.atomic, file: "d015-2ii-real.json")
    }

    func testD015_2_InjectedEncodingError_ReplaceItemAt() throws {
        try runFailureCase(
            "D-015-2 F：JSONへの変換の失敗（失敗注入）", method: .replaceItemAt, file: "d015-2i-inject.json",
            inject: .encode, expectReal: false, expectNoTempLeft: true
        )
    }

    func testD015_2_InjectedEncodingError_Atomic() throws {
        try runFailureCase(
            "D-015-2 F：JSONへの変換の失敗（失敗注入）", method: .atomic, file: "d015-2ii-inject.json",
            inject: .encode, expectReal: false, expectNoTempLeft: true
        )
    }

    // MARK: D-015-3 一時ファイルへの書き込みの失敗

    func testD015_3_InjectedMidWrite_ReplaceItemAt() throws {
        try runFailureCase(
            "D-015-3 F：一時ファイルへの書き込みの途中の失敗（失敗注入）", method: .replaceItemAt, file: "d015-3i-inject.json",
            inject: .midWrite, expectReal: false
        )
    }

    // 実際のファイル操作エラー：一時ディレクトリを作った直後に書き込み禁止（555）にして、一時ファイルを作れなくする
    func testD015_3_RealWriteError_ReplaceItemAt() throws {
        try runFailureCase(
            "D-015-3 F：一時ファイルへの書き込みの失敗（実際のファイル操作エラー：一時ディレクトリを書き込み禁止）",
            method: .replaceItemAt, file: "d015-3i-real.json", expectReal: true,
            afterTempDirectoryCreated: { [unowned self] directory in
                self.setPermissions(0o555, directory)
                self.restoreActions.append { [unowned self] in
                    guard FileManager.default.fileExists(atPath: directory.path) else { return }
                    self.setPermissions(0o755, directory)
                }
            }
        )
    }

    func testD015_3_InjectedBeforeWrite_Atomic() throws {
        try runFailureCase(
            "D-015-3 F：write を呼ぶ前の失敗（失敗注入）", method: .atomic, file: "d015-3ii-before.json",
            inject: .beforeWrite, expectReal: false
        )
    }

    // 実際のファイル操作エラー：保存先のディレクトリを書き込み禁止（555）にする
    func testD015_3_RealWriteError_Atomic() throws {
        let directory = storeDirectory!
        try runFailureCase(
            "D-015-3 F：書き込みの失敗（実際のファイル操作エラー：保存先のディレクトリを書き込み禁止）",
            method: .atomic, file: "d015-3ii-real.json", expectReal: true,
            prepare: { [unowned self] _ in
                self.setPermissions(0o555, directory)
                self.restoreActions.append { [unowned self] in self.setPermissions(0o755, directory) }
            },
            removeCause: { [unowned self] _ in self.setPermissions(0o755, directory) }
        )
    }

    // write が終わったあとにエラーを返す（失敗注入）。ファイルはすでに置き換わっているため、
    // 「元のファイルが変わらない」という仮説は当てはまらない。保存先が全体として新旧どちらかであること、
    // 画面の状態と保存データが一致するかを記録する（一致するかどうかは判定せず、記録だけにする）
    func testD015_3_InjectedAfterWrite_Atomic() throws {
        log("[D-015-3 F：write の完了後の失敗（失敗注入） (ii) .atomic]")
        let store = try makeStore("d015-3ii-after.json", .atomic)
        log("STORE_PATH: \(store.url.path)")
        var screen = D015ScreenState(data: Self.initialData)
        XCTAssertEqual(readStoreFile(store.url), Self.initialRecords, "検証の前提：初期データ")
        let hashBefore = fileHash(store.url)

        let next = screen.applying(Self.baseChanges)
        let result = store.save(next.data, inject: .afterWrite)
        logResult(result)
        let disk = readStoreFile(store.url)
        log("(b) 元のファイルのハッシュ: 失敗前 \(hashBefore) 失敗後 \(fileHash(store.url))")
        log("(b) 失敗後の保存先（新たに読み込み）: \(disk)")
        log("(c) 失敗後の画面の状態: \(screen.sorted)")
        log("(c) 画面の状態と保存データの一致: \(screen.sorted == disk ? "一致" : "不一致")")
        log("(b) 保存先のディレクトリ: \(directoryContents(storeDirectory))")

        XCTAssertFalse(result.succeeded, "失敗注入のエラーが返る")
        XCTAssertTrue(disk == Self.initialRecords || disk == Self.afterRetry, "保存先は変更前か変更後のどちらか全体で、一部だけの状態ではない")

        let retry = store.save(next.data)
        if retry.succeeded { screen = next }
        let diskAfterRetry = readStoreFile(store.url)
        log("(5) やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorDescription)")
        log("(5) やり直し後の保存先（新たに読み込み）: \(diskAfterRetry)")
        log("(5) やり直し後の画面の状態: \(screen.sorted)")
        attach()
        XCTAssertTrue(retry.succeeded, "(5) やり直しの保存が成功する")
        XCTAssertEqual(diskAfterRetry, Self.afterRetry, "(5) 2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, diskAfterRetry, "(5) 画面の状態と保存データが一致する")
    }

    // MARK: D-015-4 置き換えの失敗

    func testD015_4_InjectedBeforeReplace_ReplaceItemAt() throws {
        try runFailureCase(
            "D-015-4 F：置き換えの失敗（失敗注入：置き換えの直前）", method: .replaceItemAt, file: "d015-4i-inject.json",
            inject: .beforeReplace, expectReal: false
        )
    }

    // 実際のファイル操作エラー：元のファイルを変更不可（immutable）にして、置き換えを失敗させる
    private func runRealReplaceError(_ method: D015Method, file: String) throws {
        try runFailureCase(
            "D-015-4 F：置き換えの失敗（実際のファイル操作エラー：元のファイルを変更不可）",
            method: method, file: file, expectReal: true,
            prepare: { [unowned self] store in
                self.setImmutable(true, store.url)
                self.restoreActions.append { [unowned self] in self.setImmutable(false, store.url) }
            },
            removeCause: { [unowned self] store in self.setImmutable(false, store.url) }
        )
    }

    func testD015_4_RealReplaceError_ReplaceItemAt() throws {
        try runRealReplaceError(.replaceItemAt, file: "d015-4i-real.json")
    }

    // (ii) では一時ファイルの作成と置き換えが write の中で行われるため、どの段階で失敗したかはエラーの内容からしか分からない
    func testD015_4_RealReplaceError_Atomic() throws {
        try runRealReplaceError(.atomic, file: "d015-4ii-real.json")
    }

    // MARK: D-015-5 書き込みと置き換えの間の中断（(i) だけ。(ii) は内部の一時ファイルを制御できないため、このテストでは再現しない）

    func testD015_5_StopBeforeReplace_ReplaceItemAt() throws {
        log("[D-015-5 F：書き込みと置き換えの間の中断 (i) replaceItemAt]")
        let store = try makeStore("d015-5i.json", .replaceItemAt)
        log("STORE_PATH: \(store.url.path)")
        let screen = D015ScreenState(data: Self.initialData)
        let hashBefore = fileHash(store.url)

        let result = store.save(screen.applying(Self.baseChanges).data, inject: .stopBeforeReplace)
        logResult(result)
        log("中断の再現: \(result.stoppedBeforeReplace ? "一時ファイルを書き終えて、置き換える前に止まった" : "再現できなかった")")
        guard result.stoppedBeforeReplace, let tempDirectory = result.tempDirectory else {
            attach()
            throw XCTSkip("D-015-5：中断した状態を作れなかったため未確認")
        }
        let tempFile = tempDirectory.appendingPathComponent(store.url.lastPathComponent)
        log("残った一時ファイル: \(tempFile.path) 中身（新たに読み込み）=\(readStoreFile(tempFile))")

        // 次回の読み込み：新しい試作のインスタンスで、保存先だけを読む
        let reloaded = D015FileStore(url: store.url, method: .replaceItemAt)
        let loaded: [String]
        do {
            loaded = try reloaded.load().records.map { "\($0.label)=\($0.value)" }.sorted()
        } catch {
            loaded = ["読み込みエラー: \(error)"]
        }
        log("次回の読み込みの結果: \(loaded)")
        log("元のファイルのハッシュ: 中断前 \(hashBefore) 中断後 \(fileHash(store.url))")
        log("保存先のディレクトリ: \(directoryContents(storeDirectory))")

        XCTAssertEqual(fileHash(store.url), hashBefore, "元のファイルが変わらない")
        XCTAssertEqual(loaded, Self.initialRecords, "次回の読み込みで、残った一時ファイルを正式なデータと取り違えない")
        XCTAssertEqual(screen.sorted, loaded, "画面の状態と読み込んだデータが一致する")
        XCTAssertEqual(directoryContents(storeDirectory), ["d015-5i.json"], "保存先のディレクトリには一時ファイルがない")

        // 後始末の方法：一時ファイルは itemReplacementDirectory が作った専用のディレクトリにあるので、ディレクトリごと削除する
        do {
            try FileManager.default.removeItem(at: tempDirectory)
            log("後始末: 一時ディレクトリごと削除できた")
        } catch {
            log("後始末: 一時ディレクトリを削除できなかった: \(error)")
        }
        attach()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDirectory.path), "後始末のあと、一時ディレクトリが残らない")
    }

    // MARK: D-015-6 壊れたファイルの読み込み

    func testD015_6_CorruptedFile() throws {
        log("[D-015-6 F：壊れたファイルの読み込み]")
        let store = try makeStore("d015-6.json", .replaceItemAt)
        log("STORE_PATH: \(store.url.path)")
        let full = try Data(contentsOf: store.url)
        let truncated = full.prefix(full.count / 2)
        try truncated.write(to: store.url)
        let hashBefore = fileHash(store.url)
        log("元のファイルを途中まで（\(truncated.count)/\(full.count)バイト）にした")

        var loaded: D015Data?
        var loadError: Error?
        do {
            loaded = try store.load()
        } catch {
            loadError = error
        }
        log("読み込みの結果: \(loaded.map { "成功 \($0.records.count)件" } ?? "失敗")")
        log("エラー: \(loadError.map { "\(type(of: $0)) \($0)" } ?? "なし")")
        log("読み込み後のハッシュ: 前 \(hashBefore) 後 \(fileHash(store.url))")
        attach()

        XCTAssertNil(loaded, "壊れたファイルを読み込めたことにしない（空のデータで初期化しない）")
        XCTAssertNotNil(loadError, "読み込みでエラーとして検出される")
        XCTAssertEqual(fileHash(store.url), hashBefore, "読み込みの失敗で、ファイルを上書きしない")
    }

    // MARK: D-015-7 やり直し

    // 同じ保存先で、各段階の失敗（失敗注入）を続けて起こしたあと、原因を取り除いて保存をやり直す
    private func runRetryAfterFailures(_ method: D015Method, file: String, injections: [D015Injection]) throws {
        log("[D-015-7 F：失敗のあとのやり直し \(method.rawValue)]")
        let store = try makeStore(file, method)
        log("STORE_PATH: \(store.url.path)")
        var screen = D015ScreenState(data: Self.initialData)
        let hashBefore = fileHash(store.url)
        let temporaryBefore = temporaryFiles()
        var failures: [D015SaveResult] = []

        let next = screen.applying(Self.baseChanges)
        for injection in injections {
            let result = store.save(next.data, inject: injection)
            log("失敗 \(injection): \(result.succeeded ? "成功してしまった" : "失敗") 段階=\(result.failedStep ?? "なし") 一時ディレクトリ=\(tempDirectoryState(result))")
            XCTAssertFalse(result.succeeded, "\(injection) で失敗する")
            XCTAssertEqual(fileHash(store.url), hashBefore, "\(injection) の失敗後、元のファイルが変わらない")
            failures.append(result)
        }
        XCTAssertEqual(readStoreFile(store.url), Self.initialRecords, "失敗のあと、保存先は変更前のまま")
        XCTAssertEqual(screen.sorted, readStoreFile(store.url), "失敗のあと、画面の状態と保存データが一致する")

        let retry = store.save(next.data)
        if retry.succeeded { screen = next }
        let disk = readStoreFile(store.url)
        let leftovers = temporaryFiles().subtracting(temporaryBefore).sorted()
        log("やり直しの結果: \(retry.succeeded ? "成功" : "失敗") エラー=\(retry.errorDescription)")
        log("やり直し後の保存先（新たに読み込み）: \(disk)")
        log("やり直し後の画面の状態: \(screen.sorted)")
        log("保存先のディレクトリ: \(directoryContents(storeDirectory))")
        log("temporaryDirectory 以下で増えたファイル: \(leftovers)")
        attach()
        XCTAssertTrue(retry.succeeded, "やり直しの保存が成功する")
        XCTAssertEqual(disk, Self.afterRetry, "全データが正しく保存され、2重登録や意図しない変更がない")
        XCTAssertEqual(screen.sorted, disk, "画面の状態と保存データが一致する")
        XCTAssertEqual(failures.filter(tempDirectoryRemains).count, 0, "失敗した保存の一時ディレクトリが残らない")
        XCTAssertFalse(tempDirectoryRemains(retry), "やり直しの一時ディレクトリが残らない")
        XCTAssertEqual(directoryContents(storeDirectory), [file], "保存先のディレクトリに一時ファイルが残らない")
        XCTAssertEqual(leftovers, [], "temporaryDirectory 以下に一時ファイルが残らない")
    }

    func testD015_7_RetryAfterFailures_ReplaceItemAt() throws {
        try runRetryAfterFailures(.replaceItemAt, file: "d015-7i.json", injections: [.encode, .midWrite, .beforeReplace])
    }

    func testD015_7_RetryAfterFailures_Atomic() throws {
        try runRetryAfterFailures(.atomic, file: "d015-7ii.json", injections: [.encode, .beforeWrite])
    }
}
