import XCTest
import Foundation
import CSQLite
@testable import PlannerCore

/// A deterministic data-volume contract for the local persistence layer.
///
/// Rows are inserted directly only to keep fixture preparation out of the measured
/// interval. Opening and reading the database still go through `PlannerStore`, so
/// schema validation, decoding and the transactionally consistent snapshot are real.
final class LargeWorkspacePerformanceTests:XCTestCase {
    private let projectCount = 40
    private let taskCount = 5_000

    func testLargeSyntheticWorkspaceSnapshotRemainsResponsive() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andreyplanner-performance-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(
            at:directory,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700]
        )
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")

        // Create and validate the current schema before adding the synthetic rows.
        _ = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        try seedLargeWorkspace(at:databaseURL,projects:projectCount,tasks:taskCount)

        let started = ProcessInfo.processInfo.systemUptime
        let store = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        let snapshot = try store.snapshot(day:"2026-09-27",messageLimit:80)
        let elapsed = ProcessInfo.processInfo.systemUptime-started

        XCTAssertEqual(snapshot.projects.count,projectCount)
        XCTAssertEqual(snapshot.tasks.count,taskCount)
        XCTAssertEqual(snapshot.project_planning.count,projectCount)
        XCTAssertEqual(snapshot.project_planning.reduce(0) { $0+$1.tasks.count },taskCount)
        XCTAssertLessThan(
            elapsed,12,
            "Открытие и полный снимок базы из \(taskCount) задач заняли \(String(format:"%.3f",elapsed)) с"
        )
        print("PERFORMANCE large-workspace: \(projectCount) projects, \(taskCount) tasks, open+snapshot=\(String(format:"%.3f",elapsed))s")
    }

    private func seedLargeWorkspace(at url:URL,projects:Int,tasks:Int) throws {
        var database:OpaquePointer?
        let openResult = sqlite3_open_v2(url.path,&database,SQLITE_OPEN_READWRITE,nil)
        guard openResult == SQLITE_OK,let database else {
            let message = database.map { String(cString:sqlite3_errmsg($0)) } ?? "SQLite \(openResult)"
            if let database { sqlite3_close(database) }
            throw NSError(
                domain:"LargeWorkspacePerformanceTests",code:Int(openResult),
                userInfo:[NSLocalizedDescriptionKey:"Не удалось открыть синтетическую SQLite-базу: \(message)"]
            )
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database,5_000)

        let timestamp = "2026-09-27T08:00:00.000Z"
        let sql = """
        PRAGMA foreign_keys=ON;
        BEGIN IMMEDIATE;
        WITH RECURSIVE sequence(value) AS (
          SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<\(projects)
        )
        INSERT INTO projects(name,created_at,updated_at)
        SELECT printf('Нагрузочный проект %03d',value),'\(timestamp)','\(timestamp)' FROM sequence;

        INSERT INTO project_team_scopes(
          project_id,workspace_id,created_at,updated_at,version,archived_at
        )
        SELECT projects.id,team_workspaces.id,'\(timestamp)','\(timestamp)',1,NULL
        FROM projects CROSS JOIN team_workspaces
        WHERE team_workspaces.archived_at IS NULL;

        WITH RECURSIVE sequence(value) AS (
          SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<\(tasks)
        )
        INSERT INTO tasks(
          title,project,result,minutes,priority,due_date,status,created_at,updated_at,completed_at
        )
        SELECT
          printf('Синтетическая задача %05d',value),
          printf('Нагрузочный проект %03d',((value-1)%\(projects))+1),
          printf('Проверяемый результат задачи %05d',value),
          30,((value-1)%3)+1,
          CASE WHEN value%4=0 THEN '2026-10-15' ELSE '' END,
          CASE WHEN value%7=0 THEN 'done' ELSE 'todo' END,
          '\(timestamp)','\(timestamp)',
          CASE WHEN value%7=0 THEN '\(timestamp)' ELSE NULL END
        FROM sequence;
        COMMIT;
        ANALYZE;
        """
        var error:UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database,sql,nil,nil,&error)
        let message = error.map { String(cString:$0) }
        if let error { sqlite3_free(error) }
        guard result == SQLITE_OK else {
            XCTFail("Не удалось подготовить крупную синтетическую базу: \(message ?? "SQLite \(result)")")
            return
        }
    }
}
