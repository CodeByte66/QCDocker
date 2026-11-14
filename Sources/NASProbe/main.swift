import Foundation
import Darwin
import QCCore
import SynologyKit
import FnOSKit

// Credentials are read interactively, never accepted as process arguments.
@main
struct NASProbe {
    static func validArguments(_ arguments: [String]) -> Bool {
        guard arguments.count >= 2, ["synology", "fnos"].contains(arguments[0]),
              arguments.dropFirst(2).allSatisfy({ ["--allow-http", "--otp", "--test-container", "--inspect-readonly"].contains($0) }) else { return false }
        let write = arguments.contains("--test-container")
        let inspect = arguments.contains("--inspect-readonly")
        return !(write && inspect) && (!write || arguments[0] == "synology")
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard validArguments(arguments), let endpoint = URL(string: arguments[1]) else {
            print("Usage: nas-probe <synology|fnos> <https://nas:port> [--allow-http] [--otp] [--test-container | --inspect-readonly]")
            print("Default: read-only login, list, logout. Password is entered securely.")
            print("Synology --test-container: confirm locally, then exercise the stopped qcdocker-probe container.")
            print("--inspect-readonly: read project list; Synology also reads qcdocker-probe log metadata. No writes or log text output.")
            exit(2)
        }
        print("NAS username: ", terminator: "")
        guard let username = readLine(), !username.isEmpty,
              let secret = getpass("NAS password: ") else { return }
        let password = String(cString: secret)
        memset(secret, 0, strlen(secret))
        var otp: String?
        if arguments.contains("--otp"), let code = getpass("One-time code: ") {
            otp = String(cString: code)
            memset(code, 0, strlen(code))
        }
        do {
            let containers: [ManagedContainer]
            if arguments[0] == "synology" {
                let client = SynologyClient(endpoint: endpoint, allowInsecureHTTP: arguments.contains("--allow-http"))
                try await client.login(username: username, password: password, otp: otp)
                do {
                    containers = try await client.containers()
                    if arguments.contains("--inspect-readonly") {
                        let projects = try await client.projects()
                        print("Project list decoded: \(projects.count) project(s). No configuration was requested.")
                        guard containers.filter({ $0.name == "qcdocker-probe" }).count == 1 else {
                            throw ProbeFailure(message: "日志验证需要唯一的专用测试容器 qcdocker-probe；未读取其他容器日志。")
                        }
                        let page = try await client.logs(containerName: "qcdocker-probe")
                        print("Test container logs decoded: \(page.logs.count) entry(s), reported total \(page.total). Log text is not printed.")
                    }
                    if arguments.contains("--test-container") {
                        guard let target = containers.first(where: { $0.name == "qcdocker-probe" }) else {
                            throw ProbeFailure(message: "请先在 Container Manager 中创建并停止专用测试容器 qcdocker-probe，再运行本命令。")
                        }
                        print("专用测试容器：\(target.name) | \(target.image) | \(target.state) | ID \(target.id)")
                        print("将执行：启动 → 停止 → 启动 → 重启 → 停止；结束后保留容器。")
                        print("请核对它没有业务数据。输入 TEST qcdocker-probe 才继续：", terminator: "")
                        guard readLine() == "TEST qcdocker-probe" else {
                            try await client.logout()
                            print("已取消，未执行容器写入。")
                            return
                        }
                        do {
                            try await ContainerLifecycleCheck(target: target,
                                list: { try await client.containers() },
                                perform: { try await client.perform($0, on: $1) }).run()
                        } catch {
                            print("测试中断：请在 Safari 中核对 qcdocker-probe 的实际状态。不会自动重发或删除容器。")
                            throw error
                        }
                    }
                }
                catch { try? await client.logout(); throw error }
                try await client.logout()
            } else {
                let client = FnOSClient(endpoint: endpoint, allowInsecureHTTP: arguments.contains("--allow-http"))
                try await client.login(username: username, password: password, otp: otp)
                do {
                    containers = try await client.containers()
                    if arguments.contains("--inspect-readonly") {
                        let projects = try await client.projects()
                        print("Compose list decoded: \(projects.count) project(s). No configuration was requested.")
                        print("FnOS container logs were not checked in this mode. Use the app to read them.")
                    }
                }
                catch { try? await client.logout(); throw error }
                try await client.logout()
            }
            if arguments.contains("--inspect-readonly") {
                print("Read-only queries completed and connection closed. Empty results do not verify non-empty response compatibility.")
            }
            if !arguments.contains("--test-container") && !arguments.contains("--inspect-readonly") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(containers), as: UTF8.self))
            }
        } catch {
            print("Probe failed: \(error.localizedDescription)")
            exit(1)
        }
    }
}
