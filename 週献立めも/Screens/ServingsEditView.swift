//
//  ServingsEditView.swift
//  週献立めも
//
//  献立の料理の人数の変更（screen-design §2「人数変更は1〜99の整数のみ許可する」）
//  全角数字は半角にして受け付け、先頭の0を受け付ける（data-design 3.1「人数の入力」）。
//

import SwiftUI

@MainActor
struct ServingsEditView: View {
    let model: AppModel
    let dish: PlannedDishRecord
    let recipeName: String
    @Environment(\.dismiss) private var dismiss

    @State private var input: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(model: AppModel, dish: PlannedDishRecord, recipeName: String) {
        self.model = model
        self.dish = dish
        self.recipeName = recipeName
        _input = State(initialValue: String(dish.servings))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("人数")
                        TextField("例：2", text: $input)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                        Text("人分")
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text(recipeName)
                } footer: {
                    Text("1〜99の整数で入力してください。")
                }
            }
            .navigationTitle("人数の変更")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }.disabled(isSaving)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isSaving)
    }

    private func save() async {
        isSaving = true
        let result = await model.changeServings(dishID: dish.id, input: input)
        isSaving = false
        switch result {
        case .invalidInput:
            errorMessage = "人数は1〜99の整数で入力してください。"
        case let .saved(status):
            if let message = SaveMessages.failure(for: status) {
                errorMessage = message
            } else {
                dismiss()
            }
        }
    }
}
