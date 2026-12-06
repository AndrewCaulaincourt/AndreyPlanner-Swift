import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogRecoveryTests:XCTestCase {
    func testSQLiteV13ToV14MigratesLegacyAuditWithBackupAndStableIdentity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "andreyplanner-activity-migration-\(UUID().uuidString)",isDirectory:true
        )
        try FileManager.default.createDirectory(
            at:directory,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700]
        )
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        var source:PlannerStore? = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        let project = try source!.createProject(input:ProjectInput(name:"Legacy audit")).project
        let workspaceID = try XCTUnwrap(
            source!.teamDirectory().projectScopes.first(where:{ $0.projectID == project.id })?.workspaceID
        )
        let eventID = TeamEntityID()
        source = nil

        try activityLogExecuteSQL(at:databaseURL,sql:"""
        DROP TABLE project_discussion_states;
        DROP TABLE project_comments;
        DROP TABLE task_sprint_assignments;
        DROP TABLE project_sprints;
        DROP TABLE activity_log;
        CREATE TABLE project_audit_events(
          id TEXT PRIMARY KEY,
          workspace_id TEXT NOT NULL,
          project_id INTEGER,
          actor_member_id TEXT,
          actor_kind TEXT NOT NULL CHECK(actor_kind IN ('localAdministrator','member','system')),
          action TEXT NOT NULL CHECK(action IN ('viewProject','createProject','editProjectSettings','manageProjectLifecycle','manageProjectTeam','manageProjectOwnership','manageProjectStages','manageTaskAssignments','editProjectContent','editProjectTasks','editTaskPlanning','duplicateProject','manageWorkspaceMembers','manageWorkspaceData')),
          target_kind TEXT NOT NULL CHECK(length(target_kind) BETWEEN 1 AND 80),
          target_id TEXT CHECK(target_id IS NULL OR length(target_id) BETWEEN 1 AND 120),
          occurred_at TEXT NOT NULL,
          details_json TEXT NOT NULL DEFAULT '{}',
          FOREIGN KEY(workspace_id) REFERENCES team_workspaces(id) ON DELETE RESTRICT,
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
          FOREIGN KEY(actor_member_id) REFERENCES team_members(id) ON DELETE RESTRICT,
          CHECK((actor_kind='member' AND actor_member_id IS NOT NULL) OR
                (actor_kind<>'member' AND actor_member_id IS NULL))
        );
        CREATE INDEX idx_project_audit_events_project_time
          ON project_audit_events(project_id,occurred_at,id);
        CREATE INDEX idx_project_audit_events_actor_time
          ON project_audit_events(actor_member_id,occurred_at,id);
        INSERT INTO project_audit_events(
          id,workspace_id,project_id,actor_member_id,actor_kind,action,
          target_kind,target_id,occurred_at,details_json
        ) VALUES(
          '\(eventID.storageValue)','\(workspaceID.storageValue)',\(project.id),NULL,
          'localAdministrator','editProjectTasks','task','42',
          '2026-09-27T04:02:03+03:00','{"operation":"setStatus","status":"done"}'
        );
        PRAGMA user_version=13;
        """)
        try? FileManager.default.removeItem(
            at:directory.appendingPathComponent(".native-v16-initialized")
        )

        let migrated = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        let backup = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try activityLogScalar(at:backup,sql:"PRAGMA user_version"),"13")
        XCTAssertEqual(try activityLogScalar(at:databaseURL,sql:"PRAGMA user_version"),"16")
        XCTAssertNil(try activityLogScalar(
            at:databaseURL,
            sql:"SELECT name FROM sqlite_master WHERE type='table' AND name='project_audit_events'"
        ))
        let migratedEvent = try XCTUnwrap(
            migrated.activityLog(projectID:project.id,limit:200).entries.first(where:{
                $0.id == eventID
            })
        )
        XCTAssertEqual(migratedEvent.source,.migration)
        XCTAssertEqual(migratedEvent.actorDisplayName,"Локальный администратор")
        XCTAssertEqual(migratedEvent.action,.statusChanged)
        XCTAssertEqual(migratedEvent.entityKind,.task)
        XCTAssertEqual(migratedEvent.entityID,"42")
        XCTAssertEqual(migratedEvent.occurredAt,"2026-09-27T01:02:03Z")
        XCTAssertEqual(migratedEvent.changedFields["status"]?.newValue,"done")
    }

    func testJSONV14RoundTripPreservesCanonicalActivityLog() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("JSON activity")
        let taskID = try context.task(in:project)
        try store.setStatus(id:taskID,status:"done")
        let expected = try store.activityLog(projectID:project.id,limit:200).entries

        let data = try store.exportJSON()
        let root = try activityLogJSONRoot(data)
        XCTAssertEqual(root["schema_version"] as? Int,16)
        XCTAssertNotNil(root["activity_log"] as? [[String:Any]])
        XCTAssertNil(root["project_audit_events"])

        let destinationURL = context.directory.appendingPathComponent("json-roundtrip.sqlite3")
        let destination = try PlannerStore(url:destinationURL,backupBeforeNative:false)
        destination.setAuthorizationPrincipal(.localAdministrator)
        _ = try destination.replaceAllData(withJSON:data)
        let restored = try destination.activityLog(projectID:project.id,limit:200).entries
        for entry in expected {
            XCTAssertEqual(restored.first(where:{ $0.id == entry.id }),entry)
        }
        XCTAssertEqual(Set(restored.map(\.id)),Set(expected.map(\.id)))
    }

    func testJSONV14RejectsUnsanitizedActivityChangesBeforeRestore() throws {
        let context = try ActivityLogTestContext(name:#function)
        let project = try context.project("Unsafe JSON activity")
        _ = try context.task(in:project)
        var root = try activityLogJSONRoot(try context.store.exportJSON())
        var rows = try XCTUnwrap(root["activity_log"] as? [[String:Any]])
        XCTAssertFalse(rows.isEmpty)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        rows[0]["changed_fields_json"] = String(
            decoding:try encoder.encode([
                "privatePath":ActivityFieldChange(
                    oldValue:nil,newValue:"/Users/private/password-token.txt"
                )
            ]),as:UTF8.self
        )
        root["activity_log"] = rows
        let crafted = try JSONSerialization.data(
            withJSONObject:root,options:[.sortedKeys,.withoutEscapingSlashes]
        )

        XCTAssertThrowsError(try PlannerStore.inspectJSONImport(crafted))
        XCTAssertEqual(try context.store.projects().map(\.id),[project.id])
    }

    func testJSONAndSQLiteV14RejectNoncanonicalActivityTimestamp() throws {
        let context = try ActivityLogTestContext(name:#function)
        let project = try context.project("Canonical activity timestamp")
        _ = try context.task(in:project)
        var root = try activityLogJSONRoot(try context.store.exportJSON())
        var rows = try XCTUnwrap(root["activity_log"] as? [[String:Any]])
        XCTAssertFalse(rows.isEmpty)
        rows[0]["occurred_at"] = "2026-09-27T04:02:03+03:00"
        root["activity_log"] = rows
        let crafted = try JSONSerialization.data(
            withJSONObject:root,options:[.sortedKeys,.withoutEscapingSlashes]
        )
        XCTAssertThrowsError(try PlannerStore.inspectJSONImport(crafted))

        try activityLogExecuteSQL(
            at:context.databaseURL,
            sql:"UPDATE activity_log SET occurred_at='2026-09-27T04:02:03+03:00' " +
                "WHERE id=(SELECT id FROM activity_log ORDER BY rowid LIMIT 1);"
        )
        XCTAssertThrowsError(try PlannerStore(
            url:context.databaseURL,backupBeforeNative:false
        ))
    }

    func testSQLiteBackupAndRestorePreserveSnapshotLogAndRemoveLaterEvents() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("SQLite activity")
        let firstTask = try context.task(in:project,title:"Before backup")
        try store.setStatus(id:firstTask,status:"done")
        let expected = try store.activityLog(projectID:project.id,limit:200).entries
        let expectedIDs = Set(expected.map(\.id))

        let snapshot = context.directory.appendingPathComponent("activity-backup.sqlite3")
        try store.backup(to:snapshot)
        let laterTask = try context.task(in:project,title:"After backup")
        let laterIDs = Set(
            try store.activityLog(projectID:project.id,taskID:laterTask,limit:200).entries.map(\.id)
        )
        XCTAssertFalse(laterIDs.isEmpty)

        _ = try store.restoreSQLite(
            from:snapshot,
            emergencyDirectory:context.directory.appendingPathComponent("Recovery",isDirectory:true)
        )
        let restored = try store.activityLog(projectID:project.id,limit:200).entries
        let restoredIDs = Set(restored.map(\.id))
        XCTAssertTrue(expectedIDs.isSubset(of:restoredIDs))
        XCTAssertTrue(laterIDs.isDisjoint(with:restoredIDs))
        for entry in expected {
            XCTAssertEqual(restored.first(where:{ $0.id == entry.id }),entry)
        }
    }

    func testActivityCheckpointRollsBackSubjectAndLogInSameTransaction() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Atomic activity")
        let taskID = try context.task(in:project)
        let taskBefore = try XCTUnwrap(store.task(id:taskID))
        let logBefore = try store.activityLog(projectID:project.id,limit:200).entries
        var input = taskBefore.input
        input.title = "Must roll back"
        store.auditCheckpointForTesting = { checkpoint in
            if checkpoint == "projectAudit.beforeAppend" {
                throw PlannerError.storage("forced activity rollback")
            }
        }

        XCTAssertThrowsError(try store.updateTask(id:taskID,input:input)) { error in
            XCTAssertTrue(error.localizedDescription.contains("forced activity rollback"))
        }
        store.auditCheckpointForTesting = nil
        XCTAssertEqual(try store.task(id:taskID),taskBefore)
        XCTAssertEqual(try store.activityLog(projectID:project.id,limit:200).entries,logBefore)
    }

    func testConcurrentIdempotentStatusWritesSerializeToOneEvent() throws {
        let context = try ActivityLogTestContext(name:#function)
        let first = context.store
        let project = try context.project("Concurrent activity")
        let taskID = try context.task(in:project)
        let second = try PlannerStore(url:context.databaseURL,backupBeforeNative:false)
        first.setAuthorizationPrincipal(.localAdministrator)
        second.setAuthorizationPrincipal(.localAdministrator)
        let before = try first.activityLog(
            projectID:project.id,taskID:taskID,
            filter:ActivityLogFilter(actions:[.statusChanged]),limit:200
        ).entries.count

        let group = DispatchGroup()
        let errors = ActivityLogLockedErrors()
        for index in 0..<12 {
            let target = index.isMultiple(of:2) ? first : second
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do { try target.setStatus(id:taskID,status:"done") }
                catch { errors.append(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout:.now()+20),.success)
        XCTAssertTrue(errors.values.isEmpty,errors.values.map(\.localizedDescription).joined(separator:"\n"))
        XCTAssertEqual(try first.task(id:taskID)?.status,"done")
        let after = try first.activityLog(
            projectID:project.id,taskID:taskID,
            filter:ActivityLogFilter(actions:[.statusChanged]),limit:200
        ).entries.count
        XCTAssertEqual(after,before+1,"Concurrent idempotent writes must append one event.")
    }

    func testFailedSQLiteRestoreRollsBackActivityLogWithDatabase() throws {
        let context = try ActivityLogTestContext(name:#function)
        let live = context.store
        let liveProject = try context.project("Live project")
        _ = try context.task(in:liveProject,title:"Keep history")
        let liveLog = try live.activityLog(projectID:liveProject.id,limit:200).entries

        let candidateURL = context.directory.appendingPathComponent("candidate.sqlite3")
        let candidate = try PlannerStore(url:candidateURL,backupBeforeNative:false)
        let candidateProject = try candidate.createProject(
            input:ProjectInput(name:"Candidate project")
        ).project
        _ = try candidate.addTask(TaskInput(title:"Candidate task",project:candidateProject.name))
        let snapshot = context.directory.appendingPathComponent("candidate-backup.sqlite3")
        try candidate.backup(to:snapshot)
        live.recoveryCheckpointForTesting = { checkpoint in
            if checkpoint == "restore.afterReplace" {
                throw PlannerError.storage("forced restore rollback")
            }
        }

        XCTAssertThrowsError(try live.restoreSQLite(
            from:snapshot,
            emergencyDirectory:context.directory.appendingPathComponent("Rollback",isDirectory:true)
        ))
        live.recoveryCheckpointForTesting = nil
        XCTAssertNotNil(try live.project(named:liveProject.name))
        XCTAssertNil(try live.project(named:candidateProject.name))
        XCTAssertEqual(try live.activityLog(projectID:liveProject.id,limit:200).entries,liveLog)
    }
}
