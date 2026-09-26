import XCTest
import Foundation
import CSQLite
@testable import PlannerCore

final class ArchivedNoteValidationRegressionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchivedNoteValidation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if directory != nil {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func archivedNoteDatabase(named name: String) throws -> URL {
        let databaseURL = directory.appendingPathComponent("\(name).sqlite3")
        var store: PlannerStore? = try PlannerStore(url: databaseURL, backupBeforeNative: false)
        _ = try store?.addTask(TaskInput(title: "Подготовить решение", project: "Платформа"))
        let projectID = try XCTUnwrap(store?.project(named: "Платформа")?.id)
        _ = try store?.addProjectNote(
            input: ProjectNoteInput(
                title: "Архивное решение",
                body: "История восстановления должна быть полной.",
                status: .resolved
            ),
            to: projectID
        )
        let note = try XCTUnwrap(store?.projectNotes(projectID: projectID).first)
        _ = try store?.setProjectNoteArchived(id: note.id, isArchived: true)
        store = nil
        return databaseURL
    }

    private func execute(_ sql: String, at databaseURL: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw PlannerError.storage(String(cString: sqlite3_errmsg(handle)))
        }
    }

    func testOpeningRejectsArchivedNoteWithoutRestoreHistoryBeforeCreatingBackup() throws {
        let databaseURL = try archivedNoteDatabase(named: "missing-history")
        try execute("DELETE FROM project_note_archive_states", at: databaseURL)
        let corruptedBytes = try Data(contentsOf: databaseURL)

        XCTAssertThrowsError(
            try PlannerStore(url: databaseURL, backupBeforeNative: true)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("отсутствует история восстановления"))
        }

        XCTAssertEqual(try Data(contentsOf: databaseURL), corruptedBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Backups", isDirectory: true).path
        ))
    }

    func testOpeningRejectsArchivedNoteWithMalformedArchiveTimestamp() throws {
        let databaseURL = try archivedNoteDatabase(named: "invalid-timestamp")
        try execute(
            "UPDATE project_note_archive_states SET archived_at='not-a-timestamp'",
            at: databaseURL
        )
        let corruptedBytes = try Data(contentsOf: databaseURL)

        XCTAssertThrowsError(
            try PlannerStore(url: databaseURL, backupBeforeNative: true)
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("некорректная дата"))
        }

        XCTAssertEqual(try Data(contentsOf: databaseURL), corruptedBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Backups", isDirectory: true).path
        ))
    }
}
