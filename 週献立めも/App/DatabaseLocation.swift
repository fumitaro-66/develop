//
//  DatabaseLocation.swift
//  週献立めも
//
//  保存先の場所を選ぶ処理と、UIテスト用の古いフォルダの片付け（technical-design 4.6「データベースのファイルの場所と起動」）
//  第3段階a：起動の引数と、引数で渡された基準の場所だけを使って保存先を決める。フォルダは作らない（起動の流れの「フォルダの準備」で作る）。
//

import Foundation

// 保存先の場所を選べなかった理由。どれも起動の失敗として扱う
enum DatabaseLocationError: Error, Equatable {
    case baseFolderNotDirectory(path: String)   // 基準のフォルダがシンボリックリンク、またはフォルダでない（何も削除しない）
    case inspectionFailed(path: String)         // 一覧を取れない、または項目の種類を判定できない（何も削除しない）
    case removalFailed(path: String)            // 削除に失敗した（残りは削除せず、新しい保存先は返さない）
}

enum DatabaseLocation {
    static let uiTestArgument = "-WeeklyMenuUITestDatabase"
    static let folderName = "WeeklyMenu"
    static let uiTestFolderName = "WeeklyMenuUITest"
    static let runFolderPrefix = "run-"
    static let fileName = "weekly-menu.sqlite"

    struct Choice: Equatable {
        let directory: URL
        let file: URL
        let isUITest: Bool
    }

    // 起動の引数の要素が UIテスト用の引数と完全に一致する場合だけ（DEBUG のビルドに限る）、一時ディレクトリの中の新しいフォルダを選ぶ。
    // それ以外は Application Support の中のアプリ専用のフォルダを選び、削除の処理を呼ばない。
    // remove はテスト専用の差し替えの口。既定値は本物の削除で、通常の動作では差し替えない
    static func choose(arguments: [String], applicationSupport: URL, temporary: URL,
                       remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) throws -> Choice {
        #if DEBUG
        if arguments.contains(uiTestArgument) {
            return try chooseForUITest(temporary: temporary, remove: remove)
        }
        #endif
        return choice(directory: applicationSupport.appendingPathComponent(folderName, isDirectory: true), isUITest: false)
    }

    // 本物の場所を渡す薄い関数。起動の引数と、Application Support の場所（作らずに取得する）と、アプリの一時ディレクトリを choose に渡すだけ
    static func current() throws -> Choice {
        let applicationSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: false)
        return try choose(arguments: ProcessInfo.processInfo.arguments, applicationSupport: applicationSupport,
                          temporary: FileManager.default.temporaryDirectory)
    }

    // 名前が「run-」と UUID().uuidString の形式の UUID を合わせたものと完全に一致するか（小文字の UUID などは一致しない）
    static func isRunFolderName(_ name: String) -> Bool {
        guard name.hasPrefix(runFolderPrefix),
              let uuid = UUID(uuidString: String(name.dropFirst(runFolderPrefix.count))) else { return false }
        return runFolderPrefix + uuid.uuidString == name
    }

    private static func choice(directory: URL, isUITest: Bool) -> Choice {
        Choice(directory: directory, file: directory.appendingPathComponent(fileName, isDirectory: false), isUITest: isUITest)
    }

    #if DEBUG
    // 基準のフォルダの直下の、前回までの run- フォルダを片付けてから、新しい保存先を返す。
    // 先にすべての項目を判定し、判定に失敗した場合は何も削除しない。削除に1つでも失敗した場合は、そこでやめる
    private static func chooseForUITest(temporary: URL, remove: (URL) throws -> Void) throws -> Choice {
        let base = temporary.appendingPathComponent(uiTestFolderName, isDirectory: true)
        if try baseFolderExists(base) {
            for target in try removalTargets(in: base) {
                do {
                    try remove(target)
                } catch {
                    throw DatabaseLocationError.removalFailed(path: target.path)
                }
            }
        }
        let run = base.appendingPathComponent(runFolderPrefix + UUID().uuidString, isDirectory: true)
        return choice(directory: run, isUITest: true)
    }

    // 基準のフォルダがあれば true、なければ false。シンボリックリンク（リンク先はたどらない）やフォルダでないものはエラー
    private static func baseFolderExists(_ base: URL) throws -> Bool {
        let type: FileAttributeType
        do {
            type = try itemType(at: base)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        } catch {
            throw DatabaseLocationError.inspectionFailed(path: base.path)
        }
        guard type == .typeDirectory else { throw DatabaseLocationError.baseFolderNotDirectory(path: base.path) }
        return true
    }

    // 基準のフォルダの直下だけを見て、削除の対象を名前の順に返す（下の階層はたどらない）
    private static func removalTargets(in base: URL) throws -> [URL] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: base.path)
        } catch {
            throw DatabaseLocationError.inspectionFailed(path: base.path)
        }
        var targets: [URL] = []
        for name in names.sorted() where isRunFolderName(name) {
            let item = base.appendingPathComponent(name, isDirectory: true)
            guard item.deletingLastPathComponent().standardizedFileURL.path == base.standardizedFileURL.path else { continue }
            let type: FileAttributeType
            do {
                type = try itemType(at: item)
            } catch {
                throw DatabaseLocationError.inspectionFailed(path: item.path)
            }
            // シンボリックリンク（.typeSymbolicLink）とファイルは対象にしない
            if type == .typeDirectory { targets.append(item) }
        }
        return targets
    }

    // 項目そのものの種類を返す。attributesOfItem はシンボリックリンクをたどらず、リンクそのものの属性を返す
    private static func itemType(at url: URL) throws -> FileAttributeType {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let type = attributes[.type] as? FileAttributeType else {
            throw DatabaseLocationError.inspectionFailed(path: url.path)
        }
        return type
    }
    #endif
}
