import Foundation
import AppKit

enum ConfigurationStoreError: LocalizedError {
    case missing
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .missing:
            return "还没有配置文件。添加一条映射后会自动保存。"
        case .unreadable(let message):
            return "配置文件无法读取：\(message)"
        }
    }
}

enum ConfigurationStore {
    enum WriteCondition {
        case unconditional
        case unchanged(Data?)
    }

    static var directoryURL: URL { ConfigLocation.activeDirectory }
    static var fileURL: URL { directoryURL.appendingPathComponent("config.json") }
    static var legacyBackupURL: URL { directoryURL.appendingPathComponent("config.v1.backup.json") }

    static func load() throws -> (configuration: AppConfiguration, migrated: Bool, data: Data) {
        migrateLocalConfigIfNeeded()

        let directory = ConfigLocation.activeDirectory
        let url = directory.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigurationStoreError.missing
        }

        let data: Data
        do {
            data = try coordinatedRead(url)
        } catch {
            throw ConfigurationStoreError.unreadable(error.localizedDescription)
        }

        do {
            return try decodeWithLegacy(data)
        } catch {
            if ConfigLocation.isUsingICloud {
                let localURL = ConfigLocation.defaultDirectory.appendingPathComponent("config.json")
                if let localData = try? coordinatedRead(localURL),
                   let localResult = try? decodeWithLegacy(localData) {
                    ConfigLocation.fallbackToLocalForLaunch(reason: "iCloud 配置无法读取，已临时使用本机配置")
                    return localResult
                }
            }
            throw ConfigurationStoreError.unreadable("JSON 格式不正确")
        }
    }

    static func decode(_ data: Data) throws -> AppConfiguration {
        let decoder = JSONDecoder()
        if let configuration = try? decoder.decode(AppConfiguration.self, from: data),
           configuration.version <= AppConfiguration.currentVersion,
           Set(configuration.backends.map(\.id)).count == configuration.backends.count {
            return configuration
        }
        if let legacy = try? decoder.decode(LegacyConfiguration.self, from: data) {
            return AppConfiguration(backends: [legacy.migratedBackend]).sanitized()
        }
        throw ConfigurationStoreError.unreadable("JSON 格式不正确")
    }

    private static func decodeWithLegacy(_ data: Data) throws -> (configuration: AppConfiguration, migrated: Bool, data: Data) {
        let decoder = JSONDecoder()
        if let configuration = try? decoder.decode(AppConfiguration.self, from: data),
           configuration.version <= AppConfiguration.currentVersion,
           Set(configuration.backends.map(\.id)).count == configuration.backends.count {
            return (configuration, false, data)
        }
        if let legacy = try? decoder.decode(LegacyConfiguration.self, from: data) {
            let configuration = AppConfiguration(backends: [legacy.migratedBackend]).sanitized()
            try? backupLegacy(data)
            return (configuration, true, data)
        }
        throw ConfigurationStoreError.unreadable("JSON 格式不正确")
    }

    @discardableResult
    static func save(_ configuration: AppConfiguration, condition: WriteCondition = .unconditional) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(configuration)

        let manager = FileManager.default
        let directory = ConfigLocation.activeDirectory
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let url = directory.appendingPathComponent("config.json")
        try coordinatedWrite(data, to: url, condition: condition)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return data
    }

    static func currentData() -> Data? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? coordinatedRead(url)
    }

    static func revealInFinder() {
        let manager = FileManager.default
        if !manager.fileExists(atPath: directoryURL.path) {
            try? manager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(directoryURL)
    }

    private static func migrateLocalConfigIfNeeded() {
        guard ConfigLocation.isUsingICloud else { return }
        let manager = FileManager.default
        let target = fileURL
        let source = ConfigLocation.defaultDirectory.appendingPathComponent("config.json")
        guard manager.fileExists(atPath: source.path) else { return }

        guard !manager.fileExists(atPath: target.path) else { return }

        do {
            try manager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let data = try coordinatedRead(source)
            try coordinatedWrite(data, to: target, condition: .unchanged(nil))
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        } catch {
            ConfigLocation.fallbackToLocalForLaunch(reason: "无法写入 iCloud 配置，已临时使用本机配置")
        }
    }

    private static func backupLegacy(_ data: Data) throws {
        let manager = FileManager.default
        let url = legacyBackupURL
        guard !manager.fileExists(atPath: url.path) else { return }
        try coordinatedWrite(data, to: url, condition: .unchanged(nil))
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func coordinatedRead(_ url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ConfigurationStoreError.unreadable("无法读取文件") }
        return try result.get()
    }

    private static func coordinatedWrite(_ data: Data, to url: URL, condition: WriteCondition = .unconditional) throws {
        var coordinationError: NSError?
        var writeError: Error?
        let options: NSFileCoordinator.WritingOptions = FileManager.default.fileExists(atPath: url.path)
            ? .forReplacing
            : []
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { writeURL in
            do {
                if case let .unchanged(expected) = condition {
                    let current = FileManager.default.fileExists(atPath: writeURL.path)
                        ? try Data(contentsOf: writeURL) : nil
                    guard current == expected else {
                        throw BackendError.invalid("配置文件已在别处更改，请重新载入后再试")
                    }
                }
                try data.write(to: writeURL, options: [.atomic])
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }
}

/// Stage a new credential identity before publishing its reference. An older Mac that
/// sees either update first cannot accidentally use the new key with the old URL.
struct MappingCommit {
    let configuration: AppConfiguration
    let saved: Backend
    let retiredAccount: UUID?
    private let needsCredential: Bool

    init(current: AppConfiguration, candidate: Backend, key: String, oldKey: String) {
        var next = current
        var saved = candidate
        if let i = next.index(id: candidate.id) {
            let rotate = key != oldKey || !next.backends[i].hasSameDestination(as: candidate)
            retiredAccount = rotate ? candidate.id : nil
            if rotate { saved.id = UUID() }
            needsCredential = rotate && !key.isEmpty
            next.backends[i] = saved
        } else {
            retiredAccount = nil
            needsCredential = !key.isEmpty
            next.backends.append(saved)
        }
        next.mode = .parallel
        configuration = next
        self.saved = saved
    }

    func publish(writeCredential: (UUID) -> Bool, discardStaged: (UUID) -> Bool,
                 persist: (AppConfiguration) throws -> Data) throws -> Data {
        if needsCredential && !writeCredential(saved.id) {
            throw BackendError.invalid("iCloud 钥匙串写入失败。请检查钥匙串和同步设置后再保存。")
        }
        do {
            return try persist(configuration)
        } catch {
            if needsCredential && !discardStaged(saved.id) {
                throw BackendError.invalid("保存失败，原映射未变。新凭据未能从钥匙串移除。")
            }
            throw error
        }
    }
}
