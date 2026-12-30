//
//  AppModel.swift
//  週献立めも
//
//  起動の種類と起動の処理（technical-design 4.6「データベースのファイルの場所と起動」の「起動の処理」、「画面の状態」）
//  保存先を選ぶ → フォルダの準備 → Database を開く → 読み込みの入り口で全データを読む → 並べ替え、の順に起動する。
//  保存の操作は AppModel+Saving.swift にまとめる。
//

import Foundation
import Observation

// 起動の種類。Release のビルドでは、起動の引数と環境変数によらず常に normal
enum LaunchMode: Equatable {
    case normal          // 通常の起動
    case uiTest          // UIテスト用の起動（DEBUG のビルドで、UIテスト用の起動の引数がある）
    case unitTestHost    // 単体テストのための起動（起動の処理を始めない）

    // 環境変数 XCTestConfigurationFilePath による判定は、Apple が保証する公開の仕様ではない（2026-11-01 時点の実装上の判断）。
    // 環境変数が渡されなければ normal になる
    static func decide(arguments: [String], environment: [String: String]) -> LaunchMode {
        #if DEBUG
        if arguments.contains(DatabaseLocation.uiTestArgument) { return .uiTest }
        if environment["XCTestConfigurationFilePath"] != nil { return .unitTestHost }
        #endif
        return .normal
    }

    static var current: LaunchMode {
        decide(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
    }
}

// 起動に失敗した段階
enum LaunchStage: Equatable {
    case location   // 保存先を選ぶ
    case folder     // フォルダの準備
    case open       // Database を開く
    case read       // 読み込みの入り口でレシピを読む
}

// 起動の失敗。detail は開発時の追跡用で、画面には出さない（画面の文は stage から決める）
struct LaunchFailure: Equatable {
    let stage: LaunchStage
    let detail: String
    // 初回の作成の失敗（2026-12-31 ユーザー承認）：保存されたデータがまだない状態で、フォルダの作成または
    // データベースの作成・初期化に失敗した。全画面のエラーではなく、ポップアップで再試行を案内する
    var isInitialCreation = false
}

@Observable @MainActor
final class AppModel {
    enum State: Equatable {
        case launching
        case failed(LaunchFailure)
        case loaded
    }

    private(set) var state: State = .launching
    // state が loaded のときだけ意味を持つ
    private(set) var recipes: [RecipeRecord] = []
    // 保存先の全データ。起動時の読み込みと、保存のあとの読み直しの結果からだけ作り直す（state が loaded のときだけ意味を持つ）
    private(set) var data = AppData()
    // 書き込みを止めている理由（technical-design 4.6 ⑦）。止めていなければ nil
    var writeStopReason: WriteStopReason?
    // 直前の再計算が失敗したか（画面の表示用。再計算が必要な状態そのものは needs_recalculation として保存されている）
    var lastRecalculationFailed = false
    // 表示中の週（S-01・S-04）。起動時は現在の週（requirements 3.2）。画面の一時的な状態で、保存しない
    var selectedWeekKey = WeekCalendar.weekKey(containing: Date())
    // 起動に成功したときだけ持つ。失敗したときは途中まで開いたものも手放す
    @ObservationIgnored private(set) var database: Database?

    // 起動の種類。プロセスの起動時に一度だけ決めた値で、変わらない。画面はこれだけを見て、起動の引数や環境変数を直接読まない
    let launchMode: LaunchMode
    @ObservationIgnored private let chooseLocation: () throws -> DatabaseLocation.Choice
    @ObservationIgnored private let openDatabase: (String) throws -> Database
    // 選んだ保存先。再試行で使い直す（保存先を選べなかった場合だけ、再試行でもう一度選ぶ）
    @ObservationIgnored private var choice: DatabaseLocation.Choice?
    @ObservationIgnored private var hasStartedLaunch = false

    // chooseLocation・openDatabase はテスト専用の差し替えの口。既定値は本物の処理で、通常の動作では差し替えない
    init(mode: LaunchMode,
         chooseLocation: @escaping () throws -> DatabaseLocation.Choice = DatabaseLocation.current,
         openDatabase: @escaping (String) throws -> Database = { try Database(path: $0, seedInitialData: true) }) {
        self.launchMode = mode
        self.chooseLocation = chooseLocation
        self.openDatabase = openDatabase
    }

    // 最初の1回だけ起動の処理を行う。2回目以降は何もしない。
    // 単体テストのための起動では、保存先を選ぶことも、フォルダの作成も、Database を開くことも行わない（state は launching のまま）
    func launch() async {
        guard !hasStartedLaunch else { return }
        hasStartedLaunch = true
        guard launchMode != .unitTestHost else { return }
        await run()
    }

    // 起動の失敗のときだけ行う。すぐに launching にして、二重に実行しない
    func retry() async {
        guard case .failed = state else { return }
        state = .launching
        await run()
    }

    // レシピ名の昇順、同じ名前は ID の昇順（Swift の文字列の比較。五十音の順は保証しない）
    nonisolated static func sorted(_ recipes: [RecipeRecord]) -> [RecipeRecord] {
        recipes.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    // 読み込んだデータから画面の状態を作り直す
    func apply(_ loaded: AppData) {
        data = loaded
        recipes = Self.sorted(loaded.recipes)
    }

    private func run() async {
        database = nil
        recipes = []
        data = AppData()
        let choice: DatabaseLocation.Choice
        do {
            choice = try self.choice ?? chooseLocation()
            self.choice = choice
        } catch {
            return fail(.location, error)
        }
        // 起動の前にデータベースのファイルがなかったか（保存されたデータがまだない）
        let fileExisted = FileManager.default.fileExists(atPath: choice.file.path)
        do {
            try FileManager.default.createDirectory(at: choice.directory, withIntermediateDirectories: true)
        } catch {
            return fail(.folder, error, initialCreation: !fileExisted)
        }
        let opened: Database
        do {
            opened = try openDatabase(choice.file.path)
        } catch {
            // ファイルがなかった場合と、前回の作成の途中で失敗して空のまま残ったファイルの場合は、初回の作成の失敗とする。
            // 開けない・壊れているなど、空かどうかを確かめられないファイルは、既存のデータの失敗として扱う
            let initial = !fileExisted || DatabaseSchema.isUninitializedFile(path: choice.file.path)
            return fail(.open, error, initialCreation: initial)
        }
        do {
            let loaded = try await opened.read(AppDataStore.load)
            database = opened
            apply(loaded)
            state = .loaded
        } catch {
            fail(.read, error)
        }
    }

    private func fail(_ stage: LaunchStage, _ error: Error, initialCreation: Bool = false) {
        database = nil
        recipes = []
        data = AppData()
        state = .failed(LaunchFailure(stage: stage, detail: String(describing: error), isInitialCreation: initialCreation))
    }
}
