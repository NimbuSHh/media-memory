import AppKit
import SwiftUI

/// Use the batch's group order, never the filtered or score-sorted card position.
/// Group numbers remain the readable identifier when many hues become similar.
enum CullingGroupAppearance {
    static func color(for index: Int, scheme: ColorScheme, forText: Bool = false) -> Color {
        let hues = [0.46, 0.75, 0.10, 0.96, 0.56, 0.27, 0.045, 0.86, 0.37, 0.65]
        let slot = max(0, index)
        let hue = (hues[slot % hues.count] + Double(slot / hues.count) * 0.61803398875)
            .truncatingRemainder(dividingBy: 1)
        return Color(hue: hue, saturation: scheme == .dark ? (forText ? 0.37 : 0.53) : 0.76,
                     brightness: scheme == .dark ? (forText ? 0.98 : 0.90) : (forText ? 0.47 : 0.64))
    }

    static func label(for index: Int) -> String { String(format: "第 %02d 组", index + 1) }
}

struct CullingGroupMarker: View {
    let index: Int?
    let memberCount: Int
    var selected: Bool? = nil
    var openGroup: (() -> Void)? = nil
    var toggleSelection: (() -> Void)? = nil
    var partiallySelected = false
    @Environment(\.colorScheme) private var scheme

    private var tint: Color {
        index.map { CullingGroupAppearance.color(for: $0, scheme: scheme) } ?? .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(index == nil ? Color.clear : tint).frame(height: 3)
            HStack(spacing: 7) {
                if let openGroup {
                    Button(action: openGroup) { label }.buttonStyle(.plain)
                        .help("打开这组照片；组色不表示星级或是否选用。")
                } else { label }
                Spacer(minLength: 3)
                if let selected {
                    if let toggleSelection {
                        Button(action: toggleSelection) {
                            Image(systemName: selected ? "checkmark.circle.fill" : partiallySelected ? "minus.circle.fill" : "circle")
                                .font(.system(size: 14, weight: .semibold))
                        }.buttonStyle(.plain)
                            .foregroundStyle(selected || partiallySelected ? Color.accentColor : .secondary)
                            .accessibilityLabel("\(selected ? "取消勾选" : "勾选")\(index.map(CullingGroupAppearance.label) ?? "本组")的全部 \(memberCount) 张")
                            .help("勾选整组 \(memberCount) 张，用于合并分组或其他批量操作。")
                    } else {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.35))
                        .help(selected ? "已勾选，用于批量操作" : "点击卡片勾选，⌘点击多选")
                        .accessibilityHidden(true)
                    }
                }
            }.font(.caption.weight(.semibold)).lineLimit(1)
                .frame(height: 30).padding(.horizontal, 10)
        }
        .background(tint.opacity(index == nil ? 0 : (scheme == .dark ? 0.12 : 0.08)))
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(systemName: index == nil ? "square" : "square.stack.fill")
            Text(index.map(CullingGroupAppearance.label) ?? "独立素材").monospacedDigit()
            if index != nil {
                Text("· \(memberCount) 张").fontWeight(.regular).monospacedDigit()
            }
        }.foregroundStyle(index.map { CullingGroupAppearance.color(for: $0, scheme: scheme, forText: true) } ?? .secondary)
    }
}

struct CullingGroupCardChrome: ViewModifier {
    let index: Int?
    var selected = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let tint = index.map { CullingGroupAppearance.color(for: $0, scheme: scheme) }
        content
            .background {
                Color(nsColor: .controlBackgroundColor)
                    .overlay(tint?.opacity(scheme == .dark ? 0.10 : 0.055) ?? .clear)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(tint?.opacity(contrast == .increased ? 1 : 0.62)
                                  ?? Color.primary.opacity(0.12), lineWidth: tint == nil ? 1 : 1.5)
                    .allowsHitTesting(false)
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 13)
                        .strokeBorder(Color.accentColor, lineWidth: 2.5).padding(-3)
                        .allowsHitTesting(false)
                }
            }
    }
}
