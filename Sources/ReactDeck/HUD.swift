import ReactCore
import SwiftUI

/// Small always-on-top controller shown while recording. It never appears in the recording.
@MainActor
final class HUD {
    private var panel: NSPanel?

    func show(_ model: AppModel) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: HUDView(model: model))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let area = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.maxX - host.fittingSize.width - 24, y: area.minY + 24))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.close()
        panel = nil
    }
}

struct HUDView: View {
    var model: AppModel

    var body: some View {
        let overdue = model.reminderSeconds > 0 && model.untouched >= Double(model.reminderSeconds)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Circle().fill(Theme.record).frame(width: 11, height: 11)
                Text(Timecode.clock(model.elapsed)).font(.system(size: 24, weight: .bold)).monospacedDigit()
                Spacer()
                Button { model.mark() } label: { Label("\(model.markCount)", systemImage: "star.fill") }
                    .buttonStyle(SoftButton()).help("Mark a moment (⌃⌥M)").accessibilityLabel("Mark a moment")
                Button("Stop") { Task { await model.stop() } }.buttonStyle(SoftButton(filled: true))
            }
            HStack(spacing: 12) {
                Meter(level: model.micLevel, color: Theme.voice)
                Meter(level: model.desktopLevel, color: Theme.source)
            }
            Group {
                if let warning = model.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.record)
                } else if overdue {
                    Label("\(Int(model.untouched)) s without your voice. Pause and say something?", systemImage: "bubble.left.fill").foregroundStyle(Theme.voice)
                } else {
                    Label("All four sources are recording", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.quiet)
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
        }
        .padding(16)
        .frame(width: 390)
        .foregroundStyle(.white)
        .background(Theme.ground.opacity(0.96), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(model.warning != nil ? Theme.record : overdue ? Theme.voice : Theme.raised, lineWidth: 1.5))
        .preferredColorScheme(.dark)
    }
}
