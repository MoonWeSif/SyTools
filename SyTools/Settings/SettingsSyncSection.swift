import SwiftUI

/// 设置 › 同步 里的「同步设置」：普通设置、API Key、快捷键。
struct SettingsSyncSection: View {
    let sync: SettingsSyncController
    let services: LLMServiceStore
    @State private var confirmsDeletion = false

    var body: some View {
        Section {
            Toggle("同步设置", isOn: Binding(get: { sync.isEnabled && sync.isAvailable }, set: { sync.setEnabled($0) }))
                .disabled(!sync.isAvailable)
            if case let .unavailable(reason) = sync.status {
                warning(reason)
            }
            if sync.isEnabled, sync.isAvailable {
                Toggle("包括 API Key", isOn: Binding(get: { sync.includesKeys }, set: { sync.setIncludesKeys($0) }))
                Toggle("包括快捷键", isOn: Binding(get: { sync.includesHotKeys }, set: { sync.setIncludesHotKeys($0) }))
                status
                LabeledContent("云端数据") {
                    Button("从 iCloud 删除设置和 API Key…", role: .destructive) { confirmsDeletion = true }
                        .disabled(!canDelete)
                }
            }
            if let notice = sync.notice {
                HStack(alignment: .firstTextBaseline) {
                    Label(notice, systemImage: "info.circle")
                        .font(.callout)
                    Spacer()
                    Button("好") { sync.dismissNotice() }
                        .controlSize(.small)
                }
            }
        } header: {
            Text("设置")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("同步大模型服务、翻译偏好、网页搜索引擎、格式转换的默认格式和参数、Markdown 和图片转 PDF 的版式。每台 Mac 各自打开；两台都改过的，以后改的为准。")
                Text("API Key 用 iCloud 钥匙串传送，端到端加密，两台 Mac 都要在系统设置的 iCloud 里打开「密码与钥匙串」。服务的名称、地址和模型用 iCloud 存放，不是端到端加密。")
                Text("不同步：地址在本机的服务（如 Ollama）和地址里带密码或参数的服务，最近翻译和草稿，窗口布局，保存位置，登录启动和图标。关掉只影响这台 Mac，设置和 Key 都会留下。")
            }
            .font(AppFont.secondary)
            .foregroundStyle(.secondary)
        }
        .confirmationDialog("从 iCloud 删除设置和 API Key？", isPresented: $confirmsDeletion) {
            Button("删除并关闭同步", role: .destructive) { sync.deleteCloudData() }
        } message: {
            Text("只删 iCloud 里的那份。这台 Mac 和其他 Mac 上的设置、Key 都会留下，设置同步会随之关闭。")
        }
    }

    private var canDelete: Bool {
        switch sync.status {
        case .on, .error: true
        default: false
        }
    }

    @ViewBuilder
    private var status: some View {
        LabeledContent("状态") {
            switch sync.status {
            case .on: Label("已打开", systemImage: "checkmark.circle")
            case .connecting: Label("正在连接 iCloud…", systemImage: "arrow.triangle.2.circlepath")
            case .offline: Label("连不上 iCloud，联网后自动继续", systemImage: "wifi.slash").foregroundStyle(.orange)
            case .noAccount: Label("没有登录 iCloud", systemImage: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
            case .error: Label("出错了", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .off, .unavailable: EmptyView()
            }
        }
        if case let .error(message) = sync.status {
            warning(message)
        }
        if let date = sync.lastChange {
            LabeledContent("上次有变化", value: date.formatted(.relative(presentation: .named)))
        }
        if !waitingNames.isEmpty {
            warning("\(waitingNames.joined(separator: "、"))的 API Key 还没从 iCloud 钥匙串传过来。通常几分钟内会到；一直没到的话，请看看两台 Mac 的「系统设置 › Apple 账户 › iCloud › 密码与钥匙串」是不是都打开了。")
        }
    }

    private var waitingNames: [String] {
        services.services.filter { sync.waitingKeys.contains($0.id.uuidString) }.map { "「\($0.name)」" }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}
