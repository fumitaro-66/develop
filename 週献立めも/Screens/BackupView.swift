//
//  BackupView.swift
//  週献立めも
//
//  S-06 バックアップ・復元（screen-design §7）
//  バックアップ：JSONを作り、iOSのファイル操作のUIでユーザーが保存先を選ぶ。失敗してもアプリのデータは変えず、再試行できる。
//  復元：iOSのファイル選択のUIでJSONを選び、検証の結果を表示し、置き換えの確認のあとに一括で置き換える。
//  不正なファイル、対応していない版、整合性の誤り、復元中の再計算・保存の失敗、キャンセルでは、現行データを変えない。
//

import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct BackupView: View {
    let model: AppModel

    @State private var exportFile: BackupFile?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var pendingRestore: BackupDocument?
    @State private var isWorking = false
    @State private var message: Message?

    private struct Message: Equatable {
        let title: String
        let body: String
        let isError: Bool
    }

    var body: some View {
        List {
            Section {
                Button("バックアップを作成") { prepareExport() }
                    .disabled(isWorking)
            } header: {
                Text("バックアップ")
            } footer: {
                Text("レシピ、献立、調味料辞書、買い物リストの購入済み・削除の状態を、1つのJSONファイルに書き出します。保存先は次の画面で選びます。")
            }

            Section {
                Button("バックアップから復元", role: .destructive) { showsImporter = true }
                    .disabled(isWorking)
            } header: {
                Text("復元")
            } footer: {
                Text("選んだバックアップの内容で、今のデータをすべて置き換えます。置き換える前に確認します。")
            }

            if isWorking {
                Section {
                    HStack {
                        ProgressView()
                        Text("処理中…")
                    }
                }
            }

            if let message {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(message.title, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.headline)
                            .foregroundStyle(message.isError ? .red : .green)
                        Text(message.body)
                            .font(.footnote)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("バックアップ・復元")
        .fileExporter(isPresented: $showsExporter, document: exportFile, contentType: .json, defaultFilename: Self.defaultFilename()) { result in
            switch result {
            case .success:
                message = Message(title: "バックアップを保存しました", body: "保存したファイルは、アプリを削除しても消えない場所に保管してください。", isError: false)
            case let .failure(error):
                if (error as? CocoaError)?.code == .userCancelled { return }
                message = Message(title: "バックアップを保存できませんでした",
                                  body: "アプリのデータは変更されていません。「バックアップを作成」からもう一度お試しください。", isError: true)
            }
            exportFile = nil
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.json]) { result in
            switch result {
            case let .success(url): validate(url)
            case let .failure(error):
                if (error as? CocoaError)?.code == .userCancelled { return }
                message = Message(title: "ファイルを開けませんでした", body: "現在のデータは変更されていません。", isError: true)
            }
        }
        .confirmationDialog("今のデータを置き換えて復元しますか？",
                            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                            titleVisibility: .visible, presenting: pendingRestore) { document in
            Button("置き換えて復元する", role: .destructive) { Task { await restore(document) } }
            Button("キャンセル", role: .cancel) {
                message = Message(title: "復元を取りやめました", body: "現在のデータは変更されていません。", isError: false)
            }
        } message: { document in
            Text(Self.summary(of: document))
        }
    }

    // MARK: - バックアップ

    private func prepareExport() {
        message = nil
        do {
            exportFile = BackupFile(data: try model.makeBackupData())
            showsExporter = true
        } catch BackupExportError.invalidShoppingListQuantity {
            message = Message(title: "バックアップを作成できませんでした",
                              body: "保存されている買い物リストに正しくない数量があります。買い物リストを作り直してから、もう一度お試しください。", isError: true)
        } catch let BackupExportError.invalidIngredientAmount(recipeName) {
            message = Message(title: "バックアップを作成できませんでした",
                              body: "レシピ「\(recipeName)」の材料に正しくない数量があります。レシピを開いて数量を直してから、もう一度お試しください。", isError: true)
        } catch {
            message = Message(title: "バックアップを作成できませんでした", body: "アプリのデータは変更されていません。もう一度お試しください。", isError: true)
        }
    }

    static func defaultFilename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "週献立めも-バックアップ-\(formatter.string(from: now)).json"
    }

    // MARK: - 復元

    // 選んだファイルを読み、検証する。検証に通ったときだけ置き換えの確認を出す
    private func validate(_ url: URL) {
        message = nil
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            pendingRestore = try BackupCodec.decodeAndValidate(data)
        } catch let error as BackupValidationError {
            message = Message(title: "このファイルからは復元できません", body: Self.explanation(for: error) + "\n現在のデータは変更されていません。", isError: true)
        } catch {
            message = Message(title: "ファイルを読み込めませんでした", body: "現在のデータは変更されていません。", isError: true)
        }
    }

    private func restore(_ document: BackupDocument) async {
        isWorking = true
        let result = await model.restore(document)
        isWorking = false
        switch result {
        case let .restored(unmatched):
            message = Message(title: "復元しました",
                              body: unmatched == 0 ? "バックアップの内容に置き換えました。"
                                  : "バックアップの内容に置き換えました。買い物リストの購入済み・削除の状態のうち \(unmatched) 件は、項目や数量が一致しなかったため復元できませんでした。",
                              isError: false)
        case .calculationFailed:
            message = Message(title: "復元できませんでした", body: "バックアップの内容から買い物リストを作れませんでした。現在のデータは変更されていません。", isError: true)
        case .notSaved(.unknown):
            message = Message(title: "復元できたかどうか確認できません", body: SaveMessages.failure(for: .unknown) ?? "", isError: true)
        case .notSaved:
            message = Message(title: "復元できませんでした", body: "保存できませんでした。現在のデータは変更されていません。もう一度お試しください。", isError: true)
        }
    }

    static func explanation(for error: BackupValidationError) -> String {
        switch error {
        case .notBackupFile: return "週献立めものバックアップの形式ではありません。"
        case let .unsupportedVersion(version): return "このアプリが対応していないバックアップの版です（版：\(version)）。"
        case let .invalidValue(field): return "ファイルの内容に正しくない値があります（\(field)）。"
        case let .duplicateID(field): return "ファイルの中で同じIDや名前が重複しています（\(field)）。"
        case let .brokenReference(field): return "ファイルの中のデータの関連付けが正しくありません（\(field)）。"
        }
    }

    static func summary(of document: BackupDocument) -> String {
        let date = ISO8601DateFormatter().date(from: document.exportedAt).map {
            $0.formatted(Date.FormatStyle(date: .long, time: .shortened).locale(Locale(identifier: "ja_JP")))
        } ?? document.exportedAt
        return "作成日時：\(date)\nレシピ \(document.recipes.count)件、献立のある週 \(document.weeklyPlans.count)週、料理 \(document.plannedDishes.count)件、調味料 \(document.seasoningDictionary.count)件\n今のデータは、すべてこの内容に置き換わります。"
    }
}

// 書き出すJSONファイル
struct BackupFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
