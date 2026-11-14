import Foundation

/// A project snapshot. The stored config path can disambiguate the name within a session.
public struct FnOSProject: Sendable, Equatable, Decodable {
    public let name: String
    public let status: String
    public let totalContainers: Int
    public let runningContainers: Int?
    public let exitedContainers: Int?
    public let configFile: String?

    private enum CodingKeys: String, CodingKey {
        case name = "Name", status = "Status", containers = "Containers", configFile = "ConfigFiles"
    }
    private enum CountKeys: String, CodingKey { case total, running, exited }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        status = try fields.decode(String.self, forKey: .status)
        configFile = try fields.decodeIfPresent(String.self, forKey: .configFile)
        // A registered project can have no container counters until its first build.
        if status == "created" {
            let unbuilt = try !fields.contains(.containers) || fields.decodeNil(forKey: .containers)
            if unbuilt {
                totalContainers = 0
                runningContainers = nil
                exitedContainers = nil
                return
            }
        }
        let counts = try fields.nestedContainer(keyedBy: CountKeys.self, forKey: .containers)
        totalContainers = try counts.decode(Int.self, forKey: .total)
        // Omission means unknown; a present null or incorrectly typed count is malformed.
        runningContainers = counts.contains(.running) ? try counts.decode(Int.self, forKey: .running) : nil
        exitedContainers = counts.contains(.exited) ? try counts.decode(Int.self, forKey: .exited) : nil
    }
}
