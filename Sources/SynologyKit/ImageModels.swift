import Foundation

// Independent protocol models from the MIT sources recorded in
// docs/SYNOLOGY-IMAGE-INTERFACES.md; no UI-reference source is copied.
public struct SynologyImage: Sendable, Codable, Equatable {
    public let id: String
    public let repository: String
    public let tags: [String]
    public let size: Int64?
    public let created: Int64?

    public init(id: String, repository: String, tags: [String], size: Int64? = nil, created: Int64? = nil) {
        self.id = id
        self.repository = repository
        self.tags = tags
        self.size = size
        self.created = created
    }
}

public struct SynologyImagePullTask: Sendable, Codable, Equatable {
    public let taskID: String

    public init(taskID: String) { self.taskID = taskID }
    private enum CodingKeys: String, CodingKey { case taskID = "task_id" }
}

public enum SynologyImagePullStatus: String, Sendable, Codable, Equatable {
    case running, finished, failed
}

struct ImageListResponse: Decodable {
    let images: [SynologyImage]
}

struct ImagePullStatusResponse: Decodable {
    let status: SynologyImagePullStatus
    private enum CodingKeys: String, CodingKey { case finished, error, errors }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let error = try fields.decodeIfPresent(PullErrorValue.self, forKey: .error)
        let errors = try fields.decodeIfPresent(PullErrorValue.self, forKey: .errors)
        // DSM can report a task error inside a successful WebAPI envelope.
        // Failure takes precedence even when the task is marked finished.
        if error?.isPresent == true || errors?.isPresent == true {
            status = .failed
        } else {
            status = try fields.decode(Bool.self, forKey: .finished) ? .finished : .running
        }
    }
}

// The upstream adapter checks whether error/errors contain a non-empty JSON value.
// Keep only that signal: raw daemon errors can contain internal URLs or credentials.
private struct PullErrorValue: Decodable {
    let isPresent: Bool

    init(from decoder: any Decoder) throws {
        let field = try decoder.singleValueContainer()
        if field.decodeNil() { isPresent = false }
        else if let value = try? field.decode(Bool.self) { isPresent = value }
        else if let value = try? field.decode(Double.self) { isPresent = value != 0 }
        else if let value = try? field.decode(String.self) { isPresent = !value.isEmpty }
        else if let value = try? field.decode([PullErrorValue].self) { isPresent = !value.isEmpty }
        else { isPresent = !(try field.decode([String: PullErrorValue].self)).isEmpty }
    }
}
