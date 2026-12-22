import SwiftUI

enum Theme {
    static let ground = Color(red: 0.055, green: 0.060, blue: 0.075)
    static let panel = Color(red: 0.095, green: 0.102, blue: 0.125)
    static let raised = Color(red: 0.140, green: 0.150, blue: 0.180)
    static let quiet = Color(red: 0.56, green: 0.59, blue: 0.66)
    static let record = Color(red: 1.00, green: 0.27, blue: 0.30)
    static let voice = Color(red: 0.98, green: 0.74, blue: 0.28)
    static let source = Color(red: 0.32, green: 0.62, blue: 1.00)
    static let good = Color(red: 0.36, green: 0.84, blue: 0.55)
}

struct SoftButton: ButtonStyle {
    var filled = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .foregroundStyle(filled ? Theme.ground : .white)
            .background(filled ? Color.white : Theme.raised, in: RoundedRectangle(cornerRadius: 9))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Level meter from -60 dB to 0 dB.
struct Meter: View {
    var level: Float
    var color: Color
    var body: some View {
        GeometryReader { area in
            let share = CGFloat(max(0, min(1, (level + 60) / 60)))
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raised)
                Capsule().fill(level > -3 ? Theme.record : color).frame(width: area.size.width * share)
            }
        }
        .frame(height: 6)
        .animation(.linear(duration: 0.1), value: level)
        .accessibilityLabel("Level")
        .accessibilityValue("\(Int(level)) decibels")
    }
}
