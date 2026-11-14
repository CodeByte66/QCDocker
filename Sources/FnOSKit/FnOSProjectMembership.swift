import Foundation
import QCCore

enum FnOSProjectMembership {
    static func canonicalPath(_ value: String) -> String? {
        guard !value.isEmpty, !value.contains("\\"),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let relative = value.hasPrefix("/") ? String(value.dropFirst()) : value
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let absolute = "/" + relative
        return FnOSComposeUpload.isVolumePath(absolute) ? absolute : value
    }

    static func verify(_ projects: [FnOSProject], name: String, path: String) throws -> FnOSProject {
        let matches = projects.filter { $0.name == name }
        guard matches.count == 1, let project = matches.first,
              let stored = project.configFile.flatMap(canonicalPath),
              stored.utf8.elementsEqual(path.utf8) else { throw FnOSError.composeProjectChanged }
        return project
    }

    static func decode(_ response: [String: Any], name: String) throws -> [ManagedContainer] {
        // The native roster query uses a single response and displays absent/null rsp as empty.
        if response["rsp"] == nil || response["rsp"] is NSNull { return [] }
        guard let rows = response["rsp"] as? [[String: Any]] else { throw FnOSError.invalidResponse }
        var ids: Set<String> = []
        return try rows.map { row in
            let names = row["Names"] ?? row["names"]
            let rawName = (names as? [String])?.first ?? names as? String ?? (row["Name"] ?? row["name"]) as? String
            guard let id = (row["Id"] ?? row["id"]) as? String, !id.isEmpty, ids.insert(id).inserted,
                  let containerName = rawName, !containerName.isEmpty, containerName != "/",
                  let state = (row["State"] ?? row["state"]) as? String, !state.isEmpty else {
                throw FnOSError.invalidResponse
            }
            if let labels = (row["Labels"] ?? row["labels"]) as? [String: Any],
               let projectLabel = labels["com.docker.compose.project"],
               projectLabel as? String != name { throw FnOSError.composeProjectChanged }
            let displayName = containerName.hasPrefix("/") ? String(containerName.dropFirst()) : containerName
            let image = (row["Image"] ?? row["image"]) as? String ?? ""
            return ManagedContainer(id: id, name: displayName, image: image, state: state)
        }
    }
}
