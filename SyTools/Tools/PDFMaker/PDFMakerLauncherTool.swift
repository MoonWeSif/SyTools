import AppKit
import SwiftUI

/// 启动器里的「Markdown 转 PDF」和「图片转 PDF」。剪贴板里正好有合适的内容时，第一行就是「把剪贴板里的……转成 PDF」。
struct PDFMakerLauncherTool: LauncherTool {
    let id = "pdfMaker"
    let name = "转 PDF"
    var icon: LauncherItem.Icon { .symbol("doc.richtext", .orange) }
    let markdown: MarkdownEditorController
    let images: ImagePDFController
    /// 剪贴板里有什么（只看类型，不读内容）。
    var clipboard: () -> ClipboardContent.Kind = ClipboardContent.Kind.current

    private static let markdownWords = ["Markdown 转 PDF", "Markdown 编辑", "md", "markdown", "粘贴", "zhantie", "文字转 PDF", "pdf"]
    private static let imageWords = ["图片转 PDF", "图片合成 PDF", "tp", "tupian", "粘贴", "zhantie", "截图转 PDF", "image to pdf", "pdf"]
    private static let markdownKeys = markdownWords.map(TextKeys.init)
    private static let imageKeys = imageWords.map(TextKeys.init)

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        let tokens = FuzzyMatcher.tokens(of: query)
        guard !tokens.isEmpty else { return [] }
        let lower = query.lowercased().trimmingCharacters(in: .whitespaces)
        func score(_ keys: [TextKeys], _ words: [String]) -> Double? {
            var total = 0.0
            for token in tokens {
                guard let best = keys.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return nil }
                total += best
            }
            // 正好输入了关键词（「md」「tp」）：排在应用前面，和格式转换一样。
            return words.contains { $0.lowercased() == lower } ? 180 : total / Double(tokens.count)
        }
        let content = clipboard()
        var items: [LauncherItem] = []
        if let score = score(Self.markdownKeys, Self.markdownWords) {
            if content == .text {
                items.append(LauncherItem(id: "pdfMaker:markdown:paste", title: "把剪贴板里的文字转成 PDF", subtitle: "在 Markdown 编辑里打开，改好再导出", icon: icon,
                                          score: score + 1, perform: { [markdown] in markdown.showWithClipboard() }, primaryHint: "打开"))
            }
            items.append(LauncherItem(id: "pdfMaker:markdown", title: "Markdown 转 PDF", subtitle: "边写边看 PDF；接着改上次的草稿", icon: icon,
                                      score: score, perform: { [markdown] in markdown.show() }, primaryHint: "打开"))
        }
        if let score = score(Self.imageKeys, Self.imageWords) {
            let imageIcon = LauncherItem.Icon.symbol("photo.on.rectangle.angled", .orange)
            if content == .image {
                items.append(LauncherItem(id: "pdfMaker:images:paste", title: "把剪贴板里的图片转成 PDF", subtitle: "在图片转 PDF 里打开，可以接着粘贴、排序", icon: imageIcon,
                                          score: score + 1, perform: { [images] in images.showWithClipboard() }, primaryHint: "打开"))
            }
            items.append(LauncherItem(id: "pdfMaker:images", title: "图片转 PDF", subtitle: "粘贴、排序、裁剪，合成一个 PDF", icon: imageIcon,
                                      score: score - 0.5, perform: { [images] in images.show() }, primaryHint: "打开"))
        }
        return items.isEmpty ? [] : [LauncherSection(id: "pdfMaker", title: name, items: items.sorted { $0.score > $1.score })]
    }
}
