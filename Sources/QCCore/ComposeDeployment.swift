import Foundation

public struct ComposeDeployment: Sendable, Equatable {
    public static let maximumYAMLBytes = 1_024 * 1_024

    public let name: String
    public let directory: String
    public let yaml: String

    public init(name: String, directory: String, yaml: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.range(of: #"\A[a-z0-9][a-z0-9_-]{0,62}\z"#, options: .regularExpression) != nil else {
            throw InputError.name
        }
        var directory = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        if directory.hasSuffix("/") { directory.removeLast() }
        let components = directory.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard directory.hasPrefix("/"), !components.isEmpty, directory.utf8.count <= 3_900,
              !directory.contains("\\"), directory.rangeOfCharacter(from: .controlCharacters) == nil,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else {
            throw InputError.directory
        }
        guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !yaml.contains("\0"),
              yaml.utf8.count <= Self.maximumYAMLBytes else { throw InputError.yaml }
        self.name = name
        self.directory = directory
        self.yaml = yaml
    }

    public var projectDirectory: String { directory + "/" + name }

    public enum InputError: LocalizedError {
        case name, directory, yaml

        public var errorDescription: String? {
            switch self {
            case .name: "项目名需以小写字母或数字开头，最多 63 个字符，可使用小写字母、数字、短横线和下划线。"
            case .directory: "请输入已存在的 NAS 父目录的绝对路径，不能使用系统根目录、. 或 ..。"
            case .yaml: "请输入非空的 Compose YAML，大小不能超过 1 MiB。"
            }
        }
    }
}
