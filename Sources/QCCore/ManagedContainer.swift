import Foundation

public struct ManagedContainer: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let image: String
    public let state: String
    public let startedAt: String?

    public init(id: String, name: String, image: String, state: String, startedAt: String? = nil) {
        self.id = id
        self.name = name
        self.image = image
        self.state = state
        self.startedAt = startedAt
    }
}

public struct ManagedContainerConfiguration: Sendable, Equatable {
    public let ports: [ContainerPortMapping]?
    public let mounts: [ContainerMount]?

    public init(ports: [ContainerPortMapping]?, mounts: [ContainerMount]?) {
        self.ports = ports
        self.mounts = mounts
    }
}

public struct ContainerPortMapping: Sendable, Equatable {
    public let containerPort: String
    public let hostPort: String?
    public let hostAddress: String?
    public let transport: String?

    public init(containerPort: String, hostPort: String? = nil, hostAddress: String? = nil, transport: String? = nil) {
        self.containerPort = containerPort
        self.hostPort = hostPort
        self.hostAddress = hostAddress
        self.transport = transport
    }
}

public struct ContainerMount: Sendable, Equatable {
    public let source: String
    public let destination: String
    public let readOnly: Bool?

    public init(source: String, destination: String, readOnly: Bool? = nil) {
        self.source = source
        self.destination = destination
        self.readOnly = readOnly
    }
}

public enum ContainerAction: String, CaseIterable, Codable, Sendable {
    case start, stop, restart
}

public enum ComposeProjectAction: String, CaseIterable, Sendable {
    case start, stop
}
