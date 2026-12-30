import SwiftUI

/// 全 App 统一的字号（docs/converter-design.md 10.1）。
///
/// Mac 系统自带的「说明文字」（.caption、.footnote）只有 10pt，中文很难看清，界面里不再用。规则：
/// - 中文句子（说明、提示、次要信息）不小于 12pt；
/// - 11pt 只给不成句的短标注：原字段名、按键提示、小标签、序号；
/// - 展开箭头、对勾这类图标不受限制。
enum AppFont {
    /// 窗口里的分区标题（「图片（3）」「内容凭证（C2PA）」）。
    static let sectionTitle = Font.system(size: 15, weight: .semibold)
    /// 小节标题。
    static let subsectionTitle = Font.system(size: 13, weight: .semibold)
    /// 正文、数值、选项。
    static let body = Font.system(size: 13)
    static let bodyMono = Font.system(size: 13, design: .monospaced)
    /// 说明和次要信息（配合灰色）。
    static let secondary = Font.system(size: 12)
    static let secondaryMono = Font.system(size: 12, design: .monospaced)
    /// 不成句的短标注：原字段名、按键提示、小标签、序号。
    static let meta = Font.system(size: 11)
    static let metaMono = Font.system(size: 11, design: .monospaced)
    /// 按键提示里的键帽（⌘K、↩）。
    static let keyCap = Font.system(size: 11, weight: .medium, design: .rounded)
}
