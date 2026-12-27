import SwiftUI

struct LibraryItemRenameSheet: View {
    var title: String = t("library.rename.title")
    let itemID: String
    let currentLocalFilePath: String?
    let initialName: String
    let onSubmit: @MainActor (String, Bool) async throws -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var renameLocalFile = true
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @FocusState private var isTextFieldFocused: Bool

    init(
        title: String = t("library.rename.title"),
        itemID: String,
        currentLocalFilePath: String?,
        initialName: String,
        onSubmit: @escaping @MainActor (String, Bool) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.title = title
        self.itemID = itemID
        self.currentLocalFilePath = currentLocalFilePath
        self.initialName = initialName
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _name = State(initialValue: initialName)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var managedLocalPath: String? {
        guard let rawPath = currentLocalFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              LibraryItemRenameService.isManagedLocalPath(rawPath) else {
            return nil
        }
        return rawPath
    }

    private var canRenameLocalFile: Bool {
        managedLocalPath != nil
    }

    private var localNamePreview: String? {
        guard renameLocalFile,
              let path = managedLocalPath,
              !trimmedName.isEmpty else {
            return nil
        }
        return LibraryItemRenameService.previewLocalName(
            newTitle: trimmedName,
            itemID: itemID,
            currentLocalFilePath: path
        )
    }

    var body: some View {
        GlassSheetShell(title: title, width: 420, contentPadding: 28) {
            VStack(alignment: .leading, spacing: 16) {
                TextField(t("library.rename.placeholder"), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($isTextFieldFocused)
                    .disabled(isSubmitting)
                    .onSubmit {
                        submit()
                    }
                    .onAppear {
                        isTextFieldFocused = true
                    }

                if canRenameLocalFile {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(t("library.rename.alsoRenameLocal"), isOn: $renameLocalFile)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.white.opacity(0.88))
                            .disabled(isSubmitting)

                        if let preview = localNamePreview {
                            Text("\(t("library.rename.localPreview")): \(preview)")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.58))
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .padding(.leading, 20)
                        }
                    }
                } else {
                    Text(t("library.rename.titleOnlyHint"))
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.58))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.42))
                            .padding(.top, 1)

                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(red: 1.0, green: 0.74, blue: 0.74))
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.red.opacity(0.16))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.red.opacity(0.36), lineWidth: 1)
                            )
                    )
                }

                HStack(spacing: 12) {
                    Spacer()

                    Button(t("cancel"), action: onCancel)
                        .buttonStyle(.borderless)
                        .disabled(isSubmitting)
                        .keyboardShortcut(.cancelAction)

                    Button {
                        submit()
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                                .frame(minWidth: 44)
                        } else {
                            Text(t("rename"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSubmitting || trimmedName.isEmpty)
                }
                .padding(.top, 4)
            }
        }
    }

    private func submit() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty, !isSubmitting else { return }
        errorMessage = nil
        isSubmitting = true
        let shouldRenameLocal = canRenameLocalFile && renameLocalFile

        Task { @MainActor in
            do {
                try await onSubmit(trimmed, shouldRenameLocal)
                isSubmitting = false
            } catch {
                isSubmitting = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
