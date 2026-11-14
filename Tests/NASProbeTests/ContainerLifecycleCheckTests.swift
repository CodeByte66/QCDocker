import Foundation
import Testing
import QCCore
@testable import NASProbe

private func container(_ state: String = "stopped", startedAt: String? = nil, id: String = "test-id") -> ManagedContainer {
    ManagedContainer(id: id, name: "qcdocker-probe", image: "busybox:1.36.1", state: state, startedAt: startedAt)
}

private actor TestNAS {
    var current: ManagedContainer
    var actions: [ContainerAction] = []
    var restartTime: String?
    var failure: Bool
    var starts = 0
    init(current: ManagedContainer = container(), restartTime: String? = "2026-11-13T12:00:03.123456789Z", failure: Bool = false) {
        self.current = current
        self.restartTime = restartTime
        self.failure = failure
    }
    func list() -> [ManagedContainer] { [current] }
    func perform(_ action: ContainerAction) throws {
        actions.append(action)
        if failure { throw URLError(.timedOut) }
        switch action {
        case .start:
            starts += 1
            current = container("running", startedAt: "2026-11-13T12:00:0\(starts)Z")
        case .stop: current = container("stopped", startedAt: current.startedAt)
        case .restart: current = container("running", startedAt: restartTime)
        }
    }
}

private func check(_ server: TestNAS, target: ManagedContainer = container()) -> ContainerLifecycleCheck {
    ContainerLifecycleCheck(target: target, list: { await server.list() },
        perform: { action, _ in try await server.perform(action) }, pause: {}, attempts: 2)
}

@Test func verifiesLifecycleAndLeavesContainerStopped() async throws {
    let server = TestNAS()
    try await check(server).run()
    #expect(await server.actions == [.start, .stop, .start, .restart, .stop])
    #expect(await server.current.state == "stopped")
}

@Test(arguments: ["2026-11-13T12:00:02Z", "2026-11-13T12:00:01Z", "garbage", "0001-01-01T00:00:00Z"])
func doesNotAcceptRunningAsRestartEvidence(time: String) async {
    let server = TestNAS(restartTime: time)
    await #expect(throws: ProbeFailure.self) { try await check(server).run() }
    #expect(await server.actions == [.start, .stop, .start, .restart])
}

@Test func doesNotRepeatFailedWrite() async {
    let server = TestNAS(failure: true)
    await #expect(throws: URLError.self) { try await check(server).run() }
    #expect(await server.actions == [.start])
}

@Test func refusesRunningContainerBeforeWriting() async {
    let server = TestNAS(current: container("running"))
    await #expect(throws: ProbeFailure.self) { try await check(server).run() }
    #expect(await server.actions.isEmpty)
}

@Test func refusesReplacementContainerBeforeWriting() async {
    let server = TestNAS(current: container(id: "replacement-id"))
    await #expect(throws: ProbeFailure.self) { try await check(server).run() }
    #expect(await server.actions.isEmpty)
}

@Test func refusesArbitraryContainerAndMissingIdentity() async {
    for target in [ManagedContainer(id: "1", name: "business", image: "busybox", state: "stopped"), container(id: "qcdocker-probe")] {
        let server = TestNAS(current: target)
        await #expect(throws: ProbeFailure.self) { try await check(server, target: target).run() }
        #expect(await server.actions.isEmpty)
    }
}
