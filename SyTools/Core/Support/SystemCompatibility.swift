import AppKit
import SwiftUI

/// 最低支持 macOS 15。macOS 26 才有的接口，旧系统上的写法集中放在这里。
nonisolated enum SystemCompatibility {
    /// 调试版加 `--simulate-macos-15`：在新系统上走旧系统的写法，用来截图检查。正式版里永远是 false。
    /// 只影响我们自己判断版本的地方，按钮、列表这些系统控件还是新系统的样子。
    static let simulatesOldSystem: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--simulate-macos-15")
        #else
        false
        #endif
    }()

    /// 系统翻译能不能用。在后台直接翻译的接口 macOS 26 才有；macOS 15 上只用大模型翻译。
    static var hasSystemTranslation: Bool {
        if #available(macOS 26, *) { !simulatesOldSystem } else { false }
    }

    /// 系统翻译能不能选「高质量」模型（macOS 26.4 起）。
    static var hasHighFidelityTranslation: Bool {
        if #available(macOS 26.4, *) { !simulatesOldSystem } else { false }
    }
}

extension View {
    /// 浮动面板（启动器、划词小窗）的底：macOS 26 起是 Liquid Glass，更早的系统用毛玻璃加一圈细边。
    @ViewBuilder
    func panelGlass(in shape: RoundedRectangle) -> some View {
        if #available(macOS 26, *), !SystemCompatibility.simulatesOldSystem {
            glassEffect(.regular, in: shape)
        } else {
            background(WindowBlur(material: .popover).clipShape(shape))
                .overlay(shape.strokeBorder(.primary.opacity(0.15), lineWidth: 1).allowsHitTesting(false))
        }
    }

    /// 贴在滚动内容边上的一条：macOS 26 起由系统加滚动边缘效果，更早的系统垫一层底，内容滚到下面时不会和文字叠在一起。
    /// material 是垫的那层底，要和所在的区域一致（侧边栏用 `.sidebar`）。
    @ViewBuilder
    func scrollEdgeBar(edge: VerticalEdge, spacing: CGFloat? = nil, material: NSVisualEffectView.Material = .headerView, @ViewBuilder content: () -> some View) -> some View {
        if #available(macOS 26, *), !SystemCompatibility.simulatesOldSystem {
            safeAreaBar(edge: edge, spacing: spacing, content: content)
        } else {
            safeAreaInset(edge: edge, spacing: spacing) { content().background(WindowBlur(material: material)) }
        }
    }
}

/// 透出窗口后面内容的毛玻璃。SwiftUI 的 Material 在透明窗口里只模糊窗口自己的内容，这里要用 AppKit 的。
private struct WindowBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        // 浮动面板不激活应用，跟随窗口状态的话会一直是失去焦点的灰色。
        view.state = material == .popover ? .active : .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
