import Foundation

/// Captures the running turn when a press begins. A changed turn invalidates the gesture.
public struct ComposerInteraction: Equatable, Sendable {
    public static let holdDuration = 0.45
    public let running: Bool
    public let turn: UInt64

    public init(running: Bool, turn: UInt64) {
        self.running = running
        self.turn = turn
    }

    public func delivery(
        endedIn current: Self, inside: Bool, held: TimeInterval, text: String, enabled: Bool
    ) -> ChatDeliveryMode? {
        guard enabled, current == self, inside,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard running else { return .prompt }
        return held >= Self.holdDuration ? .steer : .followUp
    }

    public func canStop(current: Self, enabled: Bool) -> Bool {
        running && self == current && enabled
    }
}
