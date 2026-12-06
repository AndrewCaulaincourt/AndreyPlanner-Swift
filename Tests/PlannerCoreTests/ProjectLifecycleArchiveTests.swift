import XCTest
import Foundation
import CSQLite
@testable import PlannerCore

private func lifecycleExecuteSQL(at url:URL,sql:String) throws {
    var handle:OpaquePointer?
    guard sqlite3_open(url.path,&handle) == SQLITE_OK,let handle else {
        throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
    }
    defer { sqlite3_close(handle) }
    let rewindsBeforeTeamSchema = sql.range(
        of:#"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11)\b"#,
        options:[.regularExpression,.caseInsensitive]
    ) != nil
    let rewindsBeforeAuditSchema = sql.range(
        of:#"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11|12)\b"#,
        options:[.regularExpression,.caseInsensitive]
    ) != nil
    let rewindsBeforeActivitySchema = sql.range(
        of:#"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11|12|13)\b"#,
        options:[.regularExpression,.caseInsensitive]
    ) != nil
    let rewindsBeforeDiscussionSchema = sql.range(
        of:#"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11|12|13|14)\b"#,
        options:[.regularExpression,.caseInsensitive]
    ) != nil
    var preparedSQL = rewindsBeforeDiscussionSchema ? """
    DROP TABLE IF EXISTS project_discussion_states;
    DROP TABLE IF EXISTS project_comments;
    DROP TABLE IF EXISTS task_sprint_assignments;
    DROP TABLE IF EXISTS project_sprints;

    """ : ""
    if rewindsBeforeActivitySchema {
        preparedSQL += "DROP TABLE IF EXISTS activity_log;\n"
    }
    if rewindsBeforeAuditSchema {
        preparedSQL += "DROP TABLE IF EXISTS project_audit_events;\n"
    }
    if rewindsBeforeTeamSchema {
        preparedSQL += """
        DROP TABLE IF EXISTS project_team_assignments;
        DROP TABLE IF EXISTS project_memberships;
        DROP TABLE IF EXISTS project_team_scopes;
        DROP TABLE IF EXISTS team_members;
        DROP TABLE IF EXISTS team_workspaces;

        """
    }
    preparedSQL += sql
    guard sqlite3_exec(handle,preparedSQL,nil,nil,nil) == SQLITE_OK else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
}

private func lifecycleInteger(at url:URL,sql:String) throws -> Int64 {
    var handle:OpaquePointer?
    guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK,
          let handle else {
        throw PlannerError.storage("Не удалось прочитать тестовую SQLite.")
    }
    defer { sqlite3_close(handle) }
    var statement:OpaquePointer?
    guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK,
          let statement else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
    return sqlite3_column_int64(statement,0)
}

final class ProjectLifecycleArchiveTests:XCTestCase {
    private var directory:URL!
    private var databaseURL:URL { directory.appendingPathComponent("planner.sqlite3") }
    private var store:PlannerStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectLifecycleArchive-\(UUID().uuidString)",isDirectory:true)
        store = try PlannerStore(url:databaseURL,backupBeforeNative:false)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at:directory)
    }

    private func taskInput(project:String = "Платформа") -> TaskInput {
        TaskInput(title:"Проверить архив",project:project,result:"Проверка пройдена",
                  minutes:30,priority:2,due_date:"2026-09-20")
    }

    func testPlannerProjectLegacyCodingDefaultsToVisible() throws {
        let legacy = #"{"id":1,"name":"Legacy","created_at":"now","updated_at":"now"}"#
        let project = try JSONDecoder().decode(PlannerProject.self,from:Data(legacy.utf8))
        XCTAssertFalse(project.isArchived)
        XCTAssertNil(project.archived_at)

        let timestamp = "2026-09-19T10:00:00Z"
        let encoded = try JSONEncoder().encode(PlannerProject(
            id:2,name:"Архив",archived_at:timestamp,created_at:timestamp,updated_at:timestamp
        ))
        let decoded = try JSONDecoder().decode(PlannerProject.self,from:encoded)
        XCTAssertTrue(decoded.isArchived)
        XCTAssertEqual(decoded.archived_at,timestamp)
    }

    func testSchemaV10MigrationReachesV14AndPreservesProjectArchiveData() throws {
        let created = try store.createProject(
            input:ProjectInput(name:"Платформа",goal:"Сохранить данные",state:.paused)
        )
        _ = try store.addTask(taskInput())
        store = nil
        try lifecycleExecuteSQL(at:databaseURL,sql:"""
        DROP TABLE project_archive_states;
        PRAGMA user_version=10;
        """)

        let migrated = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        XCTAssertNotNil(migrated.initialBackupURL)
        XCTAssertEqual(try lifecycleInteger(at:databaseURL,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try lifecycleInteger(
            at:databaseURL,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_archive_states')"
        ),1)
        XCTAssertEqual(try lifecycleInteger(
            at:databaseURL,sql:"SELECT count(*) FROM project_archive_states"
        ),0)
        XCTAssertEqual(try migrated.project(named:"Платформа")?.id,created.project.id)
        XCTAssertEqual(try migrated.project(named:"Платформа")?.state,.paused)
        XCTAssertEqual(try migrated.tasks(includeArchived:true).count,1)
    }

    func testArchiveAndRestoreAreIdempotentAndPreserveProjectOwnedData() throws {
        let created = try store.createProject(
            input:ProjectInput(
                name:"Платформа",goal:"Надёжный релиз",definition_of_done:"Все проверки зелёные",
                state:.paused,planned_start_date:"2026-09-01",planned_end_date:"2026-10-01",
                accent:.indigo,owner:"Андрей"
            ),
            initialStages:[ProjectStageInput(name:"Разработка")]
        )
        let projectID = created.project.id
        _ = try store.addTask(taskInput())
        _ = try store.addProjectNote(
            input:ProjectNoteInput(title:"Решение",body:"Храним данные без удаления."),
            to:projectID
        )

        let archived = try store.setProjectArchived(id:projectID,isArchived:true)
        XCTAssertTrue(archived.project.isArchived)
        let firstArchiveDate = try XCTUnwrap(archived.project.archived_at)
        XCTAssertNotNil(PlannerClock.timestampDate(firstArchiveDate))
        XCTAssertEqual(archived.project.input,created.project.input)
        XCTAssertEqual(archived.stages.count,1)
        XCTAssertEqual(archived.tasks.count,1)
        XCTAssertEqual(archived.notes.count,1)
        XCTAssertTrue(try store.projects(includeArchived:false).isEmpty)
        XCTAssertEqual(try store.projects(includeArchived:true).map(\.id),[projectID])

        let unchanged = try store.setProjectArchived(id:projectID,isArchived:true)
        XCTAssertEqual(unchanged.project.archived_at,firstArchiveDate)

        let restored = try store.setProjectArchived(id:projectID,isArchived:false)
        XCTAssertFalse(restored.project.isArchived)
        XCTAssertNil(restored.project.archived_at)
        XCTAssertEqual(restored.project.input,created.project.input)
        XCTAssertEqual(restored.stages.count,1)
        XCTAssertEqual(restored.tasks.count,1)
        XCTAssertEqual(restored.notes.count,1)
        XCTAssertEqual(try store.projects(includeArchived:false).map(\.id),[projectID])
    }

    func testArchivedProjectIsExcludedFromDayPlanAndTransitionInvalidatesCachedPlan() throws {
        let project = try store.createProject(input:ProjectInput(name:"Платформа")).project
        let taskID = try store.addTask(taskInput())
        let settings = PlanSettings(
            day:"2026-09-20",start:"10:00",end:"11:00",project:"Платформа"
        )
        let otherTask = try store.addTask(taskInput(project:"Другой проект"))
        let otherSettings = PlanSettings(
            day:"2026-09-21",start:"10:00",end:"11:00",project:"Другой проект"
        )
        XCTAssertEqual(try store.savePlan(settings).blocks.compactMap(\.task_id),[taskID])
        XCTAssertEqual(try store.savePlan(otherSettings).blocks.compactMap(\.task_id),[otherTask])
        XCTAssertNotNil(try store.plan(day:settings.day))

        _ = try store.setProjectArchived(id:project.id,isArchived:true)
        XCTAssertNil(try store.plan(day:settings.day))
        XCTAssertNotNil(try store.plan(day:otherSettings.day))
        XCTAssertThrowsError(try store.savePlan(settings)) { error in
            guard case PlannerError.authorizationDenied(let decision) = error else {
                return XCTFail("Ожидался отказ записи в архивный проект: \(error)")
            }
            XCTAssertEqual(decision.action,.editTaskPlanning)
            XCTAssertEqual(decision.reasonCode,.projectArchived)
        }
        XCTAssertNil(try store.plan(day:settings.day))

        _ = try store.setProjectArchived(id:project.id,isArchived:false)
        XCTAssertNil(try store.plan(day:settings.day))
        XCTAssertEqual(try store.savePlan(settings).blocks.compactMap(\.task_id),[taskID])
    }

    func testArchivedProjectIsReadOnlyUntilRestored() throws {
        let created = try store.createProject(
            input:ProjectInput(name:"Платформа"),
            initialStages:[ProjectStageInput(name:"Разработка")]
        )
        let projectID = created.project.id
        let stageID = try XCTUnwrap(created.stages.first?.id)
        let taskID = try store.addTask(taskInput())
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Контекст",body:"Данные должны сохраниться."),
            to:projectID
        )
        let material = try XCTUnwrap(store.addProjectMaterials([
            ProjectMaterialInput(
                display_name:"spec.md",content_type:"net.daringfireball.markdown",byte_size:4,
                bookmark_data:Data([1,2,3]),last_known_path:"/tmp/spec.md",
                file_identity:"fixture:spec"
            )
        ],to:projectID).first)
        let outside = try store.addTask(taskInput(project:"Другой проект"))
        _ = try store.setProjectArchived(id:projectID,isArchived:true)

        func assertReadOnly(_ operation:() throws -> Void,
                            file:StaticString = #filePath,line:UInt = #line) {
            XCTAssertThrowsError(try operation(),file:file,line:line) { error in
                XCTAssertTrue(error.localizedDescription.contains("только для чтения"),
                              error.localizedDescription,file:file,line:line)
            }
        }
        assertReadOnly {
            _ = try store.updateProject(
                id:projectID,input:ProjectInput(name:"Платформа",goal:"Изменение")
            )
        }
        assertReadOnly { _ = try store.addTask(taskInput()) }
        assertReadOnly {
            var edited = taskInput(); edited.title = "Изменённая задача"
            try store.updateTask(id:taskID,input:edited)
        }
        assertReadOnly { try store.setStatus(id:taskID,status:"done") }
        assertReadOnly {
            _ = try store.updateTaskPlanning(
                taskID:taskID,stageID:stageID,startDate:"2026-09-19",
                dueDate:"2026-09-20",manualBlockReason:"",predecessorIDs:[]
            )
        }
        assertReadOnly {
            _ = try store.createProjectStage(input:ProjectStageInput(name:"Тестирование"),to:projectID)
        }
        assertReadOnly {
            _ = try store.updateProjectNote(
                id:note.id,input:ProjectNoteInput(title:"Контекст",body:"Изменение")
            )
        }
        assertReadOnly { try store.removeProjectMaterial(id:material.id) }
        assertReadOnly { try store.moveSubtask(id:taskID,to:outside) }

        let unchanged = try store.projectPlanning(projectID:projectID)
        XCTAssertEqual(unchanged.project.name,"Платформа")
        XCTAssertTrue(unchanged.project.goal.isEmpty)
        XCTAssertEqual(unchanged.stages.count,1)
        XCTAssertEqual(unchanged.tasks.count,1)
        XCTAssertEqual(unchanged.tasks.first?.status,"todo")
        XCTAssertEqual(unchanged.notes.first?.body,"Данные должны сохраниться.")
        XCTAssertEqual(try store.materials(projectID:projectID).map(\.id),[material.id])

        _ = try store.setProjectArchived(id:projectID,isArchived:false)
        XCTAssertNoThrow(try store.setStatus(id:taskID,status:"done"))
        XCTAssertEqual(try store.task(id:taskID)?.status,"done")
    }

    func testJSONV14RoundTripPreservesArchiveAndV8V9DefaultToVisible() throws {
        let project = try store.createProject(input:ProjectInput(name:"Платформа")).project
        _ = try store.setProjectArchived(id:project.id,isArchived:true)
        let currentData = try store.exportJSON()
        let currentRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with:currentData) as? [String:Any]
        )
        XCTAssertEqual(currentRoot["schema_version"] as? Int,16)
        XCTAssertEqual((currentRoot["project_archive_states"] as? [[String:Any]])?.count,1)

        let restoredURL = directory.appendingPathComponent("restored.sqlite3")
        var restored:PlannerStore? = try PlannerStore(url:restoredURL,backupBeforeNative:false)
        _ = try restored!.replaceAllData(withJSON:currentData)
        restored = nil
        XCTAssertTrue(try XCTUnwrap(
            PlannerStore(url:restoredURL,backupBeforeNative:false).project(named:"Платформа")
        ).isArchived)

        for legacyVersion in [8,9] {
            var root = currentRoot
            root["schema_version"] = legacyVersion
            root.removeValue(forKey:"project_archive_states")
            root.removeValue(forKey:"team_workspaces")
            root.removeValue(forKey:"team_members")
            root.removeValue(forKey:"project_team_scopes")
            root.removeValue(forKey:"project_memberships")
            root.removeValue(forKey:"project_team_assignments")
            root.removeValue(forKey:"activity_log")
            root.removeValue(forKey:"project_comments")
            root.removeValue(forKey:"project_discussion_states")
            root.removeValue(forKey:"project_sprints")
            root.removeValue(forKey:"task_sprint_assignments")
            if legacyVersion == 8 {
                root.removeValue(forKey:"project_note_archive_states")
                root.removeValue(forKey:"format")
            }
            let data = try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])
            let legacyURL = directory.appendingPathComponent("legacy-v\(legacyVersion).sqlite3")
            var legacy:PlannerStore? = try PlannerStore(url:legacyURL,backupBeforeNative:false)
            let result = try legacy!.replaceAllData(withJSON:data)
            XCTAssertEqual(result.imported.sqliteVersion,16)
            legacy = nil
            let reopened = try PlannerStore(url:legacyURL,backupBeforeNative:false)
            XCTAssertFalse(try XCTUnwrap(reopened.project(named:"Платформа")).isArchived)
        }
    }

    func testJSONV14AndSQLiteRejectInvalidArchiveTimestamp() throws {
        let project = try store.createProject(input:ProjectInput(name:"Платформа")).project
        _ = try store.setProjectArchived(id:project.id,isArchived:true)
        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with:store.exportJSON()) as? [String:Any]
        )
        var archiveRows = try XCTUnwrap(root["project_archive_states"] as? [[String:Any]])
        archiveRows[0]["archived_at"] = "not-a-timestamp"
        root["project_archive_states"] = archiveRows
        let invalidJSON = try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])
        XCTAssertThrowsError(try PlannerStore.inspectJSONImport(invalidJSON))

        store = nil
        try lifecycleExecuteSQL(
            at:databaseURL,
            sql:"UPDATE project_archive_states SET archived_at='not-a-timestamp'"
        )
        XCTAssertThrowsError(try PlannerStore(url:databaseURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("архиве проектов"))
        }
        XCTAssertEqual(try lifecycleInteger(at:databaseURL,sql:"PRAGMA user_version"),16)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:directory.appendingPathComponent("Backups").path
        ))
    }
}
