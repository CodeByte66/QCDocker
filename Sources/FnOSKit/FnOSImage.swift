import Foundation
import CoreFoundation

public struct FnOSImage: Sendable, Equatable, Identifiable {
    public let id: String
    public let repoTags: [String]
    public let sizeBytes: Int64?
    /// Raw server value; its unit is not inferred from the number of digits.
    public let created: Int64?
}

public struct FnOSRegistryRepository: Sendable, Equatable {
    public let slug: String
    public let shortDescription: String?
    public let starCount: Int?
    public let pullCount: String?
}

public struct FnOSRegistryPage: Sendable, Equatable {
    public let total: Int
    public let repositories: [FnOSRegistryRepository]
}

public struct FnOSImageDownload: Sendable, Equatable {
    public let name: String
    public let id: String?
    public let action: Int
    public let status: Int
    public let currentBytes: Int64?
    public let totalBytes: Int64?
}

/// Acknowledges task creation only. It is not evidence that an image was downloaded.
public struct FnOSImagePullRequest: Sendable, Equatable {
    public let repository: String
    public let tag: String
    public var reference: String { repository + ":" + tag }
}

public enum FnOSImagePullStatus: Sendable, Equatable {
    case pending
    case downloading(FnOSImageDownload)
    case failed(FnOSImageDownload)
    case unknown(FnOSImageDownload)
    /// The requested reference was found by a fresh imageList query.
    case available(FnOSImage)
}

enum FnOSImageDecoder {
    // Native fn-ui normalizes the initial character and underscore/hyphen word boundaries.
    // Apply that protocol transformation to field names, while rejecting ambiguous collisions.
    static func fields(_ row: [String: Any]) throws -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in row {
            let characters = Array(key.prefix(1).lowercased() + key.dropFirst())
            var name = "", index = 0
            let wordCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
            while index < characters.count {
                let character = characters[index]
                if (character == "_" || character == "-"), index + 1 < characters.count,
                   wordCharacters.contains(characters[index + 1]) {
                    name += String(characters[index + 1]).uppercased()
                    index += 2
                } else {
                    name.append(character)
                    index += 1
                }
            }
            guard result[name] == nil else { throw FnOSError.invalidResponse }
            result[name] = value
        }
        return result
    }

    static func images(_ response: [String: Any]) throws -> [FnOSImage] {
        guard let rows = response["rsp"] as? [[String: Any]] else { throw FnOSError.invalidResponse }
        return try rows.map { row in
            let values = try fields(row)
            guard let id = values["id"] as? String, !id.isEmpty else { throw FnOSError.invalidResponse }
            let tags: [String]
            if values["repoTags"] == nil || values["repoTags"] is NSNull { tags = [] }
            else if let list = values["repoTags"] as? [String] { tags = list }
            else { throw FnOSError.invalidResponse }
            return FnOSImage(id: id, repoTags: tags,
                             sizeBytes: try integer(values["size"]), created: try integer(values["created"]))
        }
    }

    static func repositories(_ response: [String: Any]) throws -> FnOSRegistryPage {
        guard let payload = response["rsp"] as? [String: Any] else { throw FnOSError.invalidResponse }
        let values = try fields(payload)
        guard let total = try integer(values["count"]),
              let count = Int(exactly: total),
              let summaries = values["summaries"] as? [[String: Any]] else { throw FnOSError.invalidResponse }
        let repositories = try summaries.map(repository)
        return FnOSRegistryPage(total: count, repositories: repositories)
    }

    private static func repository(_ row: [String: Any]) throws -> FnOSRegistryRepository {
        let fields = try fields(row)
        guard let slug = fields["slug"] as? String, !slug.isEmpty else { throw FnOSError.invalidResponse }
        return FnOSRegistryRepository(slug: slug, shortDescription: try string(fields["shortDescription"]),
                                      starCount: try integer(fields["starCount"]).flatMap(Int.init(exactly:)),
                                      pullCount: try countLabel(fields["pullCount"]))
    }

    /// Only fixed protocol field names, types, array sizes and row offsets; never response values or dynamic keys.
    static func registryShape(_ response: [String: Any]) -> String {
        func type(_ value: Any?) -> String {
            guard let value else { return "missing" }
            if value is NSNull { return "null" }
            if let string = value as? String { return string.isEmpty ? "empty-string" : "string" }
            if let array = value as? [Any] { return "array(\(array.count))" }
            if value is [String: Any] { return "object" }
            if let number = value as? NSNumber {
                return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number"
            }
            return "other"
        }
        var parts = ["reqid", "result", "rsp", "data"].map { "\($0)=\(type(response[$0]))" }
        guard let payload = response["rsp"] as? [String: Any] else { return parts.joined(separator: "; ") }
        guard let normalized = try? fields(payload) else {
            return (parts + ["rsp=normalized-key-collision"]).joined(separator: "; ")
        }
        parts += ["count", "summaries"].map { "rsp.\($0)=\(type(normalized[$0]))" }
        if let rows = normalized["summaries"] as? [Any] {
            let invalid = rows.firstIndex { value in
                guard let row = value as? [String: Any] else { return true }
                return (try? repository(row)) == nil
            }
            var indices = Array(rows.indices.prefix(3))
            if let invalid, !indices.contains(invalid) { indices.append(invalid) }
            if let invalid { parts.append("first-invalid-row=\(invalid)") }
            for index in indices {
                let prefix = "summaries[\(index)]"
                guard let row = rows[index] as? [String: Any] else {
                    parts.append("\(prefix)=\(type(rows[index]))")
                    continue
                }
                guard let fields = try? fields(row) else {
                    parts.append("\(prefix)=normalized-key-collision")
                    continue
                }
                parts += ["slug", "shortDescription", "starCount", "pullCount"].map { "\(prefix).\($0)=\(type(fields[$0]))" }
            }
        }
        return parts.joined(separator: "; ")
    }

    static func tags(_ response: [String: Any]) throws -> [String] {
        guard let payload = response["rsp"] as? [String: Any], let tags = payload["tags"] as? [String],
              tags.allSatisfy({ !$0.isEmpty }) else { throw FnOSError.invalidResponse }
        return tags
    }

    static func downloads(_ response: [String: Any]) throws -> [FnOSImageDownload] {
        if response["rsp"] == nil || response["rsp"] is NSNull { return [] }
        guard let rows = response["rsp"] as? [[String: Any]] else { throw FnOSError.invalidResponse }
        return try rows.map { row in
            guard let name = row["name"] as? String, !name.isEmpty,
                  let action = try integer(row["action"]), let actionValue = Int(exactly: action),
                  let status = try integer(row["status"], allowNegative: true), let statusValue = Int(exactly: status) else {
                throw FnOSError.invalidResponse
            }
            return FnOSImageDownload(name: name, id: try string(row["id"]), action: actionValue,
                                     status: statusValue, currentBytes: try integer(row["current"]),
                                     totalBytes: try integer(row["total"]))
        }
    }

    private static func string(_ value: Any?) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let string = value as? String else { throw FnOSError.invalidResponse }
        return string
    }

    private static func countLabel(_ value: Any?) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let label = value as? String {
            guard !label.isEmpty, label.utf8.count <= 32,
                  label.rangeOfCharacter(from: .controlCharacters) == nil else { throw FnOSError.invalidResponse }
            return label
        }
        return try integer(value).map(String.init)
    }

    private static func integer(_ value: Any?, allowNegative: Bool = false) throws -> Int64? {
        guard let value, !(value is NSNull) else { return nil }
        // JSONDecoder rejects Bool, strings, fractions, and out-of-range numbers.
        let data = try JSONSerialization.data(withJSONObject: [value])
        guard let number = try? JSONDecoder().decode([Int64].self, from: data).first,
              allowNegative || number >= 0 else { throw FnOSError.invalidResponse }
        return number
    }

    static func validRepository(_ value: String) -> Bool {
        // Public repositories, optionally with a registry host and port. No tags, digests, URLs or credentials.
        value.range(of: #"^(?:[a-z0-9]+(?:[.-][a-z0-9]+)*(?::[0-9]+)?/)?[a-z0-9]+(?:(?:[._]|__|[-]+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:[._]|__|[-]+)[a-z0-9]+)*)*\z"#, options: .regularExpression) != nil && value.utf8.count <= 255
    }

    static func validTag(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z"#, options: .regularExpression) != nil
    }
}
