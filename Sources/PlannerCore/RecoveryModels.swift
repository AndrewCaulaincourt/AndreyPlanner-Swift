import Foundation

/// Retention used by the managed, application-owned backup directory.
/// Manual and pre-migration copies are intentionally outside this policy.
public struct AutomaticBackupPolicy: Equatable, Sendable {
    public var minimumInterval: TimeInterval
    public var maximumCount: Int

    public init(minimumInterval: TimeInterval = 24 * 60 * 60, maximumCount: Int = 14) {
        self.minimumInterval = minimumInterval
        self.maximumCount = maximumCount
    }

    public static let standard = AutomaticBackupPolicy()
}

public enum AutomaticBackupResult: Equatable, Sendable {
    case created(url: URL, removed: [URL])
    case skipped(latest: URL?)
}

/// Counts describe data that can actually be restored.  In particular, a
/// privacy-safe JSON export does not restore security-scoped material links.
public struct DatabaseSummary: Equatable, Sendable {
    public var sqliteVersion: Int
    public var databaseID: String
    public var projects: Int
    public var tasks: Int
    public var notes: Int
    public var materials: Int
    public var messages: Int

    public init(sqliteVersion: Int, databaseID: String, projects: Int, tasks: Int,
                notes: Int, materials: Int, messages: Int) {
        self.sqliteVersion = sqliteVersion
        self.databaseID = databaseID
        self.projects = projects
        self.tasks = tasks
        self.notes = notes
        self.materials = materials
        self.messages = messages
    }
}

public struct SQLiteRestorePreview: Equatable, Sendable {
    public var sourceVersion: Int
    public var finalVersion: Int
    public var requiresMigration: Bool
    public var summary: DatabaseSummary
    /// Fingerprint of the exact descriptor bytes staged and validated by core.
    /// Passing both values back to `restoreSQLite` binds confirmation to this
    /// preview even if the selected path is later replaced in place.
    public var sourceByteCount: Int64
    public var sourceSHA256: String

    public init(sourceVersion: Int, finalVersion: Int, requiresMigration: Bool,
                summary: DatabaseSummary, sourceByteCount: Int64 = 0,
                sourceSHA256: String = "") {
        self.sourceVersion = sourceVersion
        self.finalVersion = finalVersion
        self.requiresMigration = requiresMigration
        self.summary = summary
        self.sourceByteCount = sourceByteCount
        self.sourceSHA256 = sourceSHA256
    }
}

public struct SQLiteRestoreResult: Equatable, Sendable {
    public var emergencyBackupURL: URL
    public var restored: DatabaseSummary

    public init(emergencyBackupURL: URL, restored: DatabaseSummary) {
        self.emergencyBackupURL = emergencyBackupURL
        self.restored = restored
    }
}

public struct JSONImportPreview: Equatable, Sendable {
    public var formatVersion: Int
    public var summary: DatabaseSummary
    public var omittedMaterialLinks: Int
    public var warnings: [String]

    public init(formatVersion: Int, summary: DatabaseSummary,
                omittedMaterialLinks: Int, warnings: [String]) {
        self.formatVersion = formatVersion
        self.summary = summary
        self.omittedMaterialLinks = omittedMaterialLinks
        self.warnings = warnings
    }
}

public struct JSONImportResult: Equatable, Sendable {
    public var emergencyBackupURL: URL
    public var imported: DatabaseSummary
    public var omittedMaterialLinks: Int
    public var warnings: [String]

    public init(emergencyBackupURL: URL, imported: DatabaseSummary,
                omittedMaterialLinks: Int, warnings: [String]) {
        self.emergencyBackupURL = emergencyBackupURL
        self.imported = imported
        self.omittedMaterialLinks = omittedMaterialLinks
        self.warnings = warnings
    }
}
