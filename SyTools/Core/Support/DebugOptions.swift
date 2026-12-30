import Foundation

#if DEBUG
/// 调试版的启动参数开关。
enum DebugOptions {
    /// `--no-focus`：自动化检查时窗口只显示、不激活应用、不抢键盘焦点，
    /// 免得用户正在别处打字时，按键被调试窗口收走。
    static let noFocus = ProcessInfo.processInfo.arguments.contains("--no-focus")
    /// `--log-drops`：侧边栏拖放时记录指针位置和算出的落点（`--drag-check` 会自动打开）。
    static let logDrops = ProcessInfo.processInfo.arguments.contains("--log-drops")
        || ProcessInfo.processInfo.arguments.contains("--drag-check")
}
#endif
