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

struct DeleteScreenshotButton: View {
    let url: URL?
    let remove: (URL) throws -> Void
    @State private var pending: URL?
    @State private var failure: String?

    var body: some View {
        Button { pending = url } label: { Label("删除", systemImage: "trash") }
            .disabled(url == nil)
            .alert("删除这张截图？", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), presenting: pending) { target in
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
