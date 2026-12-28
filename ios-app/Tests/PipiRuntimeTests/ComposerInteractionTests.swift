import PipiRuntime
import Testing

@Test("轻点排队，长按只影响本条，滑出和状态变化都不发送")
func composerDelivery() {
    let run = ComposerInteraction(running: true, turn: 1)
    let idle = ComposerInteraction(running: false, turn: 2)
    func release(_ time: Double, inside: Bool = true, text: String = "测试", enabled: Bool = true) -> ChatDeliveryMode? {
        run.delivery(endedIn: run, inside: inside, held: time, text: text, enabled: enabled)
    }
    #expect(release(0.1) == .followUp)
    #expect(release(0.45) == .steer)
    #expect(release(0.1) == .followUp)
    #expect(release(1, inside: false) == nil)
    #expect(release(1, text: "  ") == nil)
    #expect(release(1, enabled: false) == nil)
    #expect(run.delivery(endedIn: idle, inside: true, held: 1, text: "测试", enabled: true) == nil)
    #expect(idle.delivery(endedIn: idle, inside: true, held: 0.1, text: "测试", enabled: true) == .prompt)
}

@Test("仅可确认停止原本运行中的任务")
func confirmCurrentTurn() {
    let run = ComposerInteraction(running: true, turn: 1)
    #expect(run.canStop(current: run, enabled: true))
    #expect(!run.canStop(current: run, enabled: false))
    #expect(!run.canStop(current: .init(running: true, turn: 2), enabled: true))
    #expect(!run.canStop(current: .init(running: false, turn: 1), enabled: true))
}
