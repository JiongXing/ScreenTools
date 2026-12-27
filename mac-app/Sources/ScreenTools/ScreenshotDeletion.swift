import SwiftUI

enum ScreenshotDeletion {
    struct InvalidFile: LocalizedError {
        var errorDescription: String? { "原截图已被替换为目录或链接，请在 Finder 中检查。" }
    }

    static func removing(_ url: URL, from history: [URL], trash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) throws -> [URL] {
        guard history.contains(url) else { return history }
        // Finder 已移走的截图只清理记录。路径被目录替换时不能把整个目录移入废纸篓。
        do {
            let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw InvalidFile()
            }
        } catch CocoaError.fileReadNoSuchFile {
            return history.filter { $0 != url }
        }
        try trash(url)
        return history.filter { $0 != url }
    }
}

struct ScreenshotFeedback: ViewModifier {
    @ObservedObject var actions: ScreenshotActions
    let remove: (URL) throws -> Void
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .overlay {
                if let toastID = actions.toastID {
                    Text("已复制图片!")
                        .font(.ui(13, .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, S(12)).padding(.vertical, S(7))
                        .background(.black.opacity(0.8), in: Capsule())
                        .allowsHitTesting(false)
                        .task(id: toastID) {
                            try? await Task.sleep(for: .seconds(1.5))
                            if !Task.isCancelled { actions.toastID = nil }
                        }
                }
            }
            .alert("删除这张截图？", isPresented: Binding(
                get: { actions.pendingDeletion != nil }, set: { if !$0 { actions.pendingDeletion = nil } }
            ), presenting: actions.pendingDeletion) { target in
                Button("移到废纸篓", role: .destructive) {
                    do { try remove(target) }
                    catch { failure = error.localizedDescription }
                }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text("将把这台 Mac 上的「\(target.lastPathComponent)」移到废纸篓，并从最近截图中移除。")
            }
            .alert("删除失败", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("好", role: .cancel) {} } message: { Text(failure ?? "") }
    }
}
