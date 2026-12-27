import AppKit
import SwiftUI

struct GzipView: View {
    @ObservedObject private var scale = UIScale.shared
    @ObservedObject var controller: GzipController

    var body: some View {
        VStack(alignment: .leading, spacing: S(10)) {
            Text("WSS 解析").font(.ui(16, .semibold))
            Text("粘贴 Whistle 导出的 WSS 消息 Hex，解压并查看内容。全部在本机处理，无需连接手机。")
                .font(.ui(11)).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: S(8)) { actions; Spacer(); formatPicker }
                VStack(alignment: .leading, spacing: S(8)) {
                    HStack(spacing: S(8)) { actions }
                    formatPicker
                }
            }
            .buttonStyle(UIButtonStyle())
            HStack(spacing: S(8)) {
                Menu {
                    if controller.history.isEmpty { Text("暂无记录") }
                    ForEach(controller.history) { item in
                        Button(historyTitle(item)) { controller.restoreHistory(item.id) }
                    }
                } label: {
                    Label(controller.isHistoryLoading ? "正在加载记录…" : "最近记录（\(controller.history.count)/5）", systemImage: "clock.arrow.circlepath")
                }
                .disabled(controller.isHistoryLoading || controller.history.isEmpty)
                Button("清空历史") { controller.clearHistory() }
                    .disabled(!controller.canClearHistory)
                Spacer(minLength: 0)
                Text("仅保存在本机").font(.ui(10)).foregroundStyle(.secondary)
            }
            .font(.ui(12)).buttonStyle(UIButtonStyle())
            HSplitView {
                VStack(alignment: .leading, spacing: S(8)) {
                    Text("十六进制输入").font(.ui(12, .semibold)).frame(height: S(26))
                    TextEditor(text: $controller.input)
                        .font(.system(size: S(13), design: .monospaced))
                        .disableAutocorrection(true)
                        .padding(S(6))
                        .background(Color(nsColor: .textBackgroundColor))
                        .overlay(alignment: .topLeading) {
                            if controller.input.isEmpty {
                                Text("1F 8B 08 …\n\n也可整段粘贴含地址和 ASCII 列的 Whistle HexView。")
                                    .font(.system(size: S(12), design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .padding(S(10)).allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel("WSS 十六进制输入")
                        .clipShape(RoundedRectangle(cornerRadius: S(6)))
                        .overlay(RoundedRectangle(cornerRadius: S(6)).strokeBorder(Color.secondary.opacity(0.3)))
                }
                .padding(.trailing, S(8)).frame(minWidth: S(200), maxWidth: .infinity)
                VStack(alignment: .leading, spacing: S(8)) {
                    HStack(spacing: S(8)) {
                        Text("解析结果").font(.ui(12, .semibold))
                        Spacer(minLength: 0)
                        Picker("显示方式", selection: $controller.showFormatted) {
                            Text("格式化").tag(true)
                            Text("原文").tag(false)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        .frame(width: S(140)).disabled(controller.result?.formattedText == nil)
                    }
                    .frame(height: S(26))
                    GzipResultTextView(text: controller.displayedText, factor: scale.factor)
                        .overlay(alignment: .topLeading) {
                            if controller.result == nil {
                                Text(controller.isBusy ? "正在解析…" : "解析结果会显示在这里")
                                    .font(.ui(12)).foregroundStyle(.tertiary)
                                    .padding(S(10)).allowsHitTesting(false)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: S(6)))
                        .overlay(RoundedRectangle(cornerRadius: S(6)).strokeBorder(Color.secondary.opacity(0.3)))
                }
                .padding(.leading, S(8)).frame(minWidth: S(200), maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)
            diagnostics
            Text("输入上限 8 MiB · 解压上限 16 MiB · 本机保留最近 5 次成功解析。依赖前序压缩上下文的消息无法单独解码。")
                .font(.ui(10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(S(16))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { controller.loadHistoryIfNeeded() }
        .disabled(controller.isTerminating)
    }

    @ViewBuilder private var actions: some View {
        Button("读取剪贴板") { controller.readClipboard() }
        if controller.isBusy {
            Button("取消") { controller.cancel() }
            ProgressView().controlSize(.small)
        } else {
            Button("解析") { controller.parse() }.disabled(controller.input.isEmpty)
        }
        Button("清空") { controller.clear() }
        Button("复制结果") { controller.copyResult() }.disabled(controller.result == nil)
    }

    private func historyTitle(_ item: WSSHistoryItem) -> String {
        let integrity: String
        switch item.integrity {
        case .complete: integrity = "完整 GZIP"
        case .incomplete: integrity = "未结束 GZIP"
        case .uncompressed: integrity = "JSON"
        }
        return "\(item.date.formatted(date: .numeric, time: .standard)) · \(integrity) · \(item.preview.isEmpty ? "空内容" : item.preview)"
    }

    private var formatPicker: some View {
        Picker("输入格式", selection: $controller.format) {
            ForEach(GzipInputFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .font(.ui(12)).frame(width: S(170))
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: S(4)) {
            if let result = controller.result {
                Text("\(result.source.rawValue) · 提取 \(result.inputBytes) 字节 · 输出 \(result.outputBytes) 字节" +
                     (result.gzipOffset.map { " · GZIP 偏移 \($0)" } ?? ""))
                    .foregroundStyle(.secondary)
                Text(controller.integrityLabel)
                    .foregroundStyle(result.integrity == .incomplete ? Color.orange : Color.secondary)
                ForEach(result.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            if let message = controller.historyMessage {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("重试读取历史") { controller.retryHistoryLoad() }
                    .disabled(controller.isHistoryLoading)
            }
            if let error = controller.lastError {
                Label(error, systemImage: "xmark.circle").foregroundStyle(.red)
            } else if let status = controller.status {
                Text(status).foregroundStyle(.secondary)
            }
        }
        .font(.ui(11)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}

/// Plain read-only NSTextView keeps native selection and copy without allowing edits.
private struct GzipResultTextView: NSViewRepresentable {
    let text: String
    let factor: CGFloat
    final class Coordinator { var text: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.textColor = .textColor
            view.backgroundColor = .textBackgroundColor
            view.isHorizontallyResizable = true
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.containerSize = view.maxSize
            view.setAccessibilityLabel("WSS 解析结果")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.font?.pointSize != 13 * factor {
            view.font = .monospacedSystemFont(ofSize: 13 * factor, weight: .regular)
            view.textContainerInset = NSSize(width: 8 * factor, height: 8 * factor)
        }
        guard context.coordinator.text != text else { return }
        context.coordinator.text = text
        view.string = text
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.scrollToBeginningOfDocument(nil)
    }
}
