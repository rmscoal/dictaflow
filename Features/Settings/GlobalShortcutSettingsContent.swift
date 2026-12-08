import SwiftUI

struct GlobalShortcutSettingsContent: View {
    @ObservedObject var appState: DictaFlowAppState

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            EmberPanel {
                EmberRow(title: "Start or stop dictation") {
                    if appState.isEditingGlobalShortcut {
                        GlobalShortcutCaptureControl(
                            onShortcut: appState.handleGlobalShortcutCandidate,
                            onCancel: appState.cancelGlobalShortcutEditing
                        )
                    } else {
                        Button { appState.beginGlobalShortcutEditing() } label: {
                            ShortcutKeycaps(shortcut: appState.globalShortcut)
                        }
                        .buttonStyle(EmberButtonStyle())
                        .disabled(appState.whisperSettingsLocked)
                        .accessibilityLabel("Change recording shortcut. \(appState.hotkeyDisplayText)")
                    }
                }
            }
            if appState.isEditingGlobalShortcut {
                HStack(alignment: .top, spacing: 12) {
                    if let message = appState.globalShortcutEditingMessage {
                        EmberWarningLabel(message).foregroundStyle(AppTheme.errorText)
                    } else {
                        Text("Use Command, Control, Option, or Shift. Escape cancels.")
                            .foregroundStyle(AppTheme.secondaryText)
                    }
                    Spacer(minLength: 0)
                    Button("Cancel", role: .cancel) { appState.cancelGlobalShortcutEditing() }.buttonStyle(EmberButtonStyle(appearance: .plain))
                }
                .font(.system(size: 11))
            } else if !appState.isHotkeyRegistered {
                EmberWarningLabel("Shortcut unavailable. Choose another key combination.")
                    .font(.system(size: 11)).foregroundStyle(AppTheme.errorText)
            }
        }
    }
}

struct GlobalShortcutCaptureControl: View {
    let onShortcut: (GlobalShortcutDescriptor?) -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Text("Press shortcut…").font(.system(size: 12))
            GlobalShortcutCaptureView(isCapturing: true, onShortcut: onShortcut, onCancel: onCancel)
                .opacity(0.01)
                .accessibilityHidden(true)
        }
        .frame(width: 134, height: 32)
        .background(AppTheme.controlFill, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(AppTheme.accent) }
    }
}
