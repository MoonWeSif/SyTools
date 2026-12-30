import AppKit
import SwiftUI

/// 启动器里的一行结果。各个工具通过 `LauncherTool` 提供这些结果。
struct LauncherItem: Identifiable {
    enum Icon {
        case symbol(String, Color)
        case favicon(url: String, title: String)
        /// 文件或应用自己的图标（访达里看到的那个）。
        case file(path: String)
    }

    let id: String
    var title: String
    var subtitle: String?
    var icon: Icon
    var badge: String?
    var score: Double = 0
    /// ↩ 执行的动作（执行前面板先收起）。`enters` 不为空时改为进入工具，这个动作不会被调用。
    var perform: () -> Void
    /// ⌘C 复制的内容
    var copyText: String?
    /// ⌘↩ 在管理窗口中查看/编辑
    var reveal: (() -> Void)?
    /// 底部提示栏里 ↩ 的含义
    var primaryHint: String = "打开"
    /// ⌘C 在底栏和操作列表里的说法
    var copyHint: String = "复制链接"
    /// ⌘↩ 在底栏和操作列表里的说法
    var revealHint: String = "在书签中显示"
    /// ↩ 和 Tab 进入一个工具（工具入口、「关键词 + 空格」那一行）。
    var enters: ToolEntry?
    /// Tab 进入的工具，用于 ↩ 做别的事、Tab 进入工具的行（例如翻译兜底项：↩ 复制译文，Tab 进入翻译）。
    var tabEntry: ToolEntry?
    /// ⌘K 操作列表里，在「↩ / ⌘↩ / ⌘C」这几项之后追加的操作。按下 ⌘K 时才计算（打字时每行都算太浪费）。
    var extraActions: () -> [LauncherAction] = { [] }

    /// ⌘K 操作列表：先是 ↩、⌘↩、⌘C 对应的操作，再是各工具追加的操作。
    var actions: [LauncherAction] {
        var result: [LauncherAction] = []
        if let enters {
            result.append(LauncherAction(id: "enter", title: primaryHint, symbol: "arrow.right.circle", shortcut: "↩", run: .enterTool(enters)))
        } else {
            result.append(LauncherAction(id: "primary", title: primaryHint, symbol: "return", shortcut: "↩", run: .perform(perform)))
        }
        if let reveal {
            result.append(LauncherAction(id: "reveal", title: revealHint, symbol: "sidebar.left", shortcut: "⌘↩", run: .perform(reveal)))
        }
        if let copyText {
            result.append(LauncherAction(id: "copy", title: copyHint, symbol: "doc.on.doc", shortcut: "⌘C", run: .copy(copyText)))
        }
        return result + extraActions()
    }
}

struct LauncherSection: Identifiable {
    let id: String
    var title: String?
    var items: [LauncherItem]
}

/// 进入某个工具，并把一段文字带进去作为工具里的输入。
struct ToolEntry: Equatable {
    var toolID: String
    var input: String = ""
}

/// ⌘K 操作列表里的一项。
struct LauncherAction: Identifiable {
    enum Run {
        /// 收起面板后执行。
        case perform(() -> Void)
        /// 把文字复制到剪贴板，然后收起面板。
        case copy(String)
        /// 留在面板里，进入工具。
        case enterTool(ToolEntry)
    }

    let id: String
    var title: String
    var symbol: String
    /// 只用来显示，例如「⌘C」；真正的按键由面板统一处理。
    var shortcut: String?
    var run: Run
}

/// 交给工具处理的一次按键（工具有自己的界面时）。
struct LauncherKey {
    let keyCode: Int
    let flags: NSEvent.ModifierFlags
    /// 搜索框里有没有选中的文字（有的话 ⌘C 应该复制选中的文字）。
    let hasTextSelection: Bool
}

/// 底栏里的一条按键提示。
struct LauncherHint: Identifiable {
    let keys: String
    let label: String
    var id: String { keys }
}

/// 启动器打开时的上下文：打开前的前台应用，以及（如果是浏览器）当前网页。
struct LauncherContext {
    var frontmostApp: NSRunningApplication?
    var currentPage: BrowserPage?
}

/// 每个工具实现这个协议，接入启动器。
///
/// - 根搜索：`rootSections` 返回的结果和其他工具的结果一起排序显示。
/// - 工具界面：`isEnterable` 的工具可以「进入」——搜工具名或关键词后按 ↩ / Tab，
///   或者输入「关键词 + 空格 + 文字」。进入后结果区只显示这个工具的内容，Esc 返回根搜索。
/// - 兜底项：`fallbackItems` 排在根搜索结果的最后，把输入的文字交给这个工具处理。
protocol LauncherTool {
    var id: String { get }
    var name: String { get }
    var icon: LauncherItem.Icon { get }
    /// 搜索工具时用的词：拼音、英文、缩写。「关键词 + 空格」只认这里的词和名称本身。
    var keywords: [String] { get }
    /// 进入工具后搜索框里的提示文字。
    var placeholder: String { get }
    /// 工具入口那一行的副标题。
    var summary: String { get }
    /// 能不能「进入」这个工具。能进入的工具要实现 `toolSections`。
    var isEnterable: Bool { get }

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection]
    /// 进入工具后显示的内容。
    func toolSections(for query: String, context: LauncherContext) -> [LauncherSection]
    func fallbackItems(for query: String, context: LauncherContext) -> [LauncherItem]

    /// 进入工具后，这个输入是不是用工具自己的界面显示（而不是结果列表）。
    func hasCustomView(for query: String) -> Bool
    /// 工具自己的界面，显示在搜索框下面；输入仍然是启动器的搜索框。
    func customView(launcher: LauncherModel) -> AnyView?
    /// 工具界面显示时先把按键交给工具；返回 true 表示已处理。Esc、⌫ 不会交过来。
    func handleKey(_ key: LauncherKey, launcher: LauncherModel) -> Bool
    /// 进入工具后每按一个键都告诉工具，包括输入法正在组字时的按键（翻译据此判断还在打字）。只是通知，不能拦下按键。
    func noteKeyDown(launcher: LauncherModel)
    /// 工具界面显示时底栏右侧的按键提示。
    func footerHints(launcher: LauncherModel) -> [LauncherHint]
}

extension LauncherTool {
    var keywords: [String] { [] }
    var placeholder: String { "搜索\(name)" }
    var summary: String { "" }
    var isEnterable: Bool { false }
    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] { [] }
    func toolSections(for query: String, context: LauncherContext) -> [LauncherSection] { [] }
    func fallbackItems(for query: String, context: LauncherContext) -> [LauncherItem] { [] }
    func hasCustomView(for query: String) -> Bool { false }
    func customView(launcher: LauncherModel) -> AnyView? { nil }
    func handleKey(_ key: LauncherKey, launcher: LauncherModel) -> Bool { false }
    func noteKeyDown(launcher: LauncherModel) {}
    func footerHints(launcher: LauncherModel) -> [LauncherHint] { [] }
}
