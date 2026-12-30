import AppKit
import SwiftUI

/// 全应用统一的动效参数和开关（设计见 docs/ui-design.md 第 17 节）。
///
/// - 高频操作不加动画：键盘移动选中、搜索输入、切换侧边栏 / 排序 / 视图、换选中的书签；
/// - 只在「东西变了」的时刻用短而稳的动画：0.15–0.3 秒，系统弹簧，不回弹；
/// - 系统打开「减弱动态效果」时，位移和缩放一律取消，只保留淡入淡出或直接切换。
enum Motion {
    /// 出现、消失、展开、收起。
    static var standard: Animation { scaled(.smooth(duration: 0.25)) }
    /// 小元素的反馈：星标、计数、图标替换。
    static var quick: Animation { scaled(.snappy(duration: 0.2)) }
    /// 列表行的增删和移动。
    static var rows: Animation { scaled(.smooth(duration: 0.25)) }
    /// 切换列表（侧边栏项）或显示方式时，内容区淡出淡入。不涉及位移，减弱动态效果时也保留。
    static var contentSwitch: Animation { scaled(.easeInOut(duration: 0.18)) }
    /// 启动器结果区的高度变化。打字时连续变化，弹簧会从当前位置平滑转向新目标。
    static var launcherResize: Animation { scaled(.smooth(duration: 0.22)) }
    /// 启动器呼出（淡入并从 96% 放大）和收起（淡出）。
    static var launcherShow: Animation { scaled(.smooth(duration: 0.18)) }
    static var launcherHideDuration: TimeInterval { seconds(0.12) }
    static var launcherHide: Animation { .easeIn(duration: launcherHideDuration) }

    /// 一次改动超过这么多条记录时不加动画（导入、批量删除等），直接刷新。
    static let rowAnimationLimit = 50

    /// 系统「减弱动态效果」。随时读取，系统设置改了立即生效。
    static var reduceMotion: Bool {
        #if DEBUG
        if debugReduceMotion { return true }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    #if DEBUG
    /// 调试：用 `--reduce-motion` 启动，模拟系统打开了「减弱动态效果」。
    static let debugReduceMotion = ProcessInfo.processInfo.arguments.contains("--reduce-motion")
    #endif

    #if DEBUG
    /// 调试：`--slow-motion <倍数>` 把所有动画放慢，逐帧截图检查时用。
    static let timeScale: Double = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--slow-motion"), arguments.indices.contains(index + 1),
              let factor = Double(arguments[index + 1]), factor > 0
        else { return 1 }
        return factor
    }()
    #else
    static let timeScale: Double = 1
    #endif

    /// 按调试倍数换算的时长（正式版就是原值）。
    static func seconds(_ value: TimeInterval) -> TimeInterval { value * timeScale }

    private static func scaled(_ animation: Animation) -> Animation {
        timeScale == 1 ? animation : animation.speed(1 / timeScale)
    }

    /// 减弱动态效果时返回 nil（不加动画）。
    static func animation(_ animation: Animation) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// 书签库的修改：涉及 count 条记录以内时加行动画；count 为 nil、超过上限或减弱动态效果时直接刷新。
    static func changes<Result>(count: Int?, _ body: () throws -> Result) rethrows -> Result {
        guard let count, count > 0, count <= rowAnimationLimit, !reduceMotion else { return try body() }
        return try withAnimation(rows, body)
    }
}

/// 带「减弱动态效果」判断的 withAnimation：打开时直接修改，不加动画。
@discardableResult
func withMotion<Result>(_ animation: Animation = Motion.standard, _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(Motion.animation(animation), body)
}
