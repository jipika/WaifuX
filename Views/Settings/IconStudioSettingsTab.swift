import AppKit
import SwiftUI

// MARK: - 设置页：图标工坊 & macOSicons API 配置

struct IconStudioSettingsTab: View {
    @Environment(\.themeColors) private var colors
    @State private var keys: [String] = []
    @State private var newAPIKeyInput: String = ""
    @State private var isTestingKey = false
    @State private var testStatusMessage: String?
    @State private var testStatusIsSuccess = true

    @State private var quotaSnapshot = IconAPIQuotaSnapshot(configuredKeyCount: 0, usedThisMonth: 0, monthlyLimitTotal: 0)
    @State private var monthlyLimitPerKey: Int = 50
    @State private var autoFetchOnSelect: Bool = true
    @State private var autoRefreshDock: Bool = false
    @State private var checkUpdatesOnOpen: Bool = true
    @State private var scanFolders: [String] = []
    @State private var cacheStats: (entryCount: Int, bytes: Int64) = (0, 0)
    @State private var appliedBackupCount: Int = 0

    var body: some View {
        MacSettingsForm {
            apiKeysSection
            quotaSection
            behaviorSection
            foldersAndCacheSection
        }
        .onAppear {
            reloadState()
        }
    }

    private var apiKeysSection: some View {
        MacSettingsSection(header: t("settings.iconStudio.apiSection")) {
            HStack(spacing: 10) {
                SecureField(t("settings.iconStudio.apiKeyPlaceholder"), text: $newAPIKeyInput)
                    .font(.system(size: 12))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(colors.inputBackground)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(colors.borderDefault, lineWidth: 0.5)
                            )
                    )
                    .foregroundStyle(colors.textPrimary.opacity(0.92))

                Button {
                    testCurrentInputKey()
                } label: {
                    if isTestingKey {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(t("settings.iconStudio.testKey"))
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.textPrimary.opacity(0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(colors.controlFill))
                .disabled(newAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTestingKey)

                Button {
                    addNewAPIKey()
                } label: {
                    Text(t("settings.iconStudio.addKey"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(IconStudioAccentForeground(tint: .accentColor))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .disabled(newAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Link(destination: URL(string: "https://macosicons.com/zh/developers")!) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color.accentColor.opacity(0.85))
                }
                .help(t("settings.iconStudio.getKeyHelp"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if let testStatusMessage {
                Text(testStatusMessage)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(testStatusIsSuccess ? Color(hex: "30D158") : Color(hex: "FF453A"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            if !keys.isEmpty {
                Divider().background(colors.divider).padding(.leading, 16)
                ForEach(Array(keys.enumerated()), id: \.element) { idx, key in
                    HStack {
                        Image(systemName: "key.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: "30D158"))
                        Text(IconStudioKeychainStore.maskedKey(key))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(colors.textPrimary.opacity(0.88))
                        Spacer()
                        Button {
                            removeKey(key)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)

                    if idx < keys.count - 1 {
                        Divider().background(colors.divider).padding(.leading, 16)
                    }
                }
            }

            Divider().background(colors.divider).padding(.leading, 16)

            Text(t("settings.iconStudio.apiDescription"))
                .font(.system(size: 11))
                .foregroundStyle(colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
    }

    private var quotaSection: some View {
        MacSettingsSection(header: t("settings.iconStudio.quotaSection")) {
            MacSettingsRow(
                title: t("settings.iconStudio.monthlyUsage"),
                subtitle: String(format: t("settings.iconStudio.monthlyUsageDesc"), quotaSnapshot.usedThisMonth, quotaSnapshot.monthlyLimitTotal, quotaSnapshot.configuredKeyCount),
                showDivider: true
            ) {
                Button(t("settings.iconStudio.resetQuota")) {
                    IconStudioAPIQuotaTracker.shared.resetUsage()
                    reloadState()
                    notifyConfigurationChanged()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            }

            MacSettingsRow(
                title: t("settings.iconStudio.perKeyLimit"),
                subtitle: t("settings.iconStudio.perKeyLimitDesc"),
                showDivider: false
            ) {
                Picker("", selection: Binding(
                    get: { monthlyLimitPerKey },
                    set: { newVal in
                        monthlyLimitPerKey = newVal
                        IconStudioAPIQuotaTracker.shared.perKeyMonthlyLimit = newVal
                        reloadState()
                        notifyConfigurationChanged()
                    }
                )) {
                    Text("50 (Free)").tag(50)
                    Text("1000 (Pro)").tag(1000)
                    Text("5000").tag(5000)
                }
                .labelsHidden()
                .frame(width: 120)
            }
        }
    }

    private var behaviorSection: some View {
        MacSettingsSection(header: t("settings.iconStudio.behaviorSection")) {
            MacSettingsRow(
                title: t("settings.iconStudio.autoFetch"),
                subtitle: t("settings.iconStudio.autoFetchDesc"),
                showDivider: true
            ) {
                MacToggle(isOn: Binding(
                    get: { autoFetchOnSelect },
                    set: {
                        autoFetchOnSelect = $0
                        WaifuXPreferences.shared.set($0, forKey: IconStudioViewModel.autoFetchPrefKey)
                    }
                ))
            }

            MacSettingsRow(
                title: t("settings.iconStudio.autoRefreshDock"),
                subtitle: t("settings.iconStudio.autoRefreshDockDesc"),
                showDivider: true
            ) {
                MacToggle(isOn: Binding(
                    get: { autoRefreshDock },
                    set: {
                        autoRefreshDock = $0
                        WaifuXPreferences.shared.set($0, forKey: IconStudioViewModel.autoRefreshDockPrefKey)
                    }
                ))
            }

            MacSettingsRow(
                title: t("settings.iconStudio.checkUpdates"),
                subtitle: t("settings.iconStudio.checkUpdatesDesc"),
                showDivider: false
            ) {
                MacToggle(isOn: Binding(
                    get: { checkUpdatesOnOpen },
                    set: {
                        checkUpdatesOnOpen = $0
                        WaifuXPreferences.shared.set($0, forKey: IconStudioViewModel.checkUpdatesPrefKey)
                    }
                ))
            }
        }
    }

    private var foldersAndCacheSection: some View {
        MacSettingsSection(header: t("settings.iconStudio.storageSection")) {
            MacSettingsRow(
                title: t("settings.iconStudio.customFolders"),
                subtitle: t("settings.iconStudio.customFoldersDesc"),
                showDivider: !scanFolders.isEmpty
            ) {
                Button(t("settings.iconStudio.addScanFolder")) {
                    chooseScanFolder()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            }

            ForEach(scanFolders, id: \.self) { folder in
                HStack {
                    Text(folder)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        IconStudioAppDiscoveryService.shared.removeCustomScanFolder(folder)
                        reloadState()
                        notifyConfigurationChanged(rescanApps: true)
                    } label: {
                        Image(systemName: "minus.circle")
                            .foregroundStyle(colors.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            Divider().background(colors.divider).padding(.leading, 16)

            MacSettingsRow(
                title: t("settings.iconStudio.searchCache"),
                subtitle: String(format: t("settings.iconStudio.searchCacheDesc"), cacheStats.entryCount, formattedBytes(cacheStats.bytes)),
                showDivider: true
            ) {
                Button(t("settings.iconStudio.clearCache")) {
                    MacOSIconsAPIService.shared.clearSearchCache()
                    reloadState()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(hex: "FF9F0A"))
                .buttonStyle(.plain)
            }

            MacSettingsRow(
                title: t("settings.iconStudio.appliedBackups"),
                subtitle: String(format: t("settings.iconStudio.appliedBackupsDesc"), appliedBackupCount),
                showDivider: false
            ) {
                Button(t("settings.iconStudio.clearBackups")) {
                    IconStudioPersistenceStore.shared.clearAppliedCache()
                    reloadState()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(hex: "FF453A"))
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 状态加载与动作

    private func reloadState() {
        keys = IconStudioKeychainStore.shared.loadKeys()
        quotaSnapshot = IconStudioAPIQuotaTracker.shared.snapshot(keys: keys)
        monthlyLimitPerKey = IconStudioAPIQuotaTracker.shared.perKeyMonthlyLimit
        let defaults = WaifuXPreferences.shared
        autoFetchOnSelect = defaults.object(forKey: IconStudioViewModel.autoFetchPrefKey) as? Bool ?? true
        autoRefreshDock = defaults.object(forKey: IconStudioViewModel.autoRefreshDockPrefKey) as? Bool ?? false
        checkUpdatesOnOpen = defaults.object(forKey: IconStudioViewModel.checkUpdatesPrefKey) as? Bool ?? true
        scanFolders = IconStudioAppDiscoveryService.shared.customScanFolders()
        cacheStats = MacOSIconsAPIService.shared.searchCacheStats()
        appliedBackupCount = IconStudioPersistenceStore.shared.allAppliedRecords().count
    }

    private func addNewAPIKey() {
        do {
            try IconStudioKeychainStore.shared.addKey(newAPIKeyInput)
            newAPIKeyInput = ""
            testStatusIsSuccess = true
            testStatusMessage = t("settings.iconStudio.keySaved")
            reloadState()
            notifyConfigurationChanged()
        } catch {
            testStatusIsSuccess = false
            testStatusMessage = error.localizedDescription
        }
    }

    private func removeKey(_ key: String) {
        try? IconStudioKeychainStore.shared.removeKey(key)
        reloadState()
        notifyConfigurationChanged()
    }

    private func testCurrentInputKey() {
        let candidate = newAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        isTestingKey = true
        testStatusMessage = nil

        Task {
            do {
                let hits = try await MacOSIconsAPIService.shared.testAPIKey(candidate)
                await MainActor.run {
                    isTestingKey = false
                    testStatusIsSuccess = true
                    testStatusMessage = String(format: t("settings.iconStudio.testSuccess"), hits)
                }
            } catch {
                await MainActor.run {
                    isTestingKey = false
                    testStatusIsSuccess = false
                    testStatusMessage = error.localizedDescription
                }
            }
        }
    }

    private func chooseScanFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        IconStudioAppDiscoveryService.shared.addCustomScanFolder(url.path)
        reloadState()
        notifyConfigurationChanged(rescanApps: true)
    }

    private func notifyConfigurationChanged(rescanApps: Bool = false) {
        NotificationCenter.default.post(
            name: .iconStudioConfigurationDidChange,
            object: nil,
            userInfo: rescanApps ? ["rescanApps": true] : nil
        )
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
