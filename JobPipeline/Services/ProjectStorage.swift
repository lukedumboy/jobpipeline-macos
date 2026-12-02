import Foundation
import CryptoKit
import Darwin

/// Resolves the SQLite marker required to open a runtime project.
enum ProjectStorage {
    static let markerFileName = "storage.json"

    /// Stages a new database in the destination and publishes it only after validation.
    static func initialize(rootURL: URL, openProject: () throws -> Void) throws {
        let files = FileManager.default
        let rootPath = rootURL.path(percentEncoded: false)
        let createdRoot: Bool
        do {
            let attributes = try files.attributesOfItem(atPath: rootPath)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw ProjectError.storageConfiguration(String(localized: "error.workspace.realDirectory"))
            }
            createdRoot = false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            try files.createDirectory(at: rootURL, withIntermediateDirectories: false)
            createdRoot = true
        }

        var opened = false
        defer {
            if createdRoot && !opened { _ = Darwin.rmdir(rootPath) }
        }
        guard try files.contentsOfDirectory(atPath: rootPath).isEmpty else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.directoryNotEmpty"))
        }

        let configuration = SQLiteProjectStorageConfiguration.v1
        let staged = rootURL.appendingPathComponent(".jobpipeline-create-\(UUID().uuidString)", isDirectory: true)
        let published = rootURL.appendingPathComponent("data", isDirectory: true)
        try files.createDirectory(at: staged, withIntermediateDirectories: false)
        var cleanupDirectory = staged
        defer {
            if !opened { removeInitializationFiles(in: cleanupDirectory, configuration: configuration) }
        }

        try initializeDatabase(at: staged.appendingPathComponent(configuration.databaseFile))
        let markerData = try JSONEncoder().encode(configuration)
        try markerData.write(to: staged.appendingPathComponent(markerFileName), options: [.withoutOverwriting])
        guard try files.contentsOfDirectory(atPath: rootPath) == [staged.lastPathComponent] else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.destinationChanged"))
        }
        try files.moveItem(at: staged, to: published)
        cleanupDirectory = published

        try openProject()
        opened = true
    }

    private static func initializeDatabase(at url: URL) throws {
        let database = try ProjectDatabase(url: url, createIfMissing: true)
        defer { try? database.close() }
        // This database was just created in our staging directory and has no history to back up.
        try database.migrate(backupSharedPostings: false)
        try database.checkIntegrity()
        try database.close()
    }

    private static func removeInitializationFiles(in directory: URL, configuration: SQLiteProjectStorageConfiguration) {
        let database = configuration.databaseFile
        for name in [markerFileName, database, "\(database)-wal", "\(database)-shm", "\(database)-journal"] {
            let path = directory.appendingPathComponent(name).path(percentEncoded: false)
            _ = Darwin.unlink(path)
        }
        _ = Darwin.rmdir(directory.path(percentEncoded: false))
    }

    static func resolve(rootURL: URL) throws -> SQLiteProjectStorageConfiguration {
        let markerURL = rootURL.appendingPathComponent("data/\(markerFileName)")
        guard FileManager.default.fileExists(atPath: markerURL.path(percentEncoded: false)) else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.markerMissing"))
        }
        let data: Data
        do {
            data = try Data(contentsOf: markerURL)
        } catch {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.markerUnreadable", defaultValue: "Could not read data/\(markerFileName)."))
        }
        let configuration: SQLiteProjectStorageConfiguration
        do {
            configuration = try JSONDecoder().decode(SQLiteProjectStorageConfiguration.self, from: data)
        } catch {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.markerInvalid", defaultValue: "The format of data/\(markerFileName) is invalid."))
        }
        guard configuration.storageFormat == "sqlite" else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.format", defaultValue: "Unsupported storage_format: \(configuration.storageFormat)"))
        }
        guard configuration.storageSchemaVersion == 1 else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.version", defaultValue: "Unsupported SQLite storage_schema_version: \(configuration.storageSchemaVersion)"))
        }
        guard configuration.databaseFile == "jobpipeline.sqlite" else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.databaseName"))
        }
        let databaseURL = rootURL.appendingPathComponent("data/\(configuration.databaseFile)")
        guard FileManager.default.fileExists(atPath: databaseURL.path(percentEncoded: false)) else {
            throw ProjectError.storageConfiguration(String(localized: "error.workspace.databaseMissing", defaultValue: "The SQLite project is missing data/\(configuration.databaseFile)."))
        }
        return configuration
    }
}

/// On-disk marker stored at `data/storage.json`. Its intentionally fixed
/// database name prevents a marker from selecting arbitrary files outside the
/// project's data directory.
struct SQLiteProjectStorageConfiguration: Codable, Equatable {
    let storageFormat: String
    let storageSchemaVersion: Int
    let databaseFile: String

    enum CodingKeys: String, CodingKey {
        case storageFormat = "storage_format"
        case storageSchemaVersion = "storage_schema_version"
        case databaseFile = "database_file"
    }

    static let v1 = SQLiteProjectStorageConfiguration(
        storageFormat: "sqlite",
        storageSchemaVersion: 1,
        databaseFile: "jobpipeline.sqlite"
    )
}

/// Non-sensitive, stable-for-a-project-process identity used by MCP optimistic
/// concurrency checks. It intentionally never exposes the project path.
enum ProjectIdentity {
    nonisolated static func identifier(for rootURL: URL) -> String {
        let digest = SHA256.hash(data: Data(rootURL.standardizedFileURL.path.utf8))
        return "project_" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
