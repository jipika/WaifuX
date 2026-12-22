import SwiftUI

/// Monochrome, hug-content HUD view hosted inside `ShortcutHUDController`'s window-level glass surface.
struct LiquidGlassShortcutHUDView: View {
    let payload: ShortcutHUDPayload
    let triggerCount: Int
    let usesLegacyHairlineBorder: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var hasSubtitle: Bool {
        guard let subtitle = payload.subtitle else { return false }
        return !subtitle.isEmpty
    }

    private var hasBadge: Bool {
        guard let badge = payload.shortcutBadge else { return false }
        return !badge.isEmpty
    }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: payload.symbolName)
                .font(.system(size: 16, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(
                    payload.tone == .neutral
                        ? AnyShapeStyle(.secondary)
                        : AnyShapeStyle(.primary)
                )
                .frame(width: 22, height: 22)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(
                    .bounce.byLayer,
                    options: .nonRepeating,
                    value: reduceMotion ? 0 : triggerCount
                )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(payload.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitle = payload.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            if let badge = payload.shortcutBadge, !badge.isEmpty {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: hasSubtitle ? 18 : 14)

                Text(badge)
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, hasBadge ? 15 : 16)
        .padding(.vertical, hasSubtitle ? 9 : 11)
        .shadow(
            color: colorScheme == .dark ? Color.black.opacity(0.26) : .clear,
            radius: 2.5,
            x: 0,
            y: 0.5
        )
        .overlay {
            if usesLegacyHairlineBorder {
                Capsule(style: .continuous)
                    .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10), lineWidth: 0.5)
            }
        }
    }
}
