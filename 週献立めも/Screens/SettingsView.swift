//
//  SettingsView.swift
//  週献立めも
//
//  S-05 設定（screen-design §6）
//  調味料辞書の一覧・追加・削除、バックアップ・復元への導線、アプリ情報。
//  保存に失敗した場合は、保存先から読み直した旧設定のまま表示する。
//

import SwiftUI

@MainActor
struct SettingsView: View {
    let model: AppModel

    @State private var newName = ""
    @State private var inputError: String?
    @State private var failureMessage: String?
    @State private var isSaving = false

    var body: some View {
        List {
            Section {
                ForEach(model.data.seasonings, id: \.id) { seasoning in
                    Text(seasoning.name)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("削除", role: .destructive) {
                                Task { await delete(seasoning) }
                            }
                        }
                }
                if model.data.seasonings.isEmpty {
                    Text("調味料は登録されていません。").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("調味料名を追加", text: $newName)
                            .submitLabel(.done)
                            .onSubmit { Task { await add() } }
                        Button("追加") { Task { await add() } }
                            .disabled(isSaving)
                    }
                    if let inputError {
                        Label(inputError, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            } header: {
                Text("調味料辞書")
            } footer: {
                Text("材料名が調味料名と完全に一致する材料は、買い物リストに表示しません。「しょうゆ」と「醤油」のように表記が違う場合は、両方を登録してください。")
            }

            Section("データ") {
                NavigationLink("バックアップ・復元") {
                    BackupView(model: model)
                }
            }

            Section("アプリ情報") {
                LabeledContent("アプリ名", value: "週献立めも")
                LabeledContent("バージョン", value: Self.version)
                Text("データはこのiPhoneの中にだけ保存され、外部には送信しません。アプリを削除するとデータも消えるため、必要に応じてバックアップを作成してください。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("設定")
        .alert("保存できませんでした", isPresented: Binding(get: { failureMessage != nil }, set: { if !$0 { failureMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failureMessage ?? "")
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "\(short)（\(build)）"
    }

    private func add() async {
        isSaving = true
        let result = await model.addSeasoning(newName)
        isSaving = false
        switch result {
        case .invalid(.empty):
            inputError = "調味料名を入力してください。"
        case .invalid(.duplicate):
            inputError = "同じ名前の調味料がすでに登録されています。"
        case let .saved(status):
            if let message = SaveMessages.failure(for: status) {
                failureMessage = "設定を保存できませんでした。以前の設定のままです。" + (status == .unknown ? "\n" + message : "")
            } else {
                newName = ""
                inputError = nil
            }
        }
    }

    private func delete(_ seasoning: SeasoningRecord) async {
        let status = await model.deleteSeasoning(id: seasoning.id)
        if status != .committed {
            failureMessage = "設定を保存できませんでした。以前の設定のままです。" + (status == .unknown ? "\n" + (SaveMessages.failure(for: status) ?? "") : "")
        }
    }
}
