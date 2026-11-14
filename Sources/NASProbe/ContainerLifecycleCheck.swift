import Foundation
import QCCore

struct ProbeFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ContainerLifecycleCheck {
    let target: ManagedContainer
    let list: @Sendable () async throws -> [ManagedContainer]
    let perform: @Sendable (ContainerAction, ManagedContainer) async throws -> Void
    var pause: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) }
    var attempts = 15

    func run() async throws {
        guard target.name == "qcdocker-probe", !target.id.isEmpty, target.id != target.name else {
            throw ProbeFailure(message: "仅允许测试名为 qcdocker-probe 且具有真实容器 ID 的专用容器。")
        }
        var current = try await currentTarget()
        guard Self.isStopped(current) else {
            throw ProbeFailure(message: "测试容器必须先处于停止状态，请在 Container Manager 中核对。")
        }
        for action: ContainerAction in [.start, .stop, .start, .restart, .stop] {
            current = try await currentTarget()
            let previousStart = Self.startTime(current)
            if action == .restart, previousStart == nil {
                throw ProbeFailure(message: "NAS 未返回有效启动时间，无法可靠验证重启；请在网页核对并停止测试容器。")
            }
            print("Testing \(action.rawValue): \(target.name)")
            // A lost write response is ambiguous; never repeat the mutation automatically.
            try await perform(action, current)
            var verified = false
            for attempt in 0..<attempts {
                let observed = try await currentTarget()
                let expected = action == .stop ? Self.isStopped(observed) : observed.state == "running"
                let restarted = action != .restart || Self.startTime(observed).map { $0 > previousStart! } == true
                if expected && restarted {
                    print("Verified \(action.rawValue): \(observed.state)\(action == .restart ? ", StartedAt changed" : "")")
                    verified = true
                    break
                }
                if attempt + 1 < attempts { try await pause() }
            }
            guard verified else {
                throw ProbeFailure(message: "未确认 \(action.rawValue) 的最终状态；请求不会重发，请在网页核对 qcdocker-probe。")
            }
        }
        print("Lifecycle check passed. qcdocker-probe is stopped and retained for later app testing.")
    }

    private func currentTarget() async throws -> ManagedContainer {
        let matches = try await list().filter { $0.name == target.name }
        guard matches.count == 1, let current = matches.first,
              current.id == target.id, current.image == target.image else {
            throw ProbeFailure(message: "测试容器已消失或身份发生变化，已停止后续写入。")
        }
        return current
    }

    private static func isStopped(_ container: ManagedContainer) -> Bool {
        ["stopped", "exited", "created"].contains(container.state)
    }

    private static func startTime(_ container: ManagedContainer) -> Date? {
        guard let value = container.startedAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: value)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: value)
        }
        return date.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }
}
