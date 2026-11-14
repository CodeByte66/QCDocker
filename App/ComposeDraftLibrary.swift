import Foundation
import QCCore

@MainActor
struct ComposeDraftLibrary {
    struct Entry: Codable, Equatable, Identifiable {
        let id: UUID
        let name: String
        let yaml: String
    }

    private static let maximumBytes = 8 * 1_024 * 1_024
    private let directory: URL
    private var file: URL { directory.appending(path: "library.plist") }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "ComposeDrafts", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func load() throws -> [Entry] {
        var data = Data()
        do {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw LibraryError.unreadable
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            while data.count <= Self.maximumBytes,
                  let chunk = try handle.read(upToCount: min(64 * 1_024, Self.maximumBytes + 1 - data.count)),
                  !chunk.isEmpty {
                data.append(chunk)
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(error.code) {
            return []
        } catch {
            throw LibraryError.unreadable
        }

        guard data.count <= Self.maximumBytes,
              let entries = try? PropertyListDecoder().decode([Entry].self, from: data),
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map { Self.nameKey($0.name) }).count == entries.count,
              entries.allSatisfy({ $0.name == Self.normalizedName($0.name) && Self.isValidYAML($0.yaml) }) else {
            throw LibraryError.unreadable
        }
        return entries
    }

    @discardableResult
    func save(name: String, yaml: String, replacing id: UUID? = nil) throws -> Entry {
        guard let name = Self.normalizedName(name) else { throw LibraryError.invalidName }
        guard Self.isValidYAML(yaml) else { throw LibraryError.invalidYAML }

        var entries = try load()
        if let id {
            guard let index = entries.firstIndex(where: { $0.id == id }) else { throw LibraryError.missing }
            entries.remove(at: index)
        }
        guard !entries.contains(where: { Self.nameKey($0.name) == Self.nameKey(name) }) else {
            throw LibraryError.duplicateName
        }
        let entry = Entry(id: id ?? UUID(), name: name, yaml: yaml)
        entries.insert(entry, at: 0)
        try write(entries)
        return entry
    }

    func remove(id: UUID) throws {
        var entries = try load()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw LibraryError.missing }
        entries.remove(at: index)
        try write(entries)
    }

    private func write(_ entries: [Entry]) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(entries) else { throw LibraryError.writeFailed }
        guard data.count <= Self.maximumBytes else { throw LibraryError.libraryFull }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try folder.setResourceValues(resources)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            throw LibraryError.writeFailed
        }
    }

    private static func normalizedName(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.count), name.utf8.count <= 320,
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        return name
    }

    private static func nameKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func isValidYAML(_ yaml: String) -> Bool {
        yaml.utf8.count <= ComposeDeployment.maximumYAMLBytes && !yaml.contains("\0") &&
            !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private enum LibraryError: LocalizedError {
        case invalidName, invalidYAML, duplicateName, missing, unreadable, libraryFull, writeFailed

        var errorDescription: String? {
            switch self {
            case .invalidName: "请输入 1 至 80 字的草稿名称，名称须为单行文本。"
            case .invalidYAML: "请输入非空的 Compose YAML，大小不能超过 1 MiB。"
            case .duplicateName: "已有同名草稿，请使用其他名称。"
            case .missing: "该草稿已移除，请重新打开草稿库。"
            case .unreadable: "无法读取本机草稿库。请解锁设备后重试。"
            case .libraryFull: "草稿库已达到 8 MiB，请导出并移除部分草稿后再保存。"
            case .writeFailed: "未能修改本机草稿库，请检查设备存储后重试。"
            }
        }
    }
}
