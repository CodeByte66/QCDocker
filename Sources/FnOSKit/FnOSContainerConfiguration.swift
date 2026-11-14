import Foundation
import QCCore

// The native Docker editor reads HostConfig.PortBindings and Mounts from the inspect rsp.
enum FnOSContainerConfiguration {
    static func decode(_ response: [String: Any], matching id: String) throws -> ManagedContainerConfiguration {
        guard let payload = response["rsp"] as? [String: Any], payload["Id"] as? String == id else {
            throw FnOSError.invalidResponse
        }
        let projection = payload.filter { ["HostConfig", "Mounts"].contains($0.key) }
        let detail: Detail
        do {
            detail = try JSONDecoder().decode(Detail.self, from: JSONSerialization.data(withJSONObject: projection))
        } catch {
            throw FnOSError.invalidResponse
        }
        let ports = try detail.hostConfig?.portBindings.map { bindings in
            try bindings.sorted { $0.key < $1.key }.flatMap { try portMappings($0.key, bindings: $0.value ?? []) }
        }
        let mounts = try detail.mounts?.compactMap { mount -> ContainerMount? in
            if let type = mount.type, type != "bind" { return nil }
            guard let source = mount.source, source.hasPrefix("/"), mount.destination.hasPrefix("/") else {
                if mount.type == nil { return nil }
                throw FnOSError.invalidResponse
            }
            return ContainerMount(source: source, destination: mount.destination, readOnly: mount.writable.map { !$0 })
        }
        return ManagedContainerConfiguration(ports: ports, mounts: mounts)
    }

    private static func portMappings(_ key: String, bindings: [Binding]) throws -> [ContainerPortMapping] {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let port = parts.first, let number = UInt16(port), number > 0,
              let transport = parts.count == 2 ? parts.last.map(String.init) : "tcp", !transport.isEmpty else {
            throw FnOSError.invalidResponse
        }
        return try bindings.map { binding in
            let hostPort = binding.hostPort.flatMap { $0.isEmpty ? nil : $0 }
            if let hostPort, UInt16(hostPort) == nil { throw FnOSError.invalidResponse }
            let hostAddress = binding.hostIP.flatMap { $0.isEmpty ? nil : $0 }
            return ContainerPortMapping(containerPort: String(port), hostPort: hostPort, hostAddress: hostAddress, transport: transport)
        }
    }

    private struct Detail: Decodable {
        let hostConfig: HostConfig?
        let mounts: [Mount]?

        enum CodingKeys: String, CodingKey { case hostConfig = "HostConfig", mounts = "Mounts" }
    }

    private struct HostConfig: Decodable {
        let portBindings: [String: [Binding]?]?

        enum CodingKeys: String, CodingKey { case portBindings = "PortBindings" }
    }

    private struct Binding: Decodable {
        let hostIP: String?
        let hostPort: String?

        enum CodingKeys: String, CodingKey { case hostIP = "HostIp", hostPort = "HostPort" }
    }

    private struct Mount: Decodable {
        let type: String?
        let source: String?
        let destination: String
        let writable: Bool?

        enum CodingKeys: String, CodingKey {
            case type = "Type", source = "Source", destination = "Destination", writable = "RW"
        }
    }
}
