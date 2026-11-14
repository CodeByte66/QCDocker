import Foundation

// Independent models of the MIT synodock and N4S4 protocol evidence documented in
// docs/SYNOLOGY-READONLY-INTERFACES.md. Keep raw timestamps and unknown stream/status values.
public struct ContainerLogEntry: Sendable, Codable, Equatable {
    public let created: String
    public let stream: String
    public let text: String
    public let docid: String?

    public init(created: String, stream: String, text: String, docid: String? = nil) {
        self.created = created
        self.stream = stream
        self.text = text
        self.docid = docid
    }
}

public struct ContainerLogPage: Sendable, Codable, Equatable {
    public let logs: [ContainerLogEntry]
    public let total: Int

    public init(logs: [ContainerLogEntry], total: Int) {
        self.logs = logs
        self.total = total
    }
}

public struct SynologyProject: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let status: String
    public let containerIds: [String]?

    public init(id: String, name: String, status: String, containerIds: [String]? = nil) {
        self.id = id
        self.name = name
        self.status = status
        self.containerIds = containerIds
    }
}
