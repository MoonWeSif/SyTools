import Foundation

/// 给系统富文本读的网页外壳（Markdown 转 Word、RTF、ODT、纯文本时用）。正文由 MarkdownRenderer 用内置的解析生成；
/// 系统的富文本只认很简单的样式，所以这里用一份老式写法的样式表（转 PDF、网页用的是 markdown-render.css）。
nonisolated enum MarkdownHTML {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 完整的 HTML 文档，带一份简洁的样式（中文字体、表格边框、代码底色）。
    static func document(body: String, title: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="zh-CN"><head><meta charset="utf-8"><title>\(escape(title))</title>
        <style>
        body { font-family: -apple-system, "PingFang SC", "Helvetica Neue", sans-serif; font-size: 12pt; line-height: 1.6; color: #1d1d1f; }
        h1 { font-size: 22pt; margin: 0 0 12pt; } h2 { font-size: 18pt; margin: 18pt 0 8pt; } h3 { font-size: 15pt; margin: 14pt 0 6pt; }
        h4, h5, h6 { font-size: 13pt; margin: 12pt 0 6pt; }
        p, ul, ol { margin: 0 0 8pt; }
        code { font-family: "SF Mono", Menlo, monospace; font-size: 10.5pt; background: #f2f2f2; }
        pre { background: #f5f5f7; padding: 8pt; margin: 6pt 0 12pt; }
        /* 转 PDF、Word 时系统的排版不画左边框，靠缩进和灰色区分引用。 */
        blockquote { color: #555; border-left: 3pt solid #ccc; margin: 8pt 0 8pt 18pt; padding-left: 10pt; }
        table { border-collapse: collapse; margin: 6pt 0 12pt; }
        th, td { border: 1px solid #bbb; padding: 4pt 8pt; }
        th { background: #f0f0f0; }
        img { max-width: 100%; }
        </style></head>
        <body>
        \(body)
        </body></html>
        """
    }
}
