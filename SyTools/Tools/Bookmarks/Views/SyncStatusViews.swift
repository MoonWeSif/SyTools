import AppKit
import SwiftUI

extension CloudSyncController.Status {
    /// 需要用户留意的状态：出错，或等用户决定如何处理。
    var isProblem: Bool {
        switch self {
        case .error, .needsDecision: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .off: "iCloud 同步已关闭"
        case .unavailable: "iCloud 同步不可用"
        case .noAccount: "无法同步"
        case .syncing: "正在同步…"
        case .waiting: "等待上传"
        case .upToDate: "已同步"
        case .error: "同步遇到问题"
        case .needsDecision: "需要你确认"
        }
    }

    var detail: String? {
        switch self {
        case .unavailable(let reason), .noAccount(let reason), .error(let reason): reason
        case .needsDecision: "同步已暂停，等待你的选择。"
        case .waiting(let count): "\(count) 项修改会在网络可用时自动上传。"
        default: nil
        }
    }

    var symbol: String {
        switch self {
        case .off, .unavailable: "icloud.slash"
        case .noAccount: "icloud.slash"
        case .syncing: "arrow.clockwise.icloud"
        case .waiting: "icloud.and.arrow.up"
        case .upToDate: "checkmark.icloud"
        case .error, .needsDecision: "exclamationmark.icloud"
        }
    }

    var tint: Color {
        switch self {
        case .upToDate, .syncing, .waiting: .secondary
        case .error, .noAccount: .orange
        case .needsDecision: .red
        case .off, .unavailable: .secondary
        }
    }
}

extension CloudSyncController {
    /// 「已同步 · 2 分钟前」这样的一行说明。
    var summaryText: String {
        switch status {
        case .upToDate:
            if let lastSyncDate { return "已同步 · \(lastSyncDate.formatted(.relative(presentation: .named)))" }
            return "已同步"
        case .syncing:
            return "正在同步…"
        default:
            return status.detail.map { "\(status.title)：\($0)" } ?? status.title
        }
    }
}

/// 书签窗口工具栏里的同步状态按钮，点开是详情弹窗。
struct SyncStatusButton: View {
    @Environment(CloudSyncController.self) private var sync
    @State private var showDetails = false
    /// 变成出错时图标轻晃一次。
    @State private var errorWiggle = 0

    var body: some View {
        Button {
            showDetails.toggle()
        } label: {
            Label("iCloud 同步", systemImage: sync.status.symbol)
                // 同步中只有云里的箭头旋转；状态切换用符号替换动画。减弱动态效果时都不播放。
                .symbolEffect(.rotate, isActive: sync.status == .syncing && !Motion.reduceMotion)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.wiggle, value: errorWiggle)
                .foregroundStyle(sync.status.tint)
                .animation(Motion.animation(Motion.quick), value: sync.status)
        }
        .onChange(of: sync.status) { oldValue, newValue in
            guard !Motion.reduceMotion else { return }
            if newValue.isProblem, !oldValue.isProblem { errorWiggle += 1 }
        }
        .help(sync.summaryText)
        .popover(isPresented: $showDetails, arrowEdge: .bottom) {
            SyncStatusPopover()
        }
    }
}

struct SyncStatusPopover: View {
    @Environment(CloudSyncController.self) private var sync

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: sync.status.symbol)
                    .font(.title2)
                    .foregroundStyle(sync.status.tint == .secondary ? Color.accentColor : sync.status.tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sync.status.title).font(.headline)
                    if let detail = sync.status.detail {
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let date = sync.lastSyncDate {
                        Text("上次同步 \(date.formatted(.relative(presentation: .named)))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if sync.pendingCount > 0 {
                Label("\(sync.pendingCount) 项修改等待上传", systemImage: "arrow.up.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let notice = sync.notice {
                Label(notice, systemImage: "info.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if sync.decision != nil {
                SyncDecisionButtons()
            }
            Divider()
            HStack {
                Button("同步设置…") {
                    AppServices.shared.windows.showSettings(tab: .sync)
                }
                Spacer()
                Button("立即同步") {
                    Task { await sync.syncNow() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(sync.status == .syncing || sync.decision != nil)
            }
        }
        .padding(16)
        .frame(width: 300)
    }
}

/// 需要用户决定时的选项（设置页和弹窗里共用）。
struct SyncDecisionButtons: View {
    @Environment(CloudSyncController.self) private var sync

    var body: some View {
        switch sync.decision {
        case .massDeletion(let count):
            VStack(alignment: .leading, spacing: 8) {
                Text("另一台设备删除了 \(count) 个书签。").font(.callout.weight(.semibold))
                Text("选择「保留」会把它们重新上传，其他设备也会恢复。删除前会先备份。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("同步删除", role: .destructive) { sync.resolveMassDeletion(applyDeletions: true) }
                    Button("保留这些书签") { sync.resolveMassDeletion(applyDeletions: false) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        case .cloudDataDeleted:
            VStack(alignment: .leading, spacing: 8) {
                Text("iCloud 中的 SyTools 数据已被删除。").font(.callout.weight(.semibold))
                Text("本机的书签没有受到影响。")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("关闭 iCloud 同步") { sync.resolveCloudDataDeleted(reupload: false) }
                    Button("重新上传本机数据") { sync.resolveCloudDataDeleted(reupload: true) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        case nil:
            EmptyView()
        }
    }
}

/// 同步需要用户决定时弹出提示（书签窗口开着时作为表单弹出，否则单独弹出）。
final class SyncDecisionPresenter {
    private let sync: CloudSyncController
    private let window: () -> NSWindow?
    private var presented: SyncDecision?

    init(sync: CloudSyncController, window: @escaping () -> NSWindow?) {
        self.sync = sync
        self.window = window
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = sync.decision
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.present()
                    self?.observe()
                }
            }
        }
        present()
    }

    private func present() {
        guard let decision = sync.decision else {
            presented = nil
            return
        }
        guard decision != presented else { return }
        presented = decision

        let alert = NSAlert()
        alert.alertStyle = .warning
        switch decision {
        case .massDeletion(let count):
            alert.messageText = "另一台设备删除了 \(count) 个书签"
            alert.informativeText = "要在这台 Mac 上也删除它们吗？选择「保留这些书签」会把它们重新上传，其他设备也会恢复。删除前会先备份。"
            alert.addButton(withTitle: "保留这些书签")
            alert.addButton(withTitle: "同步删除")
            alert.buttons[1].hasDestructiveAction = true
        case .cloudDataDeleted:
            alert.messageText = "iCloud 中的 SyTools 数据已被删除"
            alert.informativeText = "可能是在「系统设置 › Apple 账户 › iCloud」里删除了数据。本机的书签没有受到影响。要把本机的数据重新上传吗？"
            alert.addButton(withTitle: "重新上传本机数据")
            alert.addButton(withTitle: "关闭 iCloud 同步")
        }

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, self.sync.decision == decision else { return }
            let first = response == .alertFirstButtonReturn
            switch decision {
            case .massDeletion: self.sync.resolveMassDeletion(applyDeletions: !first)
            case .cloudDataDeleted: self.sync.resolveCloudDataDeleted(reupload: first)
            }
        }
        if let window = window(), window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            WindowCoordinator.activateForeground()
            handle(alert.runModal())
        }
    }
}
