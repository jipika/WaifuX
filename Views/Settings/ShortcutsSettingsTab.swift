import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Settings category for customizing global wallpaper shortcuts and HUD behavior.
struct ShortcutsSettingsTab: View {
    @ObservedObject private var store = GlobalShortcutSettingsStore.shared
    @Environment(\.themeColors) private var colors

    @State private var recordingAction: GlobalShortcutAction?
    @State private var liveModifiers: NSEvent.ModifierFlags = []
    @State private var feedbackMessage: String?
    @State private var feedbackClearTask: Task<Void, Never>?
    @State private var keyMonitor: Any?
    @State private var resignObserver: Any?
    @State private var recorderSessionID = UUID().uuidString
    @State private var isPreviewHovered = false
    @State private var isClearAllHovered = false

    var body: some View {
        MacSettingsForm {
            behaviorSection
            wallpaperControlsSection
        }
        .onAppear {
            store.reloadFromPreferences()
        }
        .onDisappear {
            stopRecording()
            feedbackClearTask?.cancel()
            feedbackClearTask = nil
        }
    }

    private var behaviorSection: some View {
        MacSettingsSection(header: t("shortcuts.section.behavior")) {
            MacSettingsRow(
                title: t("shortcuts.enableGlobal"),
                subtitle: t("shortcuts.enableGlobalDesc"),
                showDivider: true
            ) {
                MacToggle(
                    isOn: Binding(
                        get: { store.config.isEnabled },
                        set: { store.setEnabled($0) }
                    )
                )
            }

            MacSettingsRow(
                title: t("shortcuts.showHUD"),
                subtitle: t("shortcuts.showHUDDesc"),
                showDivider: false
            ) {
                HStack(spacing: 14) {
                    Button {
                        GlobalShortcutManager.shared.previewHUD()
                    } label: {
                        Text(t("shortcuts.previewHUD"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(
                                colors.textPrimary.opacity(
                                    store.config.showHUD
                                        ? (isPreviewHovered ? 0.92 : 0.60)
                                        : 0.28
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.config.showHUD)
                    .onHover { isPreviewHovered = $0 }

                    MacToggle(
                        isOn: Binding(
                            get: { store.config.showHUD },
                            set: { store.setShowHUD($0) }
                        )
                    )
                }
            }
        }
    }

    private var wallpaperControlsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(t("shortcuts.section.wallpaperControls"))
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(colors.textSecondary)

                Spacer()

                if store.config.hasAnyBinding {
                    Button {
                        stopRecording()
                        store.clearAllBindings()
                        clearFeedback()
                    } label: {
                        Text(t("shortcuts.clearAll"))
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(isClearAllHovered ? colors.textPrimary : colors.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .onHover { isClearAllHovered = $0 }
                }
            }
            .padding(.bottom, 10)
            .padding(.horizontal, 2)

            MacSettingsSection(header: nil) {
                ForEach(Array(GlobalShortcutAction.allCases.enumerated()), id: \.element.id) { index, action in
                    let isRecording = recordingAction == action
                    let combo = store.config.combo(for: action)

                    MacSettingsRow(
                        title: t(action.titleKey),
                        subtitle: t(action.subtitleKey),
                        showDivider: index < GlobalShortcutAction.allCases.count - 1
                    ) {
                        ShortcutRecorderField(
                            combo: combo,
                            isRecording: isRecording,
                            isDisabled: !store.config.isEnabled,
                            liveModifiers: isRecording ? liveModifiers : [],
                            onToggleRecording: {
                                toggleRecording(for: action)
                            },
                            onClear: {
                                if isRecording {
                                    stopRecording()
                                }
                                store.setCombo(nil, for: action)
                                clearFeedback()
                            }
                        )
                    }
                    .opacity(store.config.isEnabled ? 1.0 : 0.62)
                }
            }

            Group {
                if let feedbackMessage {
                    Text(feedbackMessage)
                        .foregroundStyle(Color(hex: "FF9F0A"))
                } else {
                    Text(t("shortcuts.recorderHint"))
                        .foregroundStyle(colors.textTertiary)
                }
            }
            .font(.system(size: 11.5, weight: .regular))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            .padding(.horizontal, 4)
        }
    }

    private func toggleRecording(for action: GlobalShortcutAction) {
        if recordingAction == action {
            stopRecording()
            return
        }
        startRecording(for: action)
    }

    private func startRecording(for action: GlobalShortcutAction) {
        removeMonitorsOnly()
        clearFeedback()
        recordingAction = action
        liveModifiers = []
        GlobalShortcutManager.shared.setRecordingSuspended(true, sessionID: recorderSessionID)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            handleRecordedEvent(event)
        }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                stopRecording()
            }
        }
    }

    private func stopRecording() {
        let wasRecording = recordingAction != nil || keyMonitor != nil || resignObserver != nil
        removeMonitorsOnly()
        recordingAction = nil
        liveModifiers = []
        if wasRecording {
            GlobalShortcutManager.shared.setRecordingSuspended(false, sessionID: recorderSessionID)
        }
    }

    private func removeMonitorsOnly() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    private func handleRecordedEvent(_ event: NSEvent) -> NSEvent? {
        guard let action = recordingAction else { return event }

        if event.type == .flagsChanged {
            liveModifiers = event.modifierFlags.intersection([.control, .option, .shift, .command])
            return event
        }

        guard event.type == .keyDown else { return event }

        let keyCode = UInt32(event.keyCode)
        let carbonModifiers = ShortcutKeyCombo.carbonModifiers(from: event.modifierFlags)

        // Bare Escape cancels recording cleanly.
        if keyCode == UInt32(kVK_Escape), carbonModifiers == 0 {
            stopRecording()
            return nil
        }

        // Bare Delete/ForwardDelete clears the current binding.
        if (keyCode == UInt32(kVK_Delete) || keyCode == UInt32(kVK_ForwardDelete)), carbonModifiers == 0 {
            store.setCombo(nil, for: action)
            clearFeedback()
            stopRecording()
            return nil
        }

        // Ignore standalone modifier key presses until a non-modifier key arrives.
        if ShortcutKeyCombo.isModifierOnlyKeyCode(keyCode) {
            return nil
        }

        let combo = ShortcutKeyCombo(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
        guard combo.isValidForGlobalRegistration else {
            showFeedback(t("shortcuts.error.needsModifier"))
            return nil
        }

        if let conflict = store.setCombo(combo, for: action) {
            showFeedback(String(format: t("shortcuts.error.conflict"), t(conflict.titleKey)))
            return nil
        }

        clearFeedback()
        stopRecording()
        return nil
    }

    private func showFeedback(_ message: String) {
        feedbackClearTask?.cancel()
        feedbackMessage = message
        feedbackClearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3500))
            guard !Task.isCancelled else { return }
            feedbackMessage = nil
        }
    }

    private func clearFeedback() {
        feedbackClearTask?.cancel()
        feedbackClearTask = nil
        feedbackMessage = nil
    }
}

private struct ShortcutRecorderField: View {
    private static let accent = Color(hex: "30D158")
    private static let fieldWidth: CGFloat = 148
    private static let fieldHeight: CGFloat = 26

    let combo: ShortcutKeyCombo?
    let isRecording: Bool
    let isDisabled: Bool
    let liveModifiers: NSEvent.ModifierFlags
    let onToggleRecording: () -> Void
    let onClear: () -> Void

    @Environment(\.themeColors) private var colors
    @State private var isHovered = false
    @State private var isClearHovered = false

    private var activeModifierText: String {
        let mask = ShortcutKeyCombo.carbonModifiers(from: liveModifiers)
        return ShortcutKeyCombo.modifierTokens(for: mask).joined(separator: " ")
    }

    private var fillColor: Color {
        if isRecording {
            return Self.accent.opacity(0.10)
        }
        if combo != nil {
            return isHovered ? colors.controlFillHover : colors.inputBackground
        }
        return isHovered ? colors.controlFill : colors.inputBackground.opacity(0.75)
    }

    private var borderColor: Color {
        if isRecording {
            return Self.accent.opacity(0.55)
        }
        if combo != nil {
            return isHovered ? colors.borderStrong : colors.borderDefault
        }
        return isHovered ? colors.borderDefault : colors.borderSubtle
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: onToggleRecording) {
                HStack(spacing: 0) {
                    if isRecording {
                        let mods = activeModifierText
                        if mods.isEmpty {
                            Text(t("shortcuts.recordingPrompt"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(colors.textPrimary.opacity(0.9))
                                .lineLimit(1)
                        } else {
                            Text(mods)
                                .font(.system(size: 12.5, weight: .medium, design: .rounded))
                                .tracking(0.8)
                                .foregroundStyle(colors.textPrimary)
                                .lineLimit(1)
                        }
                    } else if let combo {
                        Text(combo.displayTokens.joined(separator: " "))
                            .font(.system(size: 12.5, weight: .medium, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(colors.textPrimary.opacity(0.92))
                            .lineLimit(1)
                    } else {
                        Text(t("shortcuts.recordPlaceholder"))
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(isHovered ? colors.textSecondary : colors.textTertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, combo != nil && !isRecording ? 24 : 10)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)

            if combo != nil, !isRecording {
                Button(action: onClear) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(
                            colors.textPrimary.opacity(
                                isClearHovered ? 0.90 : (isHovered ? 0.58 : 0.34)
                            )
                        )
                        .frame(width: 24, height: Self.fieldHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(t("shortcuts.clear"))
                .onHover { isClearHovered = $0 }
            }
        }
        .frame(width: Self.fieldWidth, height: Self.fieldHeight)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(fillColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isRecording ? 1 : 0.5)
        )
        .animation(.easeInOut(duration: 0.14), value: isRecording)
        .animation(.easeInOut(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
        .allowsHitTesting(!isDisabled)
    }
}
