import AppKit
import SwiftUI

/// 设置 › 格式转换：默认保存位置；检测到的外部工具和它们开放的格式。
struct ConvertSettingsView: View {
    @Bindable var model: ConvertModel

    var body: some View {
        Form {
            Section("保存位置") {
                Picker("转好的文件放在", selection: Binding(
                    get: { model.outputFolder == nil ? 0 : 1 },
                    set: { if $0 == 0 { model.outputFolder = nil } else { chooseFolder() } }
                )) {
                    Text("原文件旁边").tag(0)
                    Text(model.outputFolder.map { "「\($0.lastPathComponent)」" } ?? "指定文件夹…").tag(1)
                }
                Text("原文件一律不动；同名时新文件自动改名（「名字 2.jpg」），不会覆盖任何文件。")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
            }
            Section("文档") {
                LabeledContent("内置转换程序", value: "Weavon \(WeavonEngine.version)")
                Text("Word、ODT、EPUB、网页、Markdown、纯文本之间互转用它，不用另装软件，也不联网。Markdown 转 PDF 和网页用 SyTools 自己的版式。")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
            }
            Section {
                ForEach(ExternalTool.allCases, id: \.self) { tool in
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: model.tools.has(tool) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(model.tools.has(tool) ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.tools.has(tool) ? "\(tool.title) \(model.tools.versions[tool] ?? "")" : "\(tool.title)（没装）")
                            Text(tool.unlocks)
                                .font(AppFont.secondary)
                                .foregroundStyle(.secondary)
                            if !model.tools.has(tool) {
                                Text("在终端运行 \(tool.installHint) 安装")
                                    .font(AppFont.secondaryMono)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                Button("重新检测") { model.refreshTools() }
            } header: {
                Text("外部工具")
            } footer: {
                Text("系统自带的能力不需要任何工具。这几个是可选的：装了就自动启用对应的格式，没装也不影响其他功能。SyTools 不会自带它们（ffmpeg 的许可证不允许随闭源软件分发）。")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "保存到这里"
        if panel.runModal() == .OK, let url = panel.url { model.outputFolder = url }
    }
}
