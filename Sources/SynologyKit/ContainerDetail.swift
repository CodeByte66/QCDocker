import Foundation
import QCCore

// DSM get can wrap the Docker inspect record under details. Only decode the fields used by the app.
struct SynologyContainerDetail: Decodable {
    let name: String?
    let configuration: ManagedContainerConfiguration

    private enum Field: String, CodingKey {
        case details, name, dockerName = "Name", hostConfig = "HostConfig", networkSettings = "NetworkSettings"
        case ports, mounts = "Mounts", volumes
    }

    init(from decoder: Decoder) throws {
        let payload = try decoder.container(keyedBy: Field.self)
        let fields = payload.contains(.details)
            ? try payload.nestedContainer(keyedBy: Field.self, forKey: .details) : payload
        name = try fields.decodeIfPresent(String.self, forKey: .dockerName)
            ?? fields.decodeIfPresent(String.self, forKey: .name)

        let ports: [ContainerPortMapping]?
        if let configured = try fields.decodeIfPresent(HostConfig.self, forKey: .hostConfig)?.portBindings {
            ports = try Self.portMappings(configured)
        } else if let reported = try fields.decodeIfPresent([ReportedPort].self, forKey: .ports) {
            ports = reported.map(\.mapping)
        } else {
            ports = try fields.decodeIfPresent(NetworkSettings.self, forKey: .networkSettings)?.ports.map(Self.portMappings)
        }
        let mounts = try fields.decodeIfPresent([Mount].self, forKey: .mounts)
            ?? fields.decodeIfPresent([Mount].self, forKey: .volumes)
        configuration = ManagedContainerConfiguration(ports: ports, mounts: mounts?.compactMap(\.mapping))
    }

    private struct HostConfig: Decodable {
        let portBindings: [String: [PortBinding]?]?
        enum CodingKeys: String, CodingKey { case portBindings = "PortBindings" }
    }

    private struct NetworkSettings: Decodable {
        let ports: [String: [PortBinding]?]?
        enum CodingKeys: String, CodingKey { case ports = "Ports" }
    }

    private struct PortBinding: Decodable {
        let hostAddress: String?
        let hostPort: String
        enum CodingKeys: String, CodingKey { case hostAddress = "HostIp", hostPort = "HostPort" }
    }

    private static func portMappings(_ bindings: [String: [PortBinding]?]) throws -> [ContainerPortMapping] {
        try bindings.sorted { $0.key < $1.key }.flatMap { key, rows in
            let parts = key.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let number = UInt16(parts[0]), number > 0, !parts[1].isEmpty else {
                throw SynologyError.malformedResponse
            }
            let transport = String(parts[1])
            let containerPort = String(number)
            guard let rows, !rows.isEmpty else {
                return [ContainerPortMapping(containerPort: containerPort, transport: transport)]
            }
            return try rows.map { row in
                let hostPort = row.hostPort.isEmpty || row.hostPort == "0" ? nil : row.hostPort
                if let hostPort {
                    let range = hostPort.split(separator: "-", omittingEmptySubsequences: false)
                    guard let first = range.first.flatMap({ UInt16($0) }), let last = range.last.flatMap({ UInt16($0) }),
                          range.count <= 2, first > 0, last >= first else { throw SynologyError.malformedResponse }
                }
                return ContainerPortMapping(containerPort: containerPort, hostPort: hostPort,
                                            hostAddress: row.hostAddress == "" ? nil : row.hostAddress,
                                            transport: transport)
            }
        }
    }

    private struct ReportedPort: Decodable {
        let mapping: ContainerPortMapping

        private enum Field: String, CodingKey {
            case containerPort = "container_port", privatePort = "private_port", hostPort = "host_port", publicPort = "public_port", type
        }

        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: Field.self)
            let containerPort = try row.decodeIfPresent(UInt16.self, forKey: .containerPort) ?? row.decode(UInt16.self, forKey: .privatePort)
            let hostPort = try row.decodeIfPresent(UInt16.self, forKey: .hostPort) ?? row.decodeIfPresent(UInt16.self, forKey: .publicPort)
            let transport = try row.decodeIfPresent(String.self, forKey: .type)
            guard containerPort > 0, transport != "" else { throw SynologyError.malformedResponse }
            mapping = ContainerPortMapping(containerPort: String(containerPort),
                                           hostPort: hostPort.flatMap { $0 == 0 ? nil : String($0) }, transport: transport)
        }
    }

    private struct Mount: Decodable {
        let mapping: ContainerMount?

        private enum Field: String, CodingKey {
            case type = "Type", writable = "RW", dockerSource = "Source", dockerDestination = "Destination", dockerMode = "Mode"
            case source, destination, mode, hostPath = "host_volume_path", mountPoint = "mount_point"
        }

        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: Field.self)
            if let type = try row.decodeIfPresent(String.self, forKey: .type), type != "bind" {
                mapping = nil
                return
            }
            let source = try row.decodeIfPresent(String.self, forKey: .dockerSource)
                ?? row.decodeIfPresent(String.self, forKey: .source) ?? row.decode(String.self, forKey: .hostPath)
            let destination = try row.decodeIfPresent(String.self, forKey: .dockerDestination)
                ?? row.decodeIfPresent(String.self, forKey: .destination) ?? row.decode(String.self, forKey: .mountPoint)
            guard source.hasPrefix("/"), destination.hasPrefix("/") else { throw SynologyError.malformedResponse }
            let mode = try row.decodeIfPresent(String.self, forKey: .dockerMode) ?? row.decodeIfPresent(String.self, forKey: .mode)
            let readOnly = try row.decodeIfPresent(Bool.self, forKey: .writable).map { !$0 }
                ?? mode?.split(separator: ",").compactMap { $0 == "ro" ? true : ($0 == "rw" ? false : nil) }.first
            mapping = ContainerMount(source: source, destination: destination, readOnly: readOnly)
        }
    }
}
