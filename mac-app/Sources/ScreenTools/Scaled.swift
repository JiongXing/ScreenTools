import SwiftUI

/// 界面放大倍数。字体、图标、间距、控件都按它逐个放大（不是整体位图缩放），所以保持矢量清晰。
final class UIScale: ObservableObject {
    static let shared = UIScale()
    static let range = 100...200
    static let step = 10
    private static let key = "uiScalePercent"
    private let defaults: UserDefaults
    @Published private(set) var percent: Int
    var factor: CGFloat { CGFloat(percent) / 100 }
    var minimumContentSize: CGSize { CGSize(width: 640 * factor, height: 440 * factor) }

    static let sidebarWidth: CGFloat = 196
    static let captureSpacing: CGFloat = 12

    // 主窗口各工具共用同一档位尺寸。宽度容纳设备栏、预览、间距和一排操作按钮，
    // 高度容纳工具切换、预览及其上下边距、状态栏。
    var preferredMainSize: CGSize {
        // 150% 时 JPEG、PNG 两个按钮合计约 390 pt，预留少量字体和取整余量。
        let captureButtons: CGFloat = 278
        let width: CGFloat = Self.sidebarWidth + 170 + 3 * Self.captureSpacing + captureButtons
        let height: CGFloat = 48 + 340 + 32 + 40
        return CGSize(width: (width * factor).rounded(), height: (height * factor).rounded())
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.integer(forKey: Self.key)
        percent = Self.range.contains(saved) && saved.isMultiple(of: Self.step) ? saved : 150
    }

    func setPercent(_ next: Int) {
        guard Self.range.contains(next), next.isMultiple(of: Self.step), next != percent else { return }
        percent = next
        defaults.set(next, forKey: Self.key)
    }
}

/// 把基础尺寸（pt）按倍数放大
func S(_ value: CGFloat) -> CGFloat { value * UIScale.shared.factor }

extension Font {
    /// 基础字号 × 放大倍数
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: S(size), weight: weight)
    }
}

/// 放大后的按钮；`prominent` 为主按钮（强调色填充）。
struct UIButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration, prominent: prominent)
    }

    private struct StyledLabel: View {
        @ObservedObject private var scale = UIScale.shared
        let configuration: ButtonStyle.Configuration
        let prominent: Bool
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(.ui(13))
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .padding(.horizontal, S(12))
                .padding(.vertical, S(6))
                .background(
                    RoundedRectangle(cornerRadius: S(8))
                        .fill(prominent ? Color.accentColor : Color.secondary.opacity(0.18))
                )
                .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
        }
    }
}

/// 放大后的复选框
struct UICheckToggleStyle: ToggleStyle {
    @ObservedObject private var scale = UIScale.shared
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: S(6)) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.ui(15))
                    .foregroundStyle(configuration.isOn ? Color.accentColor : Color.secondary)
                configuration.label
            }
        }
        .buttonStyle(.plain)
    }
}

/// 放大后的滑块
struct UISlider: View {
    @ObservedObject private var scale = UIScale.shared
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var onCommit: (Double) -> Void = { _ in }

    var body: some View {
        GeometryReader { geo in
            let knob = S(18)
            let span = max(1, geo.size.width - knob)
            let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25)).frame(height: S(4))
                Capsule().fill(Color.accentColor).frame(width: span * fraction + knob / 2, height: S(4))
                Circle().fill(Color.white).overlay(Circle().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 0.5))
                    .frame(width: knob, height: knob)
                    .offset(x: span * fraction)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let f = min(1, max(0, (drag.location.x - knob / 2) / span))
                let raw = range.lowerBound + f * (range.upperBound - range.lowerBound)
                value = min(range.upperBound, max(range.lowerBound, (raw / step).rounded() * step))
            }.onEnded { _ in
                onCommit(value)
            })
        }
        .frame(height: S(24))
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: { newValue in
                value = newValue
                onCommit(newValue)
            }), in: range, step: step)
        }
    }
}
