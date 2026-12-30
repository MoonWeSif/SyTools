import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 点击后录制一个新的快捷键组合。录制时按 Esc 取消，按 ⌫ 清除（不使用快捷键）。
struct HotKeyRecorder: View {
    @Binding var combo: KeyCombo?
    var onRecordingChange: (Bool) -> Void = { _ in }

    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            isRecording ? stopRecording() : startRecording()
        } label: {
            Text(label)
                .font(.system(.body, design: .rounded).weight(.medium))
                .frame(minWidth: 120)
                .foregroundStyle(isRecording ? Color.accentColor : (combo == nil ? Color.secondary : Color.primary))
        }
        .buttonStyle(.bordered)
        .help(isRecording ? "按 Esc 取消，按 ⌫ 清除" : "点击以录制新的快捷键")
        .onDisappear { stopRecording() }
    }

    private var label: String {
        if isRecording { return "请按下快捷键…" }
        return combo?.displayString ?? "未设置"
    }

    private func startRecording() {
        isRecording = true
        onRecordingChange(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch Int(event.keyCode) {
            case kVK_Escape:
                stopRecording()
            case kVK_Delete where flags.isEmpty, kVK_ForwardDelete where flags.isEmpty:
                combo = nil
                stopRecording()
            default:
                if let newCombo = KeyCombo(event: event) {
                    combo = newCombo
                    stopRecording()
                } else {
                    NSSound.beep()
                }
            }
            return nil
        }
    }

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        if isRecording {
            isRecording = false
            onRecordingChange(false)
        }
    }
}
