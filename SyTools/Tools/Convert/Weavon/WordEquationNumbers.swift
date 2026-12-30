import Foundation

/// 公式编号在 Word 里靠右：Weavon 不认 \tag，只会把编号当成公式后面的文字。
/// 这里改成 Word 自己的写法（在公式里输入「E=mc^2#(1)」再回车得到的那种）：公式居中，编号靠右，还是可以编辑的公式。
nonisolated enum WordEquationNumbers {
    /// 编号前面的记号（看不见的 U+2063），markdown-render.js 里加的。
    static let marker = "\u{2063}"

    /// 返回改写后的正文和改了几个公式。
    static func rewrite(_ xml: String) -> (xml: String, count: Int) {
        let open = "<m:oMath>", close = "</m:oMath></m:oMathPara>"
        var result = ""
        var count = 0
        var rest = xml[...]
        while let start = rest.range(of: "<m:oMathPara>") {
            guard let end = rest.range(of: close, range: start.upperBound..<rest.endIndex) else { break }
            result += rest[..<start.lowerBound]
            let block = rest[start.lowerBound..<end.upperBound]
            if let bodyStart = block.range(of: open), let equation = numbered(block[bodyStart.upperBound..<end.lowerBound]) {
                result += block[..<bodyStart.upperBound] + equation + close
                count += 1
            } else {
                result += block
            }
            rest = rest[end.upperBound...]
        }
        return (result + rest, count)
    }

    /// 公式内容 + 最后一段带记号的编号 → Word 的编号写法。没有编号返回 nil。
    private static func numbered(_ body: Substring) -> String? {
        guard let mark = body.range(of: marker, options: .backwards),
              let textEnd = body.range(of: "</m:t></m:r>", range: mark.upperBound..<body.endIndex),
              body[textEnd.upperBound...].allSatisfy(\.isWhitespace),
              let runStart = body.range(of: "<m:r>", options: .backwards, range: body.startIndex..<mark.lowerBound) else { return nil }
        let number = body[mark.upperBound..<textEnd.lowerBound]
        // 编号和公式之间的空白不要了，由 Word 来分开。
        let formula = String(body[..<runStart.lowerBound]).replacingOccurrences(of: "<m:r><m:t>\\s*</m:t></m:r>\\s*$", with: "", options: .regularExpression)
        return "<m:eqArr><m:eqArrPr><m:maxDist m:val=\"1\"/></m:eqArrPr><m:e>\(formula)<m:r><m:t>#</m:t></m:r>"
            + "<m:r><m:rPr><m:nor/></m:rPr><m:t>\(number)</m:t></m:r></m:e></m:eqArr>"
    }
}
