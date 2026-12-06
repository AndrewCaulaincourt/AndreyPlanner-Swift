import XCTest
import Foundation
import CSQLite
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PlannerCore

private func input(_ minutes:Int = 30,project:String = "MindFlow",priority:Int = 2,due:String = "") -> TaskInput {
    TaskInput(title:"Проверить звук",project:project,result:"Список ошибок",minutes:minutes,priority:priority,due_date:due)
}
private func task(_ id:Int64 = 1,minutes:Int = 30,project:String = "MindFlow",priority:Int = 2,due:String = "",status:String = "todo") -> PlannerTask {
    PlannerTask(id:id,input:input(minutes,project:project,priority:priority,due:due),status:status)
}
private func settings() -> PlanSettings { PlanSettings(day:"2026-09-12",start:"10:00",end:"12:00") }
private func material(identity:String = "volume:file-1",name:String = "Техническое задание.pdf",
                      path:String = "/Users/test/Documents/Техническое задание.pdf",
                      bookmark:Data = Data([0,1,2,0,255]),size:Int64 = 42) -> ProjectMaterialInput {
    ProjectMaterialInput(display_name:name,content_type:"com.adobe.pdf",byte_size:size,
                         bookmark_data:bookmark,last_known_path:path,file_identity:identity)
}
private func executeSQLiteSQL(at url:URL,sql:String) throws {
    var handle:OpaquePointer?
    guard sqlite3_open(url.path,&handle) == SQLITE_OK,let handle else {
        throw PlannerError.storage("Не удалось создать тестовую SQLite.")
    }
    defer { sqlite3_close(handle) }
    sqlite3_busy_timeout(handle,5_000)
    guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
}

/// Test checkpoints execute synchronously under the store lock.  The box makes
/// that guarantee explicit to Swift's Sendable checker without declaring the C
/// SQLite pointer itself Sendable.
private final class SQLiteCheckpointBox:@unchecked Sendable {
    var handle:OpaquePointer?
    var result:Int32 = SQLITE_OK
}

final class ValidationTests:XCTestCase {
    func testTaskDefaultsAndTrim() throws {
        var t = input(); t.title = "  Тест \n"; t.project = " "
        let checked = try t.validated()
        XCTAssertEqual(checked.title,"Тест"); XCTAssertEqual(checked.project,"Личное"); XCTAssertEqual(checked.due_date,"")
    }
    func testInvalidRangesAndEmptyTitle() {
        for n in [0,4,481,10000] { XCTAssertThrowsError(try input(n).validated()) }
        for p in [0,4] { XCTAssertThrowsError(try input(priority:p).validated()) }
        var t = input(); t.title = " \n"; XCTAssertThrowsError(try t.validated())
    }
    func testStrictDates() throws {
        XCTAssertEqual(try Validation.day("2024-02-29"),"2024-02-29")
        XCTAssertEqual(try Validation.day("",optional:true),"")
        for d in ["2026-02-30","2026-02-29","1900-02-29","2026-9-12","0000-01-01","2026-13-01","２０２６-09-12",""] {
            XCTAssertThrowsError(try Validation.day(d),d)
        }
        XCTAssertEqual(try Validation.day("2000-02-29"),"2000-02-29")
    }
    func testClock() throws {
        XCTAssertEqual(try Validation.clock("23:59"),1439)
        XCTAssertEqual(Validation.hhmm(605),"10:05")
        for s in ["24:00","1:00","10:60","-1:00","nope"] { XCTAssertThrowsError(try Validation.clock(s)) }
    }
    func testNullAndUnicodeLimit() {
        var t = input(); t.title = "abc\0def"; XCTAssertThrowsError(try t.validated())
        t.title = String(repeating:"é",count:181); XCTAssertThrowsError(try t.validated())
        t = input(); t.result = String(repeating:"э",count:1600); XCTAssertNoThrow(try t.validated())
        t.result = String(repeating:"э",count:1601); XCTAssertThrowsError(try t.validated())
        t = input(); t.project = String(repeating:"я",count:60); XCTAssertNoThrow(try t.validated())
        t.project = String(repeating:"я",count:61); XCTAssertThrowsError(try t.validated())
    }
    func testBooleanNotAcceptedAsMinutes() {
        let json = #"{"title":"x","project":"p","result":"","minutes":true,"priority":2,"due_date":""}"#
        XCTAssertThrowsError(try JSONDecoder().decode(TaskInput.self,from:Data(json.utf8)))
    }
    func testPythonTimestamps() {
        XCTAssertNotNil(PlannerClock.timestampDate("2026-09-12T10:30:00+00:00"))
        XCTAssertNotNil(PlannerClock.timestampDate("2026-09-12T10:30:00.123456+00:00"))
    }
    func testTeamEntityIDIsStableCanonicalAndCodable() throws {
        let uuid = try XCTUnwrap(UUID(uuidString:"1A3D7EB4-06E0-4DA3-B0A7-778E7062C88E"))
        let identifier = TeamEntityID(rawValue:uuid)
        XCTAssertEqual(identifier.storageValue,"1a3d7eb4-06e0-4da3-b0a7-778e7062c88e")
        XCTAssertEqual(
            String(decoding:try JSONEncoder().encode(identifier),as:UTF8.self),
            #""1a3d7eb4-06e0-4da3-b0a7-778e7062c88e""#
        )
        XCTAssertEqual(
            try JSONDecoder().decode(TeamEntityID.self,from:Data(#""1A3D7EB4-06E0-4DA3-B0A7-778E7062C88E""#.utf8)),
            identifier
        )
        XCTAssertNil(TeamEntityID(storageValue:"not-a-uuid"))
    }
    func testVersionedMetadataTouchesArchivesAndRestoresMonotonically() throws {
        let original = VersionedRecordMetadata(
            createdAt:"2026-09-27T08:00:00Z",updatedAt:"2026-09-27T08:00:00Z"
        )
        XCTAssertEqual(try original.validated().version,1)
        let archived = try original.archived(at:"2026-09-27T09:00:00Z")
        XCTAssertEqual(archived.version,2)
        XCTAssertEqual(archived.archivedAt,"2026-09-27T09:00:00Z")
        XCTAssertTrue(archived.isArchived)
        let restored = try archived.restored(at:"2026-09-27T10:00:00Z")
        XCTAssertEqual(restored.version,3)
        XCTAssertNil(restored.archivedAt)
        XCTAssertThrowsError(try VersionedRecordMetadata(
            createdAt:"2026-09-27T08:00:00Z",updatedAt:"2026-09-27T07:59:59Z"
        ).validated())
        XCTAssertThrowsError(try VersionedRecordMetadata(
            createdAt:"2026-09-27T08:00:00Z",version:0
        ).validated())
        XCTAssertThrowsError(try original.touched(at:"2026-09-27T07:00:00Z"))
    }
    func testTeamEntitiesRolesAndResponsibilitiesAreExplicit() throws {
        let workspaceID = TeamEntityID(
            rawValue:try XCTUnwrap(UUID(uuidString:"251ED139-0906-43CE-AB47-D26CBB5BFC16"))
        )
        let memberID = TeamEntityID(
            rawValue:try XCTUnwrap(UUID(uuidString:"1757B354-4EF6-44BD-9CB6-90E4613FF764"))
        )
        let workspace = try TeamWorkspace(id:workspaceID,name:"  Команда продукта  ").validated()
        let member = try TeamMember(
            id:memberID,workspaceID:workspaceID,displayName:"  Мария  "
        ).validated()
        XCTAssertEqual(workspace.name,"Команда продукта")
        XCTAssertEqual(member.displayName,"Мария")
        XCTAssertEqual(ProjectMembershipRole.allCases.map(\.rawValue),
                       ["owner","manager","member","viewer"])
        XCTAssertEqual(TeamResponsibilityKind.allCases.map(\.rawValue),[
            "projectOwner","stageOwner","primaryAssignee","collaborator","watcher",
            "noteOwner","meetingParticipant"
        ])
        XCTAssertTrue(TeamResponsibilityKind.primaryAssignee.isAccountable)
        XCTAssertFalse(TeamResponsibilityKind.watcher.isAccountable)
        let membership = try ProjectMembership(
            workspaceID:workspaceID,projectID:42,memberID:memberID,role:.manager
        ).validated()
        XCTAssertEqual(membership.memberID,memberID)
        XCTAssertEqual(membership.role,.manager)
        XCTAssertThrowsError(try ProjectMembership(
            workspaceID:workspaceID,projectID:0,memberID:memberID,role:.member
        ).validated())
    }
    func testTaskTeamAssignmentHasOnePrimaryAndCanonicalParticipants() throws {
        let primary = TeamEntityID(rawValue:UUID())
        let collaborator = TeamEntityID(rawValue:UUID())
        let watcher = TeamEntityID(rawValue:UUID())
        let checked = try TaskTeamAssignment(
            primaryAssigneeID:primary,collaboratorIDs:[collaborator],
            watcherIDs:[watcher,primary]
        ).validated()
        XCTAssertEqual(checked.primaryAssigneeID,primary)
        XCTAssertEqual(Set(checked.watcherIDs),Set([watcher,primary]))
        XCTAssertThrowsError(try TaskTeamAssignment(
            primaryAssigneeID:primary,collaboratorIDs:[primary]
        ).validated())
        XCTAssertThrowsError(try TaskTeamAssignment(
            collaboratorIDs:[collaborator,collaborator]
        ).validated())
    }
    func testTeamLifecycleAndLocalFirstScopeAreExplicit() {
        XCTAssertEqual(
            TeamRecordLifecyclePolicy.removalDecision(hasPersistedReferences:false),.hardDelete
        )
        XCTAssertEqual(
            TeamRecordLifecyclePolicy.removalDecision(hasPersistedReferences:true),.archive
        )
        XCTAssertTrue(TeamRecordLifecyclePolicy.restorePreservesIdentity)
        XCTAssertTrue(TeamCollaborationScope.isLocalFirst)
        XCTAssertTrue(TeamCollaborationScope.supportsOfflineWrites)
        XCTAssertFalse(TeamCollaborationScope.supportsSimultaneousRemoteEditing)
        XCTAssertTrue(TeamCollaborationScope.requiresStableIdentifiersForNewEntities)
    }
    func testFiveExecutionStatusesAndPlanningAxesRemainIndependent() {
        XCTAssertEqual(TaskExecutionStatus.allCases.map(\.rawValue),[
            "inProgress","testing","blocked","completed","archived"
        ])
        let sprintID = TeamEntityID(rawValue:UUID())
        let dimensions = TaskPlanningDimensions(
            executionStatus:.blocked,workflowState:.review,sprintID:sprintID
        )
        XCTAssertEqual(dimensions.executionStatus,.blocked)
        XCTAssertEqual(dimensions.workflowState,.review)
        XCTAssertEqual(dimensions.sprintID,sprintID)
        let moved = TaskPlanningDimensions(
            executionStatus:dimensions.executionStatus,
            workflowState:dimensions.workflowState,
            sprintID:TeamEntityID(rawValue:UUID())
        )
        XCTAssertEqual(moved.executionStatus,dimensions.executionStatus)
        XCTAssertEqual(moved.workflowState,dimensions.workflowState)
        XCTAssertNotEqual(moved.sprintID,dimensions.sprintID)
    }
    func testPlannerTaskDecodesLegacyJSONWithoutHierarchyMetadata() throws {
        let legacy = #"{"id":1,"title":"Шаг","project":"MindFlow","result":"","minutes":30,"priority":2,"due_date":"","status":"todo","created_at":"now","updated_at":"now","completed_at":null}"#
        let decoded = try JSONDecoder().decode(PlannerTask.self,from:Data(legacy.utf8))
        XCTAssertNil(decoded.parent_task_id)
        XCTAssertNil(decoded.subtask_position)
    }
    func testProjectInputValidationCanonicalizationAndLegacyDefaults() throws {
        let checked = try ProjectInput(
            name:"  Платформа \n",goal:"  Выпустить защищённый MVP  ",
            definition_of_done:"  Сборка принята командой  ",state:.paused,
            planned_start_date:"2026-09-13",planned_end_date:"2026-10-01",
            accent:.indigo,owner:"  Андрей Романов  "
        ).validated()
        XCTAssertEqual(checked.name,"Платформа")
        XCTAssertEqual(checked.goal,"Выпустить защищённый MVP")
        XCTAssertEqual(checked.definition_of_done,"Сборка принята командой")
        XCTAssertEqual(checked.state,.paused)
        XCTAssertEqual(checked.planned_start_date,"2026-09-13")
        XCTAssertEqual(checked.planned_end_date,"2026-10-01")
        XCTAssertEqual(checked.accent,.indigo)
        XCTAssertEqual(checked.owner,"Андрей Романов")

        XCTAssertNoThrow(try ProjectInput(
            name:String(repeating:"п",count:60),goal:String(repeating:"ц",count:1_600),
            definition_of_done:String(repeating:"г",count:2_000),
            owner:String(repeating:"о",count:120)
        ).validated())
        XCTAssertThrowsError(try ProjectInput(name:" ").validated())
        XCTAssertThrowsError(try ProjectInput(name:String(repeating:"п",count:61)).validated())
        XCTAssertThrowsError(try ProjectInput(
            name:"Проект",goal:String(repeating:"ц",count:1_601)
        ).validated())
        XCTAssertThrowsError(try ProjectInput(
            name:"Проект",definition_of_done:String(repeating:"г",count:2_001)
        ).validated())
        XCTAssertThrowsError(try ProjectInput(
            name:"Проект",owner:String(repeating:"о",count:121)
        ).validated())
        XCTAssertThrowsError(try ProjectInput(name:"Проект\0").validated())
        XCTAssertThrowsError(try ProjectInput(
            name:"Проект",planned_start_date:"2026-02-30"
        ).validated())
        XCTAssertThrowsError(try ProjectInput(
            name:"Проект",planned_start_date:"2026-10-01",planned_end_date:"2026-09-30"
        ).validated())

        let legacy = #"{"id":7,"name":"Старый проект","created_at":"now","updated_at":"now"}"#
        let decoded = try JSONDecoder().decode(PlannerProject.self,from:Data(legacy.utf8))
        XCTAssertEqual(decoded.input,ProjectInput(name:"Старый проект"))
        XCTAssertEqual(decoded.created_at,"now")
        XCTAssertEqual(decoded.updated_at,"now")
    }
    func testProjectMaterialInputValidation() throws {
        let checked = try material().validated()
        XCTAssertEqual(checked.bookmark_data,Data([0,1,2,0,255]))
        XCTAssertEqual(checked.last_known_path,"/Users/test/Documents/Техническое задание.pdf")
        XCTAssertThrowsError(try material(identity:" ").validated())
        XCTAssertThrowsError(try material(bookmark:Data()).validated())
        XCTAssertThrowsError(try material(size:-1).validated())
        XCTAssertThrowsError(try material(path:"bad\0path").validated())
        XCTAssertThrowsError(try material(bookmark:Data(repeating:1,count:4 * 1024 * 1024 + 1)).validated())
    }
    func testProjectStageInputValidationAndCanonicalization() throws {
        let checked = try ProjectStageInput(
            name:"  Разработка MVP \n",goal:"  Проверить гипотезу  ",
            definition_of_done:"  Сборка передана тестировщикам  "
        ).validated()
        XCTAssertEqual(checked.name,"Разработка MVP")
        XCTAssertEqual(checked.goal,"Проверить гипотезу")
        XCTAssertEqual(checked.definition_of_done,"Сборка передана тестировщикам")
        XCTAssertNoThrow(try ProjectStageInput(
            name:String(repeating:"э",count:60),goal:String(repeating:"ц",count:1_200),
            definition_of_done:String(repeating:"г",count:2_000)
        ).validated())
        XCTAssertThrowsError(try ProjectStageInput(name:" ").validated())
        XCTAssertThrowsError(try ProjectStageInput(name:String(repeating:"э",count:61)).validated())
        XCTAssertThrowsError(try ProjectStageInput(name:"Этап",goal:String(repeating:"ц",count:1_201)).validated())
        XCTAssertThrowsError(try ProjectStageInput(
            name:"Этап",definition_of_done:String(repeating:"г",count:2_001)
        ).validated())
        XCTAssertThrowsError(try ProjectStageInput(name:"Этап\0").validated())
    }
    func testProjectStageControlsValidateAndLegacyCodableUsesSafeDefaults() throws {
        XCTAssertEqual(ProjectStageInput(name:"Новый").state,.planned)
        let checked = try ProjectStageInput(
            name:"Разработка",state:.active,planned_start_date:"2026-09-10",
            planned_end_date:"2026-09-30",accent:.indigo,wip_limit:7,
            owner:"  Андрей Романов  "
        ).validated()
        XCTAssertEqual(checked.owner,"Андрей Романов")
        XCTAssertEqual(checked.state,.active)
        XCTAssertEqual(checked.accent,.indigo)
        XCTAssertEqual(checked.wip_limit,7)
        XCTAssertThrowsError(try ProjectStageInput(
            name:"Этап",planned_start_date:"2026-10-01",planned_end_date:"2026-09-30"
        ).validated())
        XCTAssertThrowsError(try ProjectStageInput(
            name:"Этап",planned_start_date:"2026-02-30"
        ).validated())
        XCTAssertThrowsError(try ProjectStageInput(name:"Этап",wip_limit:-1).validated())
        XCTAssertThrowsError(try ProjectStageInput(name:"Этап",wip_limit:100).validated())
        XCTAssertThrowsError(try ProjectStageInput(
            name:"Этап",owner:String(repeating:"в",count:121)
        ).validated())

        let legacyInput = #"{"name":"Legacy","goal":"","definition_of_done":""}"#
        let decodedInput = try JSONDecoder().decode(
            ProjectStageInput.self,from:Data(legacyInput.utf8)
        )
        XCTAssertEqual(decodedInput.state,.automatic)
        XCTAssertEqual(decodedInput.accent,.automatic)
        XCTAssertEqual(decodedInput.planned_start_date,"")
        XCTAssertEqual(decodedInput.planned_end_date,"")
        XCTAssertEqual(decodedInput.wip_limit,0)
        XCTAssertEqual(decodedInput.owner,"")

        let legacyStage = #"{"id":4,"project_id":2,"name":"Legacy","position":0}"#
        let decodedStage = try JSONDecoder().decode(
            ProjectStage.self,from:Data(legacyStage.utf8)
        )
        XCTAssertEqual(decodedStage.state,.automatic)
        XCTAssertEqual(decodedStage.accent,.automatic)
        XCTAssertEqual(decodedStage.owner,"")
    }
    func testTaskPlanningDetailsValidationAndLegacyCodableDefaults() throws {
        XCTAssertEqual(ProjectWorkItemKind.allCases.map(\.rawValue),
                       ["task","feature","bug","research","technical_debt","documentation","testing"])
        XCTAssertEqual(ProjectWorkflowState.allCases.map(\.rawValue),
                       ["automatic","backlog","ready","in_progress","review","testing","paused"])
        XCTAssertEqual(ProjectScheduleMode.allCases.map(\.rawValue),
                       ["automatic","task","milestone"])
        let checked = try TaskPlanningDetailsInput(
            kind:.bug,state:.review,assignee:"  Ирина  ",story_points:8,
            labels:["backend","critical"],description:"  Исправить гонку данных.  ",
            schedule_mode:.milestone
        ).validated()
        XCTAssertEqual(checked.assignee,"Ирина")
        XCTAssertEqual(checked.description,"Исправить гонку данных.")
        XCTAssertEqual(checked.labels,["backend","critical"])
        XCTAssertThrowsError(try TaskPlanningDetailsInput(story_points:-1).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(story_points:101).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(
            assignee:String(repeating:"a",count:121)
        ).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(
            labels:Array(repeating:"label",count:9)
        ).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(labels:["API","api"]).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(labels:[" "]).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(
            labels:[String(repeating:"м",count:33)]
        ).validated())
        XCTAssertThrowsError(try TaskPlanningDetailsInput(
            description:String(repeating:"о",count:5_001)
        ).validated())

        let legacyDetails = try JSONDecoder().decode(
            TaskPlanningDetailsInput.self,from:Data("{}".utf8)
        )
        XCTAssertEqual(legacyDetails,TaskPlanningDetailsInput())

        let legacy = #"{"task_id":9,"project_id":3,"stage_id":null,"start_date":"","due_date":"","manual_block_reason":"","predecessor_ids":[]}"#
        let planning = try JSONDecoder().decode(TaskPlanning.self,from:Data(legacy.utf8))
        XCTAssertEqual(planning.kind,.task)
        XCTAssertEqual(planning.state,.automatic)
        XCTAssertEqual(planning.assignee,"")
        XCTAssertEqual(planning.story_points,0)
        XCTAssertEqual(planning.labels,[])
        XCTAssertEqual(planning.description,"")
        XCTAssertEqual(planning.schedule_mode,.automatic)
    }
    func testProjectNoteInputValidationKindsAndCanonicalization() throws {
        XCTAssertEqual(ProjectNoteKind.allCases.map(\.rawValue),
                       ["general","requirement","decision","risk","meeting"])
        let checked = try ProjectNoteInput(
            title:"  Решение по API  ",body:"  Используем REST для первой версии. \n",
            kind:.decision,stage_id:42,is_pinned:true,status:.resolved,
            owner:"  Андрей  ",tags:[" Backend ","ADR"],target_date:"2026-09-30",
            decision_rationale:"  Меньше рисков для MVP. ",decision_date:"2026-09-12"
        ).validated()
        XCTAssertEqual(checked.title,"Решение по API")
        XCTAssertEqual(checked.body,"Используем REST для первой версии.")
        XCTAssertEqual(checked.kind,.decision)
        XCTAssertEqual(checked.stage_id,42)
        XCTAssertTrue(checked.is_pinned)
        XCTAssertEqual(checked.status,.resolved)
        XCTAssertEqual(checked.owner,"Андрей")
        XCTAssertEqual(checked.tags,["Backend","ADR"])
        XCTAssertEqual(checked.target_date,"2026-09-30")
        XCTAssertEqual(checked.decision_rationale,"Меньше рисков для MVP.")
        XCTAssertEqual(checked.decision_date,"2026-09-12")
        XCTAssertEqual(ProjectNoteStatus.allCases.map(\.rawValue),["draft","active","resolved","archived"])
        XCTAssertEqual(ProjectRiskLevel.allCases.map(\.rawValue),
                       ["unspecified","low","medium","high","critical"])
        XCTAssertNoThrow(try ProjectNoteInput(title:"Черновик",status:.draft).validated())
        XCTAssertNoThrow(try ProjectNoteInput(title:"Архивный черновик",status:.archived).validated())
        XCTAssertNoThrow(try ProjectNoteInput(
            title:String(repeating:"з",count:160),body:String(repeating:"т",count:20_000)
        ).validated())
        XCTAssertThrowsError(try ProjectNoteInput(title:" ",body:"Текст").validated())
        XCTAssertThrowsError(try ProjectNoteInput(title:"Заметка",body:" ").validated())
        XCTAssertThrowsError(try ProjectNoteInput(
            title:String(repeating:"з",count:161),body:"Текст"
        ).validated())
        XCTAssertThrowsError(try ProjectNoteInput(
            title:"Заметка",body:String(repeating:"т",count:20_001)
        ).validated())
        XCTAssertThrowsError(try ProjectNoteInput(title:"Заметка",body:"Текст",stage_id:0).validated())
        XCTAssertThrowsError(try ProjectNoteInput(title:"Заметка",body:"Текст\0").validated())
        XCTAssertThrowsError(try ProjectNoteInput(
            title:"Заметка",body:"Текст",tags:["API"," api "]
        ).validated())
        XCTAssertThrowsError(try ProjectNoteInput(
            title:"Заметка",body:"Текст",target_date:"30.09.2026"
        ).validated())
        XCTAssertThrowsError(try ProjectNoteInput(
            title:"Встреча",body:"Текст",kind:.meeting,
            participants:Array(repeating:"Участник",count:31)
        ).validated())

        let legacy = """
        {"title":"Контекст","body":"Текст","kind":"general","stage_id":null,"is_pinned":false}
        """
        let decoded = try JSONDecoder().decode(ProjectNoteInput.self,from:Data(legacy.utf8))
        XCTAssertEqual(decoded.status,.active)
        XCTAssertEqual(decoded.owner,"")
        XCTAssertEqual(decoded.tags,[])
        XCTAssertEqual(decoded.risk_impact,.unspecified)
        XCTAssertEqual(decoded.participants,[])

        let legacyNote = """
        {"id":1,"project_id":2,"title":"Контекст","body":"Текст","kind":"general",\
        "stage_id":null,"is_pinned":false,"position":0,"created_at":"","updated_at":""}
        """
        let decodedNote = try JSONDecoder().decode(ProjectNote.self,from:Data(legacyNote.utf8))
        XCTAssertEqual(decodedNote.status,.active)
        XCTAssertEqual(decodedNote.owner,"")
        XCTAssertEqual(decodedNote.action_items,[])
    }
}

final class SchedulerTests:XCTestCase {
    func testBusyMergeClipAndDashes() throws {
        XCTAssertEqual(try Scheduler.busy("09:00–10:30\n10:20 — 11:00\n13:00-14:00",start:600,end:720),[BusyInterval(600,660)])
    }
    func testInvalidBusy() {
        for raw in ["hello","11:00-10:00","10:00-11:00-12:00","25:00-26:00"] {
            XCTAssertThrowsError(try Scheduler.busy(raw,start:600,end:720))
        }
    }
    func testTwoHours() throws {
        let p = try Scheduler.make(tasks:[task(minutes:60),task(2,minutes:60)],settings:settings())
        XCTAssertEqual(p.work_minutes,100); XCTAssertEqual(p.remaining_minutes,20); XCTAssertEqual(p.blocks.last?.end,"12:00")
    }
    func testCompletedExcluded() throws {
        let p = try Scheduler.make(tasks:[task(status:"done")],settings:settings())
        XCTAssertTrue(p.blocks.isEmpty); XCTAssertEqual(p.work_minutes,0)
    }
    func testProjectFilter() throws {
        var s = settings(); s.project = "Учёба"
        let p = try Scheduler.make(tasks:[task(),task(2,project:"Учёба")],settings:s)
        XCTAssertEqual(p.blocks.filter{$0.kind == "work"}.map(\.task_id),[2])
    }
    func testDeadlineBeforePriority() throws {
        let p = try Scheduler.make(tasks:[task(priority:1),task(2,priority:3,due:"2026-09-11")],settings:settings())
        XCTAssertEqual(p.blocks.first?.task_id,2)
    }
    func testFullyBusy() throws {
        var s = settings(); s.busy = "08:00-18:00"
        let p = try Scheduler.make(tasks:[task()],settings:s)
        XCTAssertEqual(p.work_minutes,0); XCTAssertEqual(p.remaining_minutes,30)
    }
    func testNoTrailingBreakAfterLastTask() throws {
        let p = try Scheduler.make(tasks:[task(minutes:30)],settings:settings())
        XCTAssertEqual(p.blocks.count,1)
    }
    func testInvalidWindowAndFocus() {
        var s = settings(); s.end = "09:00"
        XCTAssertThrowsError(try Scheduler.make(tasks:[],settings:s))
        s = settings(); s.focus = 14; XCTAssertThrowsError(try Scheduler.make(tasks:[],settings:s))
        s = settings(); s.pause = -1; XCTAssertThrowsError(try Scheduler.make(tasks:[],settings:s))
    }
    func testDuplicateIDsRejected() {
        XCTAssertThrowsError(try Scheduler.make(tasks:[task(),task()],settings:settings()))
    }
    func testRandomizedConservationAndNonOverlap() throws {
        var seed:UInt64 = 18
        func next(_ upper:Int) -> Int { seed = seed &* 6364136223846793005 &+ 1; return Int((seed >> 32) % UInt64(upper)) }
        for _ in 0..<500 {
            let tasks = (0..<next(13)).map { task(Int64($0+1),minutes:5+next(196),priority:1+next(3)) }
            var s = settings(); s.start = "09:00"; s.end = "18:00"; s.focus = 15+next(106); s.pause = next(31)
            s.busy = "10:10-10:45\n12:00-13:05\n15:30-16:20"
            let p = try Scheduler.make(tasks:tasks,settings:s)
            var last = 540; var scheduled:[Int64:Int] = [:]
            for b in p.blocks {
                let start = try Validation.clock(b.start), end = try Validation.clock(b.end)
                XCTAssertGreaterThanOrEqual(start,last); XCTAssertGreaterThan(end,start); XCTAssertLessThanOrEqual(end,1080)
                XCTAssertEqual(b.minutes,end-start)
                if b.kind == "work",let id = b.task_id { scheduled[id,default:0] += b.minutes; XCTAssertLessThanOrEqual(b.minutes,s.focus) }
                last = end
            }
            let left = Dictionary(uniqueKeysWithValues:p.remaining.map{($0.task_id,$0.minutes)})
            for t in tasks { XCTAssertEqual(scheduled[t.id,default:0]+left[t.id,default:0],t.minutes) }
            XCTAssertEqual(p.work_minutes+p.remaining_minutes,tasks.reduce(0){$0+$1.minutes})
        }
    }
}

final class StoreTests:XCTestCase {
    var directory:URL!
    var url:URL { directory.appendingPathComponent("planner.sqlite3") }
    var store:PlannerStore!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try PlannerStore(url:url,backupBeforeNative:false)
    }
    override func tearDownWithError() throws { store = nil; try FileManager.default.removeItem(at:directory) }
    func export() throws -> [String:Any] { try XCTUnwrap(JSONSerialization.jsonObject(with:store.exportJSON()) as? [String:Any]) }
    func testPersistAndStatus() throws {
        let id = try store.addTask(input())
        let second = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try second.tasks().first?.title,input().title)
        try second.setStatus(id:id,status:"done"); XCTAssertNotNil(try store.tasks().first?.completed_at)
        try second.setStatus(id:id,status:"todo"); XCTAssertNil(try store.tasks().first?.completed_at)
    }
    func testTeamDirectoryAllowsDuplicateNamesAndPreservesStableIdentity() throws {
        let first = try store.createTeamMember(input:TeamMemberInput(
            displayName:"Мария Иванова",jobTitle:"Backend"
        ))
        let second = try store.createTeamMember(input:TeamMemberInput(
            displayName:"Мария Иванова",jobTitle:"QA"
        ))
        XCTAssertNotEqual(first.id,second.id)
        XCTAssertEqual(try store.teamDirectory().members.count,2)

        let updated = try store.updateTeamMember(
            id:first.id,input:TeamMemberInput(displayName:"Мария Петрова",jobTitle:"Backend")
        )
        XCTAssertEqual(updated.id,first.id)
        XCTAssertEqual(updated.metadata.version,first.metadata.version+1)
        XCTAssertEqual(try store.teamDirectory().members.map(\.id).sorted(),[first.id,second.id].sorted())

        let disposable = try store.createTeamMember(input:TeamMemberInput(displayName:"Временный"))
        XCTAssertEqual(try store.removeTeamMember(id:disposable.id),.hardDelete)
        XCTAssertNil(try store.teamDirectory().members.first { $0.id == disposable.id })
    }
    func testRemovingMemberWithPersistedHistoryArchivesIdentityAndLinks() throws {
        let project = try store.createProject(input:ProjectInput(name:"Историческая команда")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Руководитель"))
        let former = try store.createTeamMember(input:TeamMemberInput(displayName:"Бывший исполнитель"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:former.id,role:.member)
        let taskID = try store.addTask(TaskInput(
            title:"Историческая задача",project:project.name,result:"Связь сохранена"
        ))
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:former.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:nil
        )

        XCTAssertEqual(try store.removeTeamMember(id:former.id),.archive)
        let snapshot = try store.teamDirectory()
        XCTAssertEqual(snapshot.members.first { $0.id == former.id }?.isActive,false)
        XCTAssertEqual(
            snapshot.memberships.first { $0.memberID == former.id }?.metadata.isArchived,true
        )
        XCTAssertTrue(snapshot.assignments.contains {
            $0.memberID == former.id && $0.targetKind == .task && $0.targetID == taskID &&
                $0.responsibility == .primaryAssignee && !$0.isActive
        })
    }
    func testCreateProjectMemberRollsBackDirectoryCardWhenMembershipInsertFails() throws {
        let project = try store.createProject(input:ProjectInput(name:"Атомарная команда")).project
        try executeSQLiteSQL(at:url,sql:"""
        CREATE TRIGGER reject_test_project_membership
        BEFORE INSERT ON project_memberships
        BEGIN
          SELECT RAISE(ABORT,'forced membership failure');
        END;
        """)

        XCTAssertThrowsError(try store.createProjectMember(
            projectID:project.id,
            input:TeamMemberInput(displayName:"Не должен остаться")
        ))

        let directory = try store.teamDirectory()
        XCTAssertFalse(directory.members.contains { $0.displayName == "Не должен остаться" })
        XCTAssertTrue(directory.memberships.filter { $0.projectID == project.id }.isEmpty)
        XCTAssertTrue(directory.assignments.filter { $0.projectID == project.id }.isEmpty)
    }
    func testTransferExecutingAssignmentPromotesActiveViewerAtomically() throws {
        let project = try store.createProject(input:ProjectInput(name:"Передача наблюдателю")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Руководитель"))
        let source = try store.createTeamMember(input:TeamMemberInput(displayName:"Исполнитель"))
        let viewer = try store.createTeamMember(input:TeamMemberInput(displayName:"Наблюдатель"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:source.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:viewer.id,role:.viewer)
        let taskID = try store.addTask(TaskInput(
            title:"Передать реализацию",project:project.name,result:"Готово"
        ))
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:source.id
        )

        let directory = try store.transferTeamMemberAssignments(from:source.id,to:viewer.id)

        XCTAssertEqual(directory.memberships.first {
            $0.projectID == project.id && $0.memberID == viewer.id && !$0.metadata.isArchived
        }?.role,.member)
        XCTAssertTrue(directory.assignments.contains {
            $0.projectID == project.id && $0.targetKind == .task && $0.targetID == taskID &&
                $0.memberID == viewer.id && $0.responsibility == .primaryAssignee && $0.isActive
        })
        XCTAssertFalse(directory.assignments.contains {
            $0.memberID == source.id && $0.responsibility == .primaryAssignee && $0.isActive
        })
    }
    func testMergeTeamMembersConsolidatesGraphAndArchivesDuplicateIdentity() throws {
        let first = try store.createProject(input:ProjectInput(name:"Merge A")).project
        let second = try store.createProject(input:ProjectInput(name:"Merge B")).project
        let archived = try store.createProject(input:ProjectInput(name:"Merge Archive")).project
        let source = try store.createTeamMember(input:TeamMemberInput(
            displayName:"Мария Иванова",email:"old@example.test"
        ))
        let survivor = try store.createTeamMember(input:TeamMemberInput(
            displayName:"Мария И.",email:"current@example.test"
        ))
        let secondOwner = try store.createTeamMember(input:TeamMemberInput(displayName:"Владелец B"))

        _ = try store.addProjectMember(projectID:first.id,memberID:source.id,role:.owner)
        _ = try store.addProjectMember(projectID:first.id,memberID:survivor.id,role:.member)
        _ = try store.addProjectMember(projectID:second.id,memberID:secondOwner.id,role:.owner)
        _ = try store.addProjectMember(projectID:second.id,memberID:source.id,role:.manager)
        _ = try store.addProjectMember(projectID:archived.id,memberID:source.id,role:.owner)

        let taskID = try store.addTask(TaskInput(
            title:"Устранить дубль",project:first.name,result:"Одна карточка"
        ))
        _ = try store.setTaskTeamAssignment(
            projectID:first.id,taskID:taskID,
            assignment:TaskTeamAssignment(
                primaryAssigneeID:source.id,collaboratorIDs:[survivor.id]
            )
        )
        let meeting = try store.addProjectNote(
            input:ProjectNoteInput(title:"Синк",body:"Решение",kind:.meeting),to:first.id
        )
        _ = try store.setTeamParticipants(
            projectID:first.id,targetKind:.note,targetID:meeting.id,
            responsibility:.meetingParticipant,memberIDs:[source.id,survivor.id]
        )
        _ = try store.setProjectArchived(id:archived.id,isArchived:true)

        let beforeMerge = try store.teamDirectory()
        let sourceMembershipsBefore = beforeMerge.memberships.filter { $0.memberID == source.id }
        let sourceAssignmentsBefore = beforeMerge.assignments.filter { $0.memberID == source.id }
        let survivorBefore = try XCTUnwrap(beforeMerge.members.first { $0.id == survivor.id })
        let survivorParticipantID = try XCTUnwrap(beforeMerge.assignments.first {
            $0.memberID == survivor.id && $0.targetKind == .note &&
                $0.targetID == meeting.id && $0.responsibility == .meetingParticipant
        }?.id)
        let survivorCollaboratorID = try XCTUnwrap(beforeMerge.assignments.first {
            $0.memberID == survivor.id && $0.targetKind == .task &&
                $0.targetID == taskID && $0.responsibility == .collaborator
        }?.id)

        let preview = try store.teamMemberMergePreview(from:source.id,into:survivor.id)
        XCTAssertEqual(preview.activeProjectCount,2)
        XCTAssertEqual(preview.activeMembershipCount,2)
        XCTAssertEqual(preview.activeAssignmentCount,3)
        XCTAssertEqual(preview.ownerTransferCount,1)

        let result = try store.mergeTeamMembers(from:source.id,into:survivor.id)
        let graph = result.directory
        XCTAssertEqual(result.preview,preview)
        XCTAssertFalse(try XCTUnwrap(graph.members.first { $0.id == source.id }).isActive)
        XCTAssertEqual(try XCTUnwrap(graph.members.first { $0.id == survivor.id }),survivorBefore,
                       "Карточка survivor и её UUID не должны перезаписываться.")
        XCTAssertFalse(graph.memberships.contains { $0.memberID == source.id && !$0.metadata.isArchived })
        for membership in sourceMembershipsBefore {
            let historical = try XCTUnwrap(graph.memberships.first { $0.id == membership.id })
            XCTAssertTrue(historical.metadata.isArchived)
            XCTAssertEqual(historical.role,membership.role,
                           "Мягкое объединение должно сохранить исходную роль в истории membership.")
        }
        for assignment in sourceAssignmentsBefore {
            let historical = try XCTUnwrap(graph.assignments.first { $0.id == assignment.id })
            XCTAssertTrue(historical.metadata.isArchived)
            XCTAssertEqual(historical.memberID,source.id)
            XCTAssertEqual(historical.targetKind,assignment.targetKind)
            XCTAssertEqual(historical.targetID,assignment.targetID)
            XCTAssertEqual(historical.responsibility,assignment.responsibility)
        }
        XCTAssertEqual(graph.memberships.first {
            $0.projectID == first.id && $0.memberID == survivor.id && !$0.metadata.isArchived
        }?.role,.owner)
        XCTAssertEqual(graph.memberships.first {
            $0.projectID == second.id && $0.memberID == survivor.id && !$0.metadata.isArchived
        }?.role,.manager)
        XCTAssertFalse(graph.memberships.contains {
            $0.projectID == archived.id && $0.memberID == survivor.id
        },"Архивная команда остаётся историей исходного UUID.")
        XCTAssertFalse(graph.assignments.contains { $0.memberID == source.id && $0.isActive })
        XCTAssertEqual(graph.assignments.filter {
            $0.targetKind == .task && $0.targetID == taskID && $0.isActive &&
                $0.memberID == survivor.id && $0.responsibility == .primaryAssignee
        }.count,1)
        XCTAssertFalse(graph.assignments.contains {
            $0.targetKind == .task && $0.targetID == taskID && $0.isActive &&
                $0.memberID == survivor.id && $0.responsibility == .collaborator
        })
        XCTAssertEqual(graph.assignments.filter {
            $0.targetKind == .note && $0.targetID == meeting.id && $0.isActive &&
                $0.memberID == survivor.id && $0.responsibility == .meetingParticipant
        }.count,1)
        XCTAssertTrue(graph.assignments.contains {
            $0.id == survivorParticipantID && $0.isActive
        },"Совпадающая связь survivor должна сохранить свой UUID.")
        XCTAssertTrue(graph.assignments.contains {
            $0.id == survivorCollaboratorID && !$0.isActive
        },"Конфликт collaborator/primary должен остаться в архивной истории.")

        store = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try store.teamDirectory(),graph)
    }
    func testMergeTeamMembersRollsBackEveryChangeWhenArchivalFails() throws {
        let project = try store.createProject(input:ProjectInput(name:"Merge rollback")).project
        let source = try store.createTeamMember(input:TeamMemberInput(displayName:"Дубликат"))
        let survivor = try store.createTeamMember(input:TeamMemberInput(displayName:"Основная карточка"))
        _ = try store.addProjectMember(projectID:project.id,memberID:source.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:survivor.id,role:.member)
        let taskID = try store.addTask(TaskInput(
            title:"Проверить rollback",project:project.name,result:"Граф прежний"
        ))
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:source.id
        )
        let before = try store.teamDirectory()
        store.teamMergeCheckpointForTesting = { checkpoint in
            if checkpoint == "teamMerge.beforeArchiveSource" {
                throw PlannerError.model("forced merge rollback")
            }
        }
        XCTAssertThrowsError(try store.mergeTeamMembers(from:source.id,into:survivor.id))
        store.teamMergeCheckpointForTesting = nil
        XCTAssertEqual(try store.teamDirectory(),before)
        XCTAssertThrowsError(try store.mergeTeamMembers(from:source.id,into:source.id))
    }
    func testMergeTeamMembersRejectsInactiveAndCrossWorkspaceCardsWithoutMutation() throws {
        let source = try store.createTeamMember(input:TeamMemberInput(displayName:"Источник"))
        let inactive = try store.createTeamMember(input:TeamMemberInput(displayName:"Архивная карточка"))
        _ = try store.setTeamMemberActive(id:inactive.id,isActive:false)
        let beforeInactiveAttempt = try store.teamDirectory()

        XCTAssertThrowsError(try store.teamMemberMergePreview(from:source.id,into:inactive.id))
        XCTAssertThrowsError(try store.mergeTeamMembers(from:source.id,into:inactive.id))
        XCTAssertEqual(try store.teamDirectory(),beforeInactiveAttempt)

        let otherWorkspaceID = TeamEntityID(
            rawValue:try XCTUnwrap(UUID(uuidString:"f3000000-0000-0000-0000-000000000002"))
        )
        let stamp = PlannerClock.now()
        try executeSQL(at:url,sql:"""
        INSERT INTO team_workspaces(id,name,created_at,updated_at,version,archived_at)
        VALUES('\(otherWorkspaceID.storageValue)','Другое пространство','\(stamp)','\(stamp)',1,NULL)
        """)
        let other = try store.createTeamMember(
            workspaceID:otherWorkspaceID,input:TeamMemberInput(displayName:"Другой workspace")
        )
        let beforeWorkspaceAttempt = try store.teamDirectory()

        XCTAssertThrowsError(try store.teamMemberMergePreview(from:source.id,into:other.id))
        XCTAssertThrowsError(try store.mergeTeamMembers(from:source.id,into:other.id))
        XCTAssertEqual(try store.teamDirectory(),beforeWorkspaceAttempt)
    }
    func testArchivedProjectDuplicationRemapsTypedTargetsAndPreservesIdentityAndFallbacks() throws {
        let created = try store.createProject(
            input:ProjectInput(name:"Архивный источник",owner:"Legacy project owner"),
            initialStages:[ProjectStageInput(name:"Разработка",owner:"Legacy stage owner")]
        )
        let projectID = created.project.id
        let stageID = try XCTUnwrap(created.stages.first?.id)
        let taskID = try store.addTask(TaskInput(
            title:"Реализовать API",project:created.project.name,result:"Готовый endpoint"
        ))
        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:stageID,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[],
            details:TaskPlanningDetailsInput(assignee:"Legacy task assignee")
        )
        let note = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Синк",body:"Решения",kind:.meeting,
                owner:"Legacy note owner",participants:["Legacy participant","..."]
            ),to:projectID
        )
        let lead = try store.createTeamMember(input:TeamMemberInput(displayName:"Алексей"))
        let participant = try store.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
        _ = try store.addProjectMember(projectID:projectID,memberID:lead.id,role:.owner)
        _ = try store.addProjectMember(projectID:projectID,memberID:participant.id,role:.member)
        _ = try store.setTeamAssignment(
            projectID:projectID,targetKind:.stage,targetID:stageID,
            responsibility:.stageOwner,memberID:lead.id
        )
        _ = try store.setTaskTeamAssignment(
            projectID:projectID,taskID:taskID,
            assignment:TaskTeamAssignment(
                primaryAssigneeID:lead.id,collaboratorIDs:[participant.id]
            )
        )
        _ = try store.setTeamAssignment(
            projectID:projectID,targetKind:.note,targetID:note.id,
            responsibility:.noteOwner,memberID:lead.id
        )
        _ = try store.setTeamParticipants(
            projectID:projectID,targetKind:.note,targetID:note.id,
            responsibility:.meetingParticipant,memberIDs:[participant.id]
        )
        try executeSQLiteSQL(at:url,sql:"""
        UPDATE project_details SET owner='Legacy project owner' WHERE project_id=\(projectID);
        UPDATE project_stage_controls SET owner='Legacy stage owner' WHERE stage_id=\(stageID);
        UPDATE task_planning_details SET assignee='Legacy task assignee' WHERE task_id=\(taskID);
        UPDATE project_note_details
        SET owner='Legacy note owner',participants_json='["Legacy participant","..."]'
        WHERE note_id=\(note.id);
        """)
        _ = try store.setProjectArchived(id:projectID,isArchived:true)
        let sourcePlanning = try store.projectPlanning(projectID:projectID)
        let sourceDirectory = try store.teamDirectory()
        let sourceMemberships = sourceDirectory.memberships.filter { $0.projectID == projectID }
        let sourceAssignments = sourceDirectory.assignments.filter { $0.projectID == projectID }

        let copied = try store.duplicateProject(projectID:projectID)
        let copiedProjectID = copied.planning.project.id
        let directory = try store.teamDirectory()

        XCTAssertFalse(copied.planning.project.isArchived)
        XCTAssertEqual(copied.planning.project.owner,"Legacy project owner")
        XCTAssertEqual(copied.planning.stages.first?.owner,"Legacy stage owner")
        XCTAssertEqual(copied.planning.task_planning.first?.assignee,"Legacy task assignee")
        XCTAssertEqual(copied.planning.notes.first?.owner,"Legacy note owner")
        XCTAssertEqual(copied.planning.notes.first?.participants,["Legacy participant","..."])
        XCTAssertEqual(Set(copied.team_member_ids_by_ref.values),Set([lead.id,participant.id]))

        let copiedMemberships = directory.memberships.filter {
            $0.projectID == copiedProjectID && !$0.metadata.isArchived
        }
        XCTAssertEqual(Set(copiedMemberships.map(\.memberID)),Set([lead.id,participant.id]))
        let copiedAssignments = directory.assignments.filter {
            $0.projectID == copiedProjectID && $0.isActive
        }
        XCTAssertEqual(Set(copiedAssignments.map(\.memberID)),Set([lead.id,participant.id]))
        let copiedStageIDs = Set(copied.planning.stages.map(\.id))
        let copiedTaskIDs = Set(copied.planning.tasks.map(\.id))
        let copiedNoteIDs = Set(copied.planning.notes.map(\.id))
        for assignment in copiedAssignments {
            switch assignment.targetKind {
            case .project:XCTAssertEqual(assignment.targetID,copiedProjectID)
            case .stage:XCTAssertTrue(copiedStageIDs.contains(assignment.targetID))
            case .task:XCTAssertTrue(copiedTaskIDs.contains(assignment.targetID))
            case .note:XCTAssertTrue(copiedNoteIDs.contains(assignment.targetID))
            }
        }
        XCTAssertEqual(
            directory.memberships.filter { $0.projectID == projectID },sourceMemberships,
            "Дублирование не должно менять membership архивного источника."
        )
        XCTAssertEqual(
            directory.assignments.filter { $0.projectID == projectID },sourceAssignments,
            "Дублирование не должно менять назначения архивного источника."
        )
        XCTAssertEqual(try store.projectPlanning(projectID:projectID),sourcePlanning)
    }
    func testArchiveRestoreWithoutDeactivationLeavesTeamGraphByteForByteStable() throws {
        let created = try store.createProject(
            input:ProjectInput(name:"Команда без мутаций"),
            initialStages:[ProjectStageInput(name:"Разработка")]
        )
        let stageID = try XCTUnwrap(created.stages.first?.id)
        let taskID = try store.addTask(TaskInput(
            title:"Задача",project:created.project.name,result:"Результат"
        ))
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Владелец"))
        let contributor = try store.createTeamMember(input:TeamMemberInput(displayName:"Исполнитель"))
        _ = try store.addProjectMember(projectID:created.project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(
            projectID:created.project.id,memberID:contributor.id,role:.member
        )
        _ = try store.setTeamAssignment(
            projectID:created.project.id,targetKind:.stage,targetID:stageID,
            responsibility:.stageOwner,memberID:owner.id
        )
        _ = try store.setTaskTeamAssignment(
            projectID:created.project.id,taskID:taskID,
            assignment:TaskTeamAssignment(
                primaryAssigneeID:contributor.id,watcherIDs:[owner.id]
            )
        )
        let before = try store.teamDirectory()

        _ = try store.setProjectArchived(id:created.project.id,isArchived:true)
        XCTAssertEqual(try store.teamDirectory(),before)
        _ = try store.setProjectArchived(id:created.project.id,isArchived:false)
        XCTAssertEqual(try store.teamDirectory(),before)

        store = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try store.teamDirectory(),before)
    }
    func testArchivedProjectAssignmentsAreHistoricalDuringTransferAndDeactivation() throws {
        let project = try store.createProject(input:ProjectInput(name:"Архивная команда")).project
        let source = try store.createTeamMember(input:TeamMemberInput(displayName:"Прежний владелец"))
        let destination = try store.createTeamMember(input:TeamMemberInput(displayName:"Новый владелец"))
        _ = try store.addProjectMember(projectID:project.id,memberID:source.id,role:.owner)
        let stage = try store.createProjectStage(
            input:ProjectStageInput(name:"Исторический этап"),to:project.id
        )
        let taskID = try store.addTask(TaskInput(
            title:"Историческая задача",project:project.name,result:"Контекст сохранён"
        ))
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.stage,targetID:stage.id,
            responsibility:.stageOwner,memberID:source.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:source.id
        )
        _ = try store.setProjectArchived(id:project.id,isArchived:true)

        let archivedSnapshot = try store.teamDirectory()
        let sourceAssignments = archivedSnapshot.assignments.filter {
            $0.projectID == project.id && $0.memberID == source.id && $0.isActive
        }
        XCTAssertEqual(sourceAssignments.count,3)
        let impact = try store.teamMemberImpact(source.id)
        XCTAssertEqual(impact.activeAssignmentCount,0)
        XCTAssertTrue(impact.activeProjectIDs.isEmpty)

        let afterTransfer = try store.transferTeamMemberAssignments(
            from:source.id,to:destination.id
        )
        XCTAssertEqual(afterTransfer,archivedSnapshot,
                       "Передача не должна переписывать связи архивного проекта.")

        _ = try store.setTeamMemberActive(id:source.id,isActive:false)
        let deactivated = try store.teamDirectory()
        XCTAssertFalse(try XCTUnwrap(deactivated.members.first { $0.id == source.id }).isActive)
        XCTAssertFalse(deactivated.assignments.contains {
            $0.projectID == project.id && $0.memberID == source.id && $0.isActive
        })
        XCTAssertEqual(deactivated.assignments.filter {
            $0.projectID == project.id && $0.memberID == source.id && !$0.isActive
        }.count,sourceAssignments.count)
        XCTAssertTrue(deactivated.memberships.contains {
            $0.projectID == project.id && $0.memberID == source.id && $0.metadata.isArchived
        })

        store = try PlannerStore(url:url,backupBeforeNative:false)
        _ = try store.setProjectArchived(id:project.id,isArchived:false)
        let owner = try store.setProjectOwner(projectID:project.id,memberID:destination.id)
        XCTAssertEqual(owner.role,.owner)
        let restored = try store.teamDirectory()
        XCTAssertTrue(restored.assignments.contains {
            $0.projectID == project.id && $0.memberID == destination.id && $0.isActive &&
                $0.targetKind == .project && $0.responsibility == .projectOwner
        })
        XCTAssertFalse(restored.assignments.contains {
            $0.projectID == project.id && $0.memberID == source.id && $0.isActive
        })
        XCTAssertEqual(restored.assignments.filter {
            $0.projectID == project.id && $0.memberID == source.id && !$0.isActive
        }.count,sourceAssignments.count)
    }
    func testProjectTeamRolesAssignmentsTransferAndDeactivationAreConsistent() throws {
        let project = try store.createProject(input:ProjectInput(name:"Командный проект")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Алексей",jobTitle:"Lead"))
        let engineer = try store.createTeamMember(input:TeamMemberInput(displayName:"Ирина",jobTitle:"Engineer"))
        let observer = try store.createTeamMember(input:TeamMemberInput(displayName:"Олег",jobTitle:"Stakeholder"))
        XCTAssertEqual(try store.addProjectMember(projectID:project.id,memberID:owner.id).role,.owner)
        XCTAssertEqual(try store.addProjectMember(
            projectID:project.id,memberID:engineer.id,role:.manager
        ).role,.manager)
        XCTAssertEqual(try store.addProjectMember(
            projectID:project.id,memberID:observer.id,role:.viewer
        ).role,.viewer)

        let stage = try store.createProjectStage(
            input:ProjectStageInput(name:"Разработка"),to:project.id
        )
        let taskID = try store.addTask(TaskInput(title:"API",project:project.name,result:"Готово"))
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.stage,targetID:stage.id,
            responsibility:.stageOwner,memberID:owner.id
        )
        XCTAssertThrowsError(try store.setTeamAssignment(
            projectID:project.id,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:observer.id
        ))
        let saved = try store.setTaskTeamAssignment(
            projectID:project.id,taskID:taskID,
            assignment:TaskTeamAssignment(
                primaryAssigneeID:owner.id,collaboratorIDs:[engineer.id],watcherIDs:[observer.id]
            )
        )
        XCTAssertEqual(saved.assignments.filter(\.isActive).count,5)
        XCTAssertThrowsError(try store.updateProjectMembershipRole(
            projectID:project.id,memberID:engineer.id,role:.viewer
        ))
        XCTAssertThrowsError(try store.setTeamMemberActive(id:owner.id,isActive:false))

        let transferred = try store.transferTeamMemberAssignments(from:owner.id,to:engineer.id)
        XCTAssertFalse(transferred.assignments.contains { $0.isActive && $0.memberID == owner.id })
        XCTAssertEqual(
            transferred.memberships.first {
                $0.projectID == project.id && $0.memberID == engineer.id && !$0.metadata.isArchived
            }?.role,.owner
        )
        XCTAssertNoThrow(try store.setTeamMemberActive(id:owner.id,isActive:false))
        XCTAssertFalse(try XCTUnwrap(store.teamDirectory().members.first { $0.id == owner.id }).isActive)
    }
    func testNoteOwnersAndMeetingParticipantsKeepHistoryAcrossKindChange() throws {
        let project = try store.createProject(input:ProjectInput(name:"Встречи")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
        let participant = try store.createTeamMember(input:TeamMemberInput(displayName:"Павел"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id)
        _ = try store.addProjectMember(projectID:project.id,memberID:participant.id)
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Синк",body:"Решения",kind:.meeting),to:project.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.noteOwner,memberID:owner.id
        )
        _ = try store.setTeamParticipants(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.meetingParticipant,memberIDs:[owner.id,participant.id]
        )
        var changed = note.input
        changed.kind = .decision
        changed.decision_rationale = "Принято"
        _ = try store.updateProjectNote(id:note.id,input:changed)
        let assignments = try store.teamDirectory().assignments.filter { $0.targetID == note.id }
        XCTAssertEqual(assignments.filter { $0.responsibility == .noteOwner && $0.isActive }.count,1)
        XCTAssertEqual(assignments.filter { $0.responsibility == .meetingParticipant && $0.isActive }.count,0)
        XCTAssertEqual(assignments.filter { $0.responsibility == .meetingParticipant }.count,2)
    }
    func testTeamDirectoryJSONRoundTripAndLegacyTextIsNotIdentity() throws {
        let project = try store.createProject(input:ProjectInput(name:"Экспорт",owner:"Старое имя")).project
        let member = try store.createTeamMember(input:TeamMemberInput(
            displayName:"Старое имя",jobTitle:"Архитектор",email:"member@example.test"
        ))
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id)
        let data = try store.exportJSON()

        let importedURL = directory.appendingPathComponent("imported.sqlite3")
        let imported = try PlannerStore(url:importedURL,backupBeforeNative:false)
        _ = try imported.replaceAllData(withJSON:data)
        let directory = try imported.teamDirectory()
        XCTAssertEqual(directory.members.map(\.id),[member.id])
        XCTAssertEqual(directory.members.first?.email,"member@example.test")
        XCTAssertEqual(directory.memberships.first?.memberID,member.id)
        XCTAssertEqual(directory.assignments.first?.responsibility,.projectOwner)
        XCTAssertEqual(try imported.project(named:project.name)?.owner,"")
    }
    func testCompoundStageEditorCommitsOwnerAndRollsBackGeneratedStageID() throws {
        let project = try store.createProject(input:ProjectInput(name:"Атомарный этап")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id)

        let saved = try store.saveProjectStageAndTeam(
            projectID:project.id,stageID:nil,
            input:ProjectStageInput(name:"Разработка",goal:"Рабочая версия"),
            ownerID:owner.id
        )
        let stage = try XCTUnwrap(saved.planning.stages.first)
        XCTAssertTrue(saved.teamDirectory.assignments.contains {
            $0.isActive && $0.targetKind == .stage && $0.targetID == stage.id &&
                $0.responsibility == .stageOwner && $0.memberID == owner.id
        })

        store.compoundEditorCheckpointForTesting = { checkpoint in
            guard checkpoint == "stage.afterRecord" else { return }
            throw PlannerError.storage("forced compound stage failure")
        }
        XCTAssertThrowsError(try store.saveProjectStageAndTeam(
            projectID:project.id,stageID:nil,input:ProjectStageInput(name:"Не сохранять"),
            ownerID:owner.id
        ))
        store.compoundEditorCheckpointForTesting = nil

        XCTAssertEqual(try store.projectStages(projectID:project.id).map(\.name),["Разработка"])
        XCTAssertEqual(
            try store.teamDirectory().assignments.filter {
                $0.isActive && $0.targetKind == .stage && $0.responsibility == .stageOwner
            }.count,1
        )
    }
    func testCompoundNoteEditorCommitsTypedLinksClearsMeetingAndRollsBackCreation() throws {
        let project = try store.createProject(input:ProjectInput(name:"Атомарная заметка")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
        let participant = try store.createTeamMember(input:TeamMemberInput(displayName:"Павел"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id)
        _ = try store.addProjectMember(projectID:project.id,memberID:participant.id)

        let saved = try store.saveProjectNoteAndTeam(
            projectID:project.id,noteID:nil,
            input:ProjectNoteInput(title:"Синк",body:"Решения",kind:.meeting),
            ownerID:owner.id,meetingParticipantIDs:[owner.id,participant.id]
        )
        let note = try XCTUnwrap(saved.planning.notes.first)
        XCTAssertEqual(saved.teamDirectory.assignments.filter {
            $0.isActive && $0.targetKind == .note && $0.targetID == note.id &&
                $0.responsibility == .meetingParticipant
        }.count,2)
        XCTAssertTrue(saved.teamDirectory.assignments.contains {
            $0.isActive && $0.targetID == note.id && $0.responsibility == .noteOwner &&
                $0.memberID == owner.id
        })

        var decision = note.input
        decision.kind = .decision
        decision.decision_rationale = "Зафиксировано"
        let changed = try store.saveProjectNoteAndTeam(
            projectID:project.id,noteID:note.id,input:decision,ownerID:owner.id,
            meetingParticipantIDs:[participant.id]
        )
        XCTAssertFalse(changed.teamDirectory.assignments.contains {
            $0.isActive && $0.targetID == note.id && $0.responsibility == .meetingParticipant
        })
        XCTAssertEqual(changed.teamDirectory.assignments.filter {
            $0.targetID == note.id && $0.responsibility == .meetingParticipant
        }.count,2,"Historical meeting links must be archived, not deleted.")

        store.compoundEditorCheckpointForTesting = { checkpoint in
            guard checkpoint == "note.afterRecord" else { return }
            throw PlannerError.storage("forced compound note failure")
        }
        XCTAssertThrowsError(try store.saveProjectNoteAndTeam(
            projectID:project.id,noteID:nil,
            input:ProjectNoteInput(title:"Не сохранять",kind:.meeting),
            ownerID:owner.id,meetingParticipantIDs:[participant.id]
        ))
        store.compoundEditorCheckpointForTesting = nil
        XCTAssertEqual(try store.projectNotes(projectID:project.id).map(\.title),["Синк"])
    }
    func testCompoundTaskEditorCommitsAllAxesAndRollsBackPlanningBeforeTeamWrite() throws {
        let project = try store.createProject(input:ProjectInput(name:"Атомарная задача")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Руководитель"))
        let collaborator = try store.createTeamMember(input:TeamMemberInput(displayName:"Инженер"))
        let viewer = try store.createTeamMember(input:TeamMemberInput(displayName:"Наблюдатель"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id)
        _ = try store.addProjectMember(projectID:project.id,memberID:collaborator.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:viewer.id,role:.viewer)
        let taskID = try store.addTask(TaskInput(
            title:"API",project:project.name,result:"Готово",minutes:30
        ))
        let assignment = TaskTeamAssignment(
            primaryAssigneeID:owner.id,collaboratorIDs:[collaborator.id],watcherIDs:[viewer.id]
        )
        let saved = try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:nil,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[],details:TaskPlanningDetailsInput(),
            remainingMinutes:45,priority:3,teamAssignment:assignment
        )
        XCTAssertEqual(saved.planning.tasks.first(where:{ $0.id == taskID })?.minutes,45)
        XCTAssertEqual(saved.teamDirectory.assignments.filter {
            $0.isActive && $0.targetKind == .task && $0.targetID == taskID
        }.count,3)

        store.compoundEditorCheckpointForTesting = { checkpoint in
            guard checkpoint == "task.afterPlanning" else { return }
            throw PlannerError.storage("forced compound task failure")
        }
        XCTAssertThrowsError(try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:nil,startDate:"",dueDate:"2026-10-01",
            manualBlockReason:"Ждём API",predecessorIDs:[],
            details:TaskPlanningDetailsInput(state:.review),remainingMinutes:95,priority:1,
            teamAssignment:TaskTeamAssignment()
        ))
        store.compoundEditorCheckpointForTesting = nil

        let task = try XCTUnwrap(store.task(id:taskID))
        let planning = try store.taskPlanning(taskID:taskID)
        XCTAssertEqual(task.minutes,45)
        XCTAssertEqual(task.priority,3)
        XCTAssertEqual(task.due_date,"")
        XCTAssertEqual(planning.manual_block_reason,"")
        XCTAssertEqual(planning.state,.automatic)
        let active = try store.teamDirectory().assignments.filter {
            $0.isActive && $0.targetKind == .task && $0.targetID == taskID
        }
        XCTAssertEqual(Set(active.map(\.memberID)),Set([owner.id,collaborator.id,viewer.id]))
    }
    func testCompoundEditorsPreserveLegacyFallbacksUntilExplicitTypedReplacement() throws {
        let project = try store.createProject(input:ProjectInput(
            name:"Legacy fallback",goal:"Исходная цель",owner:"Старый руководитель"
        )).project
        let legacy = try store.createTeamMember(input:TeamMemberInput(displayName:"Старый участник"))
        let replacement = try store.createTeamMember(input:TeamMemberInput(displayName:"Новый участник"))
        _ = try store.addProjectMember(projectID:project.id,memberID:legacy.id)
        _ = try store.addProjectMember(projectID:project.id,memberID:replacement.id,role:.member)

        let stage = try store.createProjectStage(
            input:ProjectStageInput(name:"Разработка",owner:"Старый этап"),to:project.id
        )
        let unmappedStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Не сопоставлен",owner:"..."),to:project.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.stage,targetID:stage.id,
            responsibility:.stageOwner,memberID:legacy.id
        )
        let taskID = try store.addTask(TaskInput(
            title:"Реализация",project:project.name,result:"Готово",minutes:30
        ))
        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:stage.id,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[],
            details:TaskPlanningDetailsInput(assignee:"Старый исполнитель")
        )
        _ = try store.setTaskTeamAssignment(
            projectID:project.id,taskID:taskID,
            assignment:TaskTeamAssignment(primaryAssigneeID:legacy.id)
        )
        let note = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Синк",body:"Исходный текст",kind:.meeting,
                owner:"Старый автор",participants:["Старый участник","..."]
            ),to:project.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.noteOwner,memberID:legacy.id
        )
        _ = try store.setTeamParticipants(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.meetingParticipant,memberIDs:[legacy.id]
        )

        try executeSQL(at:url,sql:"""
        UPDATE project_details SET owner='Старый руководитель' WHERE project_id=\(project.id);
        UPDATE project_stage_controls SET owner='Старый этап' WHERE stage_id=\(stage.id);
        UPDATE task_planning_details SET assignee='Старый исполнитель' WHERE task_id=\(taskID);
        UPDATE project_note_details
        SET owner='Старый автор',participants_json='["Старый участник","..."]'
        WHERE note_id=\(note.id);
        """)

        var projectEdit = try XCTUnwrap(store.project(named:project.name)).input
        projectEdit.goal = "Обновлённая цель"
        XCTAssertEqual(try store.updateProject(id:project.id,input:projectEdit).project.owner,
                       "Старый руководитель")
        var conflictingProjectEdit = projectEdit
        conflictingProjectEdit.owner = "Другое строковое имя"
        XCTAssertThrowsError(try store.updateProject(id:project.id,input:conflictingProjectEdit))

        var stageEdit = try XCTUnwrap(store.projectStages(projectID:project.id).first).input
        stageEdit.goal = "Обновлённая цель этапа"
        stageEdit.owner = "" // the typed editor does not expose the fallback field
        let unchangedStage = try store.saveProjectStageAndTeam(
            projectID:project.id,stageID:stage.id,input:stageEdit,ownerID:legacy.id
        )
        XCTAssertEqual(unchangedStage.planning.stages.first(where:{ $0.id == stage.id })?.owner,
                       "Старый этап")
        var unmappedStageEdit = unmappedStage.input
        unmappedStageEdit.goal = "Обычное изменение"
        unmappedStageEdit.owner = ""
        let unchangedUnmappedStage = try store.saveProjectStageAndTeam(
            projectID:project.id,stageID:unmappedStage.id,input:unmappedStageEdit,ownerID:nil
        )
        XCTAssertEqual(
            unchangedUnmappedStage.planning.stages.first(where:{ $0.id == unmappedStage.id })?.owner,
            "..."
        )

        var taskDetails = try store.taskPlanning(taskID:taskID).detailsInput
        taskDetails.description = "Обновлённое описание"
        taskDetails.assignee = "" // mirrors a structured editor payload
        let unchangedTask = try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:stage.id,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[],details:taskDetails,
            remainingMinutes:30,priority:2,
            teamAssignment:TaskTeamAssignment(primaryAssigneeID:legacy.id)
        )
        XCTAssertEqual(unchangedTask.planning.task_planning.first(where:{ $0.task_id == taskID })?.assignee,
                       "Старый исполнитель")

        var noteEdit = try XCTUnwrap(store.projectNotes(projectID:project.id).first).input
        noteEdit.body = "Обновлённый текст"
        noteEdit.owner = ""
        noteEdit.participants = []
        let unchangedNote = try store.saveProjectNoteAndTeam(
            projectID:project.id,noteID:note.id,input:noteEdit,
            ownerID:legacy.id,meetingParticipantIDs:[legacy.id]
        )
        let preservedNote = try XCTUnwrap(unchangedNote.planning.notes.first)
        XCTAssertEqual(preservedNote.owner,"Старый автор")
        XCTAssertEqual(preservedNote.participants,["Старый участник","..."])

        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.project,targetID:project.id,
            responsibility:.projectOwner,memberID:replacement.id
        )
        _ = try store.saveProjectStageAndTeam(
            projectID:project.id,stageID:stage.id,input:stageEdit,ownerID:replacement.id
        )
        _ = try store.saveProjectStageAndTeam(
            projectID:project.id,stageID:unmappedStage.id,input:unmappedStageEdit,
            ownerID:replacement.id
        )
        _ = try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:stage.id,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[],details:taskDetails,
            remainingMinutes:30,priority:2,
            teamAssignment:TaskTeamAssignment(primaryAssigneeID:replacement.id)
        )
        _ = try store.saveProjectNoteAndTeam(
            projectID:project.id,noteID:note.id,input:noteEdit,
            ownerID:replacement.id,meetingParticipantIDs:[replacement.id]
        )

        let replaced = try store.projectPlanning(projectID:project.id)
        XCTAssertEqual(replaced.project.owner,"")
        XCTAssertTrue(replaced.stages.allSatisfy { $0.owner.isEmpty })
        XCTAssertEqual(replaced.task_planning.first(where:{ $0.task_id == taskID })?.assignee,"")
        XCTAssertEqual(replaced.notes.first?.owner,"")
        XCTAssertEqual(replaced.notes.first?.participants,[])
        let activeAssignments = try store.teamDirectory().assignments.filter { $0.isActive }
        XCTAssertTrue(activeAssignments.contains {
            $0.targetID == stage.id && $0.responsibility == .stageOwner &&
                $0.memberID == replacement.id
        })
        XCTAssertTrue(activeAssignments.contains {
            $0.targetID == taskID && $0.responsibility == .primaryAssignee &&
                $0.memberID == replacement.id
        })
        XCTAssertTrue(activeAssignments.contains {
            $0.targetID == note.id && $0.responsibility == .noteOwner &&
                $0.memberID == replacement.id
        })
    }
    func testUnifiedTaskStateTransitionsPersistAtomically() throws {
        let id = try store.addTask(input())
        _ = try store.updateTaskPlanning(
            taskID:id,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"Старая причина",
            predecessorIDs:[],details:TaskPlanningDetailsInput(state:.review)
        )
        var edited = input(45)
        edited.title = "Обновлённая задача"

        try store.updateTask(id:id,input:edited,stateChange:.inProgress)
        XCTAssertEqual(try store.task(id:id)?.status,"todo")
        XCTAssertEqual(try store.taskPlanning(taskID:id).state,.in_progress)
        XCTAssertEqual(try store.taskPlanning(taskID:id).manual_block_reason,"")

        try store.updateTask(id:id,input:edited,stateChange:.testing)
        XCTAssertEqual(try store.taskPlanning(taskID:id).state,.testing)

        try store.updateTask(id:id,input:edited,stateChange:.blocked(reason:"  Ждём API  "))
        XCTAssertEqual(try store.task(id:id)?.status,"todo")
        XCTAssertEqual(try store.taskPlanning(taskID:id).state,.testing)
        XCTAssertEqual(try store.taskPlanning(taskID:id).manual_block_reason,"Ждём API")

        try store.updateTask(id:id,input:edited,stateChange:.completed)
        XCTAssertEqual(try store.task(id:id)?.status,"done")
        XCTAssertNotNil(try store.task(id:id)?.completed_at)
        XCTAssertEqual(try store.taskPlanning(taskID:id).state,.testing)
        XCTAssertEqual(try store.taskPlanning(taskID:id).manual_block_reason,"")

        edited.title = "Архивная редакция"
        try store.updateTask(id:id,input:edited,stateChange:.archived)
        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        let archived = try XCTUnwrap(reopened.tasks(includeArchived:true).first { $0.id == id })
        XCTAssertEqual(archived.status,"archived")
        XCTAssertEqual(archived.title,"Архивная редакция")
        XCTAssertEqual(try reopened.taskPlanning(taskID:id).state,.testing)
    }
    func testStateOnlyTransitionPreservesTheNewestTaskInput() throws {
        let id = try store.addTask(input())
        var newest = try XCTUnwrap(store.task(id:id)).input
        newest.title = "Актуальная редакция"
        newest.result = "Новый проверяемый результат"
        try store.updateTask(id:id,input:newest)
        _ = try store.updateTaskPlanning(
            taskID:id,stageID:nil,startDate:"",dueDate:"2026-10-22",
            manualBlockReason:"",predecessorIDs:[],remainingMinutes:180,priority:1
        )

        try store.changeTaskState(id:id,change:.completed)
        var changed = try XCTUnwrap(store.task(id:id))
        XCTAssertEqual(changed.status,"done")
        XCTAssertEqual(changed.title,"Актуальная редакция")
        XCTAssertEqual(changed.result,"Новый проверяемый результат")
        XCTAssertEqual(changed.minutes,180)
        XCTAssertEqual(changed.priority,1)
        XCTAssertEqual(changed.due_date,"2026-10-22")

        try store.changeTaskState(id:id,change:.archived)
        changed = try XCTUnwrap(store.tasks(includeArchived:true).first { $0.id == id })
        XCTAssertEqual(changed.status,"archived")
        XCTAssertEqual(changed.title,"Актуальная редакция")
        XCTAssertEqual(changed.result,"Новый проверяемый результат")
        XCTAssertEqual(changed.minutes,180)
        XCTAssertEqual(changed.priority,1)
        XCTAssertEqual(changed.due_date,"2026-10-22")
    }
    func testUnifiedActiveStatesRespectDependenciesWithoutPartialWrite() throws {
        let predecessor = try store.addTask(input())
        var dependentInput = input()
        dependentInput.title = "Зависимая задача"
        let dependent = try store.addTask(dependentInput)
        _ = try store.updateTaskPlanning(
            taskID:dependent,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
            predecessorIDs:[predecessor]
        )
        var changed = dependentInput
        changed.title = "Не должна сохраниться"

        XCTAssertThrowsError(try store.updateTask(id:dependent,input:changed,stateChange:.testing))
        XCTAssertEqual(try store.task(id:dependent)?.title,"Зависимая задача")
        XCTAssertEqual(try store.taskPlanning(taskID:dependent).state,.automatic)
        XCTAssertEqual(try store.taskPlanning(taskID:dependent).predecessor_ids,[predecessor])

        try store.updateTask(id:dependent,input:dependentInput,stateChange:.blocked(reason:""))
        XCTAssertEqual(try store.task(id:dependent)?.status,"todo")
        XCTAssertEqual(try store.taskPlanning(taskID:dependent).manual_block_reason,"")

        try store.setStatus(id:predecessor,status:"done")
        XCTAssertThrowsError(try store.updateTask(id:dependent,input:changed,stateChange:.blocked(reason:" ")))
        XCTAssertEqual(try store.task(id:dependent)?.title,"Зависимая задача")

        try store.updateTask(id:dependent,input:changed,stateChange:.testing)
        XCTAssertEqual(try store.task(id:dependent)?.title,"Не должна сохраниться")
        XCTAssertEqual(try store.taskPlanning(taskID:dependent).state,.testing)
        XCTAssertEqual(try store.taskPlanning(taskID:dependent).predecessor_ids,[predecessor])
    }
    func testUnifiedCompletionRollsBackAndReactivatingChildReopensParent() throws {
        let parent = try store.addTask(input())
        let child = try store.addSubtask(input(),to:parent)
        var changedParent = input()
        changedParent.title = "Не должна сохраниться"
        XCTAssertThrowsError(try store.updateTask(id:parent,input:changedParent,stateChange:.completed))
        XCTAssertEqual(try store.task(id:parent)?.title,input().title)
        XCTAssertEqual(try store.task(id:parent)?.status,"todo")

        try store.setStatus(id:child,status:"done")
        try store.setStatus(id:parent,status:"done")
        try store.updateTask(id:child,input:input(),stateChange:.testing)
        XCTAssertEqual(try store.task(id:child)?.status,"todo")
        XCTAssertEqual(try store.taskPlanning(taskID:child).state,.testing)
        XCTAssertEqual(try store.task(id:parent)?.status,"todo")

        try store.setStatus(id:parent,status:"archived")
        XCTAssertThrowsError(try store.updateTask(id:child,input:input(),stateChange:.inProgress))
        XCTAssertEqual(try store.tasks(includeArchived:true).first { $0.id == child }?.status,"todo")
    }
    func testDraftConfirmationIdempotent() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let draft = try XCTUnwrap(store.messages().first?.drafts.first)
        XCTAssertTrue(try store.tasks().isEmpty)
        let a = try store.addTask(input(),draftID:draft.id)
        let b = try store.addTask(input(),draftID:draft.id)
        XCTAssertEqual(a,b); XCTAssertEqual(try store.tasks().count,1)
        XCTAssertEqual(try store.messages().first?.drafts.first?.status,"saved")
    }
    func testDiscardCannotBeSaved() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let id = try XCTUnwrap(store.messages().first?.drafts.first?.id)
        try store.discardDraft(id:id)
        XCTAssertThrowsError(try store.addTask(input(),draftID:id))
        XCTAssertTrue(try store.tasks().isEmpty)
    }
    func testEditedDraftIsPersisted() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let id = try XCTUnwrap(store.messages().first?.drafts.first?.id)
        var edited = input(45); edited.title = "Редакция пользователя"
        try store.addTask(edited,draftID:id)
        XCTAssertEqual(try store.messages().first?.drafts.first?.task,edited)
    }
    func testEditInvalidatesOnlyReferencedPlans() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        _ = try store.createProject(input:ProjectInput(name:"Другое"))
        var other = settings(); other.day = "2026-09-13"; other.project = "Другое"
        try store.savePlan(other)
        try store.updateTask(id:id,input:input(45))
        XCTAssertNil(try store.plan(day:"2026-09-12")); XCTAssertNotNil(try store.plan(day:"2026-09-13"))
    }
    func testPlanInvalidationUsesRowKeyInsteadOfEmbeddedDay() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        try executeSQL(at:url,sql:"""
        UPDATE plans SET plan_json=replace(plan_json,'\"day\":\"2026-09-12\"','\"day\":\"2026-09-13\"')
        WHERE day='2026-09-12';
        """)

        try store.updateTask(id:id,input:input(45))
        XCTAssertNil(try store.plan(day:"2026-09-12"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),0)
    }
    func testCorruptPlanCacheIsRemovedWhileTaskEditSucceedsAtomically() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        _ = try store.createProject(input:ProjectInput(name:"Другое"))
        var corrupt = settings(); corrupt.day = "2026-09-13"; corrupt.project = "Другое"
        try store.savePlan(corrupt)
        var unaffected = settings(); unaffected.day = "2026-09-14"; unaffected.project = "Другое"
        try store.savePlan(unaffected)
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='{' WHERE day='2026-09-13'")

        try store.updateTask(id:id,input:input(45))
        XCTAssertEqual(try store.tasks().first?.minutes,45)
        XCTAssertNil(try store.plan(day:"2026-09-12"))
        XCTAssertNil(try store.plan(day:"2026-09-13"))
        XCTAssertNotNil(try store.plan(day:"2026-09-14"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM events"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),1)
    }
    func testCorruptPlanCacheIsRemovedWhileArchiveSucceedsAtomically() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        _ = try store.createProject(input:ProjectInput(name:"Другое"))
        var corrupt = settings(); corrupt.day = "2026-09-13"; corrupt.project = "Другое"
        try store.savePlan(corrupt)
        var unaffected = settings(); unaffected.day = "2026-09-14"; unaffected.project = "Другое"
        try store.savePlan(unaffected)
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='not-json' WHERE day='2026-09-13'")

        try store.setStatus(id:id,status:"archived")
        XCTAssertEqual(try store.tasks(includeArchived:true).first?.status,"archived")
        XCTAssertNil(try store.plan(day:"2026-09-12"))
        XCTAssertNil(try store.plan(day:"2026-09-13"))
        XCTAssertNotNil(try store.plan(day:"2026-09-14"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM events"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),1)
    }
    func testCompletionRetainsPlan() throws {
        let id = try store.addTask(input()); try store.savePlan(settings())
        try store.setStatus(id:id,status:"done")
        XCTAssertNotNil(try store.plan(day:"2026-09-12"))
    }
    func testUnifiedStatusOnlyCompletionRetainsPlan() throws {
        let id = try store.addTask(input()); try store.savePlan(settings())
        try store.updateTask(id:id,input:input(),stateChange:.completed)
        XCTAssertEqual(try store.task(id:id)?.status,"done")
        XCTAssertNotNil(try store.plan(day:"2026-09-12"))
    }
    func testNewTaskDoesNotSilentlyReplan() throws {
        try store.addTask(input()); let plan = try store.savePlan(settings())
        try store.addTask(input())
        XCTAssertEqual(try store.plan(day:plan.day),plan)
    }
    func testArchiveRetainsExport() throws {
        let id = try store.addTask(input()); try store.savePlan(settings())
        try store.setStatus(id:id,status:"archived")
        XCTAssertTrue(try store.tasks().isEmpty); XCTAssertNil(try store.plan(day:"2026-09-12"))
        let data = try export(); XCTAssertEqual((data["tasks"] as? [[String:Any]])?.count,1)
        XCTAssertEqual((data["events"] as? [[String:Any]])?.count,2)
    }
    func testArchivedTaskCanBeRestoredWithSetStatus() throws {
        let id = try store.addTask(input())
        try store.setStatus(id:id,status:"archived")
        XCTAssertEqual(try store.tasks(includeArchived:true).first?.status,"archived")
        try store.setStatus(id:id,status:"todo")
        XCTAssertEqual(try store.tasks().first?.id,id)
        XCTAssertEqual(try store.tasks().first?.status,"todo")
    }
    func testSubtasksPersistOrderedMetadataAndInheritProject() throws {
        var parentInput = input(project:"Работа"); parentInput.title = "Большая задача"
        let parentID = try store.addTask(parentInput)
        var first = input(project:"Чужой проект"); first.title = "Первый шаг"
        var second = input(project:"Чужой проект"); second.title = "Второй шаг"
        let firstID = try store.addSubtask(first,to:parentID)
        let secondID = try store.addSubtask(second,to:parentID,at:0)

        XCTAssertEqual(try store.rootTasks().map(\.id),[parentID])
        let children = try store.subtasks(of:parentID)
        XCTAssertEqual(children.map(\.id),[secondID,firstID])
        XCTAssertEqual(children.map(\.subtask_position),[0,1])
        XCTAssertTrue(children.allSatisfy { $0.parent_task_id == parentID && $0.project == "Работа" })
        XCTAssertEqual(try PlannerStore(url:url,backupBeforeNative:false).subtasks(of:parentID).map(\.id),[secondID,firstID])
    }
    func testSubtasksRemainStrictlyOneLevelAndMoveAtomically() throws {
        let firstParent = try store.addTask(input(project:"Первый"))
        let secondParent = try store.addTask(input(project:"Второй"))
        let child = try store.addSubtask(input(project:"Не используется"),to:firstParent)

        XCTAssertThrowsError(try store.addSubtask(input(),to:child))
        XCTAssertThrowsError(try store.moveSubtask(id:firstParent,to:secondParent))
        try store.moveSubtask(id:child,to:secondParent,at:0)
        XCTAssertTrue(try store.subtasks(of:firstParent).isEmpty)
        XCTAssertEqual(try store.subtasks(of:secondParent).first?.id,child)
        XCTAssertEqual(try store.task(id:child)?.project,"Второй")

        try store.moveSubtask(id:child,to:nil)
        XCTAssertNil(try store.task(id:child)?.parent_task_id)
        XCTAssertEqual(Set(try store.rootTasks().map(\.id)),Set([firstParent,secondParent,child]))
    }
    func testRootProjectChangeCascadesButChildCannotDiverge() throws {
        var parentInput = input(project:"Старый"); parentInput.title = "Родитель"
        let parent = try store.addTask(parentInput)
        let child = try store.addSubtask(input(),to:parent)

        var changedParent = try XCTUnwrap(store.task(id:parent)?.input)
        changedParent.project = "Новый"
        try store.updateTask(id:parent,input:changedParent)
        XCTAssertEqual(try store.task(id:child)?.project,"Новый")

        var divergentChild = try XCTUnwrap(store.task(id:child)?.input)
        divergentChild.project = "Отдельный"
        XCTAssertThrowsError(try store.updateTask(id:child,input:divergentChild))
        XCTAssertEqual(try store.task(id:child)?.project,"Новый")
    }
    func testConcurrentSubtaskAppendKeepsDenseUniqueOrder() throws {
        let parent = try store.addTask(input())
        let second = try PlannerStore(url:url,backupBeforeNative:false)
        let group = DispatchGroup()
        let errors = LockedErrors()
        for index in 0..<10 {
            let target = index.isMultiple(of:2) ? store! : second
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do {
                    var child = input(); child.title = "Шаг \(index)"
                    _ = try target.addSubtask(child,to:parent)
                } catch { errors.add(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout:.now()+20),.success)
        XCTAssertEqual(errors.count,0)
        let children = try store.subtasks(of:parent)
        XCTAssertEqual(children.count,10)
        XCTAssertEqual(children.map(\.subtask_position),Array(0..<10).map(Int64.init))
    }
    func testParentCompletionAndReopeningFollowChildState() throws {
        let parent = try store.addTask(input())
        let first = try store.addSubtask(input(),to:parent)
        let second = try store.addSubtask(input(),to:parent)
        XCTAssertThrowsError(try store.setStatus(id:parent,status:"done"))

        try store.setStatus(id:first,status:"done")
        try store.setStatus(id:second,status:"done")
        try store.setStatus(id:parent,status:"done")
        XCTAssertEqual(try store.task(id:parent)?.status,"done")
        XCTAssertEqual(try store.progress(id:parent),TaskProgress(completed:2,total:2))

        try store.setStatus(id:first,status:"todo")
        XCTAssertEqual(try store.task(id:parent)?.status,"todo")
        try store.setStatus(id:first,status:"done")
        try store.setStatus(id:parent,status:"done")
        _ = try store.addSubtask(input(),to:parent)
        XCTAssertEqual(try store.task(id:parent)?.status,"todo")
    }
    func testArchivingParentHidesChildrenWithoutOverwritingTheirStates() throws {
        let parent = try store.addTask(input())
        let doneChild = try store.addSubtask(input(),to:parent)
        let todoChild = try store.addSubtask(input(),to:parent)
        try store.setStatus(id:doneChild,status:"done")

        try store.setStatus(id:parent,status:"archived")
        XCTAssertTrue(try store.tasks().isEmpty)
        let stored = Dictionary(uniqueKeysWithValues:try store.tasks(includeArchived:true).map { ($0.id,$0.status) })
        XCTAssertEqual(stored[parent],"archived")
        XCTAssertEqual(stored[doneChild],"done")
        XCTAssertEqual(stored[todoChild],"todo")

        try store.setStatus(id:parent,status:"todo")
        XCTAssertEqual(Set(try store.tasks().map(\.id)),Set([parent,doneChild,todoChild]))
        XCTAssertEqual(try store.task(id:doneChild)?.status,"done")
        XCTAssertEqual(try store.task(id:todoChild)?.status,"todo")
    }
    func testReorderUsesVisibleChildrenAndKeepsArchivedSlotsStable() throws {
        let parent = try store.addTask(input())
        let first = try store.addSubtask(input(),to:parent)
        let archived = try store.addSubtask(input(),to:parent)
        let third = try store.addSubtask(input(),to:parent)
        try store.setStatus(id:archived,status:"archived")

        try store.reorderSubtasks(parentID:parent,orderedIDs:[third,first])
        XCTAssertEqual(try store.subtasks(of:parent).map(\.id),[third,first])
        XCTAssertEqual(try store.subtasks(of:parent,includeArchived:true).map(\.id),[third,archived,first])
        try store.setStatus(id:archived,status:"todo")
        XCTAssertEqual(try store.subtasks(of:parent).map(\.id),[third,archived,first])
        XCTAssertThrowsError(try store.reorderSubtasks(parentID:parent,orderedIDs:[third]))
    }
    func testSchedulerPlansLeavesButNeverTheirContainer() throws {
        var parentInput = input(60); parentInput.title = "Контейнер"
        let parent = try store.addTask(parentInput)
        var childInput = input(25); childInput.title = "Исполнимый шаг"
        let child = try store.addSubtask(childInput,to:parent)

        let plan = try store.savePlan(settings())
        XCTAssertEqual(Set(plan.blocks.compactMap(\.task_id)),[child])
        XCTAssertFalse(plan.blocks.contains { $0.task_id == parent })

        try store.setStatus(id:parent,status:"archived")
        XCTAssertNil(try store.plan(day:settings().day))
        let empty = try store.savePlan(settings())
        XCTAssertTrue(empty.blocks.allSatisfy { $0.task_id == nil })
    }
    func testAddingFirstSubtaskInvalidatesOnlyPlansContainingParent() throws {
        let parent = try store.addTask(input(project:"Проект A"))
        let unrelated = try store.addTask(input(project:"Проект B"))
        var parentDay = settings(); parentDay.project = "Проект A"
        var unrelatedDay = settings(); unrelatedDay.day = "2026-09-13"; unrelatedDay.project = "Проект B"
        XCTAssertEqual(Set(try store.savePlan(parentDay).blocks.compactMap(\.task_id)),[parent])
        XCTAssertEqual(Set(try store.savePlan(unrelatedDay).blocks.compactMap(\.task_id)),[unrelated])

        _ = try store.addSubtask(input(project:"Будет унаследован"),to:parent)

        XCTAssertNil(try store.plan(day:parentDay.day))
        XCTAssertNotNil(try store.plan(day:unrelatedDay.day),"An unrelated cached day must survive hierarchy changes.")
    }
    func testExportFormatFourteenContainsStableHierarchyRows() throws {
        let parent = try store.addTask(input())
        let child = try store.addSubtask(input(),to:parent)
        let exported = try export()
        XCTAssertEqual(exported["schema_version"] as? Int,16)
        XCTAssertEqual(exported["format"] as? String,"andreyplanner.full-export")
        let hierarchy = try XCTUnwrap(exported["task_hierarchy"] as? [[String:Any]])
        XCTAssertEqual(hierarchy.count,1)
        XCTAssertEqual(hierarchy[0]["child_task_id"] as? Int64,child)
        XCTAssertEqual(hierarchy[0]["parent_task_id"] as? Int64,parent)
        XCTAssertEqual(hierarchy[0]["position"] as? Int64,0)
    }
    func testProjectsAreStableAndEnsuredForTaskMutations() throws {
        XCTAssertTrue(try store.projects().isEmpty)
        let root = try store.addTask(input(project:"Работа"))
        let first = try XCTUnwrap(store.project(named:"Работа"))
        XCTAssertEqual(try store.projects(),[first])

        var changed = try XCTUnwrap(store.task(id:root)?.input)
        changed.project = "Новый проект"
        try store.updateTask(id:root,input:changed)
        XCTAssertEqual(Set(try store.projects().map(\.name)),Set(["Работа","Новый проект"]))
        XCTAssertEqual(try store.project(named:"Новый проект")?.id,
                       try PlannerStore(url:url,backupBeforeNative:false).project(named:"Новый проект")?.id)
    }
    func testProjectStateChangeInvalidatesAffectedAndGlobalPlansButPreservesIndependentFilter() throws {
        let affectedProject = try store.createProject(
            input:ProjectInput(name:"Платформа")
        ).project
        _ = try store.createProject(input:ProjectInput(name:"Маркетинг"))
        let affectedTask = try store.addTask(input(project:"Платформа"))
        let independentTask = try store.addTask(input(project:"Маркетинг"))

        let affectedSettings = PlanSettings(
            day:"2026-09-12",start:"10:00",end:"12:00",project:"Платформа"
        )
        let independentSettings = PlanSettings(
            day:"2026-09-13",start:"10:00",end:"12:00",project:"Маркетинг"
        )
        let globalSettings = PlanSettings(day:"2026-09-14",start:"10:00",end:"12:00")
        XCTAssertEqual(
            Set(try store.savePlan(affectedSettings).blocks.compactMap(\.task_id)),
            [affectedTask]
        )
        let independentPlan = try store.savePlan(independentSettings)
        XCTAssertEqual(Set(independentPlan.blocks.compactMap(\.task_id)),[independentTask])
        XCTAssertEqual(
            Set(try store.savePlan(globalSettings).blocks.compactMap(\.task_id)),
            [affectedTask,independentTask]
        )

        var paused = affectedProject.input
        paused.state = .paused
        _ = try store.updateProject(id:affectedProject.id,input:paused)

        XCTAssertNil(try store.plan(day:affectedSettings.day))
        XCTAssertNil(try store.plan(day:globalSettings.day))
        XCTAssertEqual(try store.plan(day:independentSettings.day),independentPlan)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),1)
    }
    func testProjectMetadataEditAllowsLegacyCaseDuplicateWhenNameIsUnchanged() throws {
        let project = try store.createProject(input:ProjectInput(name:"Legacy")).project
        try executeSQL(at:url,sql:"""
        INSERT INTO projects(name,created_at,updated_at)
        VALUES('LEGACY','2026-09-13T00:00:00+00:00','2026-09-13T00:00:00+00:00')
        """)

        var edited = project.input
        edited.goal = "Сохранить настройки старого проекта"
        edited.owner = "Команда платформы"
        edited.accent = .purple
        let updated = try store.updateProject(id:project.id,input:edited)

        XCTAssertEqual(updated.project.input,edited)
        XCTAssertEqual(try store.project(named:"Legacy")?.input,edited)
        XCTAssertEqual(try store.project(named:"LEGACY")?.input,ProjectInput(name:"LEGACY"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM projects"),2)
    }
    func testIdempotentProjectUpdatePreservesTimestampsAndCachedPlan() throws {
        let created = try store.createProject(
            input:ProjectInput(name:"Стабильный",goal:"Не выполнять лишних записей")
        ).project
        let taskID = try store.addTask(input(project:created.name))
        let planSettings = PlanSettings(
            day:"2026-09-15",start:"10:00",end:"12:00",project:created.name
        )
        XCTAssertEqual(
            Set(try store.savePlan(planSettings).blocks.compactMap(\.task_id)),
            [taskID]
        )
        try executeSQL(at:url,sql:"""
        UPDATE projects
        SET updated_at='2001-01-01T00:00:00+00:00'
        WHERE id=\(created.id);
        UPDATE project_details
        SET updated_at='2002-02-02T00:00:00+00:00'
        WHERE project_id=\(created.id);
        """)
        let planBefore = try XCTUnwrap(textScalar(
            at:url,sql:"SELECT plan_json FROM plans WHERE day='\(planSettings.day)'"
        ))

        let result = try store.updateProject(id:created.id,input:created.input)

        XCTAssertEqual(result.project.updated_at,"2001-01-01T00:00:00+00:00")
        XCTAssertEqual(
            try textScalar(at:url,sql:"SELECT updated_at FROM projects WHERE id=\(created.id)"),
            "2001-01-01T00:00:00+00:00"
        )
        XCTAssertEqual(
            try textScalar(
                at:url,sql:"SELECT updated_at FROM project_details WHERE project_id=\(created.id)"
            ),
            "2002-02-02T00:00:00+00:00"
        )
        XCTAssertEqual(
            try textScalar(at:url,sql:"SELECT plan_json FROM plans WHERE day='\(planSettings.day)'"),
            planBefore
        )
    }
    func testTaskWriteReusesCanonicalProjectInsteadOfCreatingCaseVariant() throws {
        let project = try store.createProject(input:ProjectInput(name:"MindFlow")).project

        let taskID = try store.addTask(input(project:"MINDFLOW"))

        XCTAssertEqual(try store.task(id:taskID)?.project,project.name)
        XCTAssertEqual(try store.projects().map(\.id),[project.id])
        XCTAssertEqual(try store.projects().map(\.name),["MindFlow"])
    }
    func testCreateAndUpdateProjectPersistSettingsAndInitialStagesAtomically() throws {
        let proposed = ProjectInput(
            name:"  Платформа  ",goal:"  Выпустить защищённый MVP  ",
            definition_of_done:"  Все обязательные сценарии приняты  ",state:.active,
            planned_start_date:"2026-09-13",planned_end_date:"2026-10-15",
            accent:.indigo,owner:"  Андрей  "
        )
        let initialStages = [
            ProjectStageInput(
                name:"Исследование",goal:"Снять риски",state:.active,
                planned_start_date:"2026-09-13",planned_end_date:"2026-09-20",
                accent:.teal,wip_limit:2,owner:"Аналитик"
            ),
            ProjectStageInput(
                name:"Реализация",definition_of_done:"Сборка прошла CI",state:.planned,
                planned_start_date:"2026-09-21",planned_end_date:"2026-10-10",
                accent:.purple,wip_limit:4,owner:"Команда"
            )
        ]

        let created = try store.createProject(input:proposed,initialStages:initialStages)
        XCTAssertEqual(created.project.input,try proposed.validated())
        XCTAssertEqual(created.stages.map(\.input),initialStages)
        XCTAssertEqual(created.stages.map(\.position),[0,1])
        XCTAssertTrue(created.tasks.isEmpty)
        XCTAssertTrue(created.task_planning.isEmpty)
        XCTAssertTrue(created.dependencies.isEmpty)
        XCTAssertTrue(created.notes.isEmpty)
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_details WHERE project_id=\(created.project.id)"
        ),1)

        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try reopened.project(named:"Платформа"),created.project)
        XCTAssertEqual(
            try reopened.projectStages(projectID:created.project.id).map(\.input),initialStages
        )

        let taskID = try store.addTask(input(project:"Платформа"))
        var day = settings(); day.project = "Платформа"
        XCTAssertEqual(Set(try store.savePlan(day).blocks.compactMap(\.task_id)),[taskID])

        try executeSQL(at:url,sql:"""
        CREATE TRIGGER reject_project_details_update
        BEFORE INSERT ON project_details
        WHEN NEW.owner='Сбой'
        BEGIN SELECT RAISE(ABORT,'forced project details failure'); END;
        """)
        var rejected = created.project.input
        rejected.name = "Имя не должно сохраниться"
        rejected.owner = "Сбой"
        XCTAssertThrowsError(try store.updateProject(id:created.project.id,input:rejected))
        XCTAssertEqual(try store.project(named:"Платформа")?.input,created.project.input)
        XCTAssertNil(try store.project(named:"Имя не должно сохраниться"))
        XCTAssertEqual(try store.task(id:taskID)?.project,"Платформа")
        XCTAssertNotNil(try store.plan(day:day.day),"The failed transaction must restore cached plans too.")
        try executeSQL(at:url,sql:"DROP TRIGGER reject_project_details_update")

        let updatedInput = ProjectInput(
            name:"Платформа 2",goal:"Выпустить стабильную версию",
            definition_of_done:"Релиз опубликован",state:.active,
            planned_start_date:"2026-09-14",planned_end_date:"2026-10-20",
            accent:.green,owner:"Ирина"
        )
        let updated = try store.updateProject(id:created.project.id,input:updatedInput)
        XCTAssertEqual(updated.project.id,created.project.id)
        XCTAssertEqual(updated.project.input,updatedInput)
        XCTAssertEqual(updated.stages.map(\.id),created.stages.map(\.id))
        XCTAssertEqual(updated.stages.map(\.input),initialStages)
        XCTAssertEqual(updated.tasks.map(\.id),[taskID])
        XCTAssertEqual(updated.tasks.first?.project,"Платформа 2")
        XCTAssertNil(try store.project(named:"Платформа"))
        XCTAssertNil(try store.plan(day:day.day))
        XCTAssertEqual(
            try PlannerStore(url:url,backupBeforeNative:false)
                .project(named:"Платформа 2")?.input,
            updatedInput
        )
    }
    func testCreateProjectRejectsDuplicatesAndRollsBackAStageWriteFailure() throws {
        _ = try store.createProject(input:ProjectInput(name:"Продукт"))
        XCTAssertThrowsError(try store.createProject(input:ProjectInput(name:"ПРОДУКТ")))
        XCTAssertEqual(try store.projects().map(\.name),["Продукт"])

        XCTAssertThrowsError(try store.createProject(
            input:ProjectInput(name:"Повтор этапа"),
            initialStages:[ProjectStageInput(name:"Разработка"),ProjectStageInput(name:"РАЗРАБОТКА")]
        ))
        XCTAssertNil(try store.project(named:"Повтор этапа"))
        XCTAssertThrowsError(try store.createProject(
            input:ProjectInput(name:"Слишком много этапов"),
            initialStages:(0...50).map { ProjectStageInput(name:"Этап \($0)") }
        ))
        XCTAssertNil(try store.project(named:"Слишком много этапов"))

        try executeSQL(at:url,sql:"""
        CREATE TRIGGER reject_second_initial_stage
        BEFORE INSERT ON project_stages
        WHEN NEW.name='Сбой'
        BEGIN SELECT RAISE(ABORT,'forced stage failure'); END;
        """)
        XCTAssertThrowsError(try store.createProject(
            input:ProjectInput(name:"Атомарный",goal:"Не оставить половину проекта"),
            initialStages:[ProjectStageInput(name:"Первый"),ProjectStageInput(name:"Сбой")]
        ))
        XCTAssertNil(try store.project(named:"Атомарный"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM projects"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_details"),0)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_stages"),0)
    }
    func testProjectStateControlsDayPlanEligibilityAndStateChangeInvalidatesPlans() throws {
        let cases:[(ProjectState,String,String,Bool)] = [
            (.planned,"Запланирован","2026-09-12",false),
            (.active,"Активен","2026-09-13",true),
            (.paused,"Приостановлен","2026-09-14",false),
            (.completed,"Завершён","2026-09-15",false)
        ]
        var activeProject:PlannerProject?
        var activeSettings:PlanSettings?
        var activeTaskID:Int64?
        for (state,name,day,shouldBeScheduled) in cases {
            let project = try store.createProject(input:ProjectInput(name:name,state:state)).project
            let taskID = try store.addTask(input(project:name))
            let settings = PlanSettings(day:day,start:"10:00",end:"12:00",project:name)
            let scheduledIDs = Set(try store.savePlan(settings).blocks.compactMap(\.task_id))
            let expectedIDs:Set<Int64> = shouldBeScheduled ? [taskID] : []
            XCTAssertEqual(scheduledIDs,expectedIDs,"Unexpected plan for \(state.rawValue)")
            if state == .active {
                activeProject = project
                activeSettings = settings
                activeTaskID = taskID
            }
        }

        let project = try XCTUnwrap(activeProject)
        let settings = try XCTUnwrap(activeSettings)
        let taskID = try XCTUnwrap(activeTaskID)
        XCTAssertEqual(Set(try XCTUnwrap(store.plan(day:settings.day)).blocks.compactMap(\.task_id)),
                       [taskID])
        var paused = project.input
        paused.state = .paused
        _ = try store.updateProject(id:project.id,input:paused)
        XCTAssertNil(try store.plan(day:settings.day),
                     "A project state change must invalidate plans built with the old eligibility state.")
        XCTAssertTrue(try store.savePlan(settings).blocks.compactMap(\.task_id).isEmpty)
    }
    func testProjectMaterialsRoundTripBlobOrderAndIdempotentIdentity() throws {
        _ = try store.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(store.project(named:"Работа")?.id)
        let first = try XCTUnwrap(store.addProjectMaterials([material()],to:projectID).first)
        XCTAssertEqual(first.position,0)
        XCTAssertEqual(first.bookmark_data,Data([0,1,2,0,255]))

        let replacement = material(name:"Обновлённое имя.pdf",path:"/moved/file.pdf",
                                   bookmark:Data([9,0,8]),size:99)
        let duplicate = try XCTUnwrap(store.addProjectMaterials([replacement],to:projectID).first)
        XCTAssertEqual(duplicate.id,first.id)
        XCTAssertEqual(duplicate.position,0)
        XCTAssertEqual(duplicate.display_name,"Обновлённое имя.pdf")
        XCTAssertEqual(duplicate.bookmark_data,Data([9,0,8]))
        XCTAssertEqual(try store.materials(projectID:projectID).count,1)

        let second = try XCTUnwrap(store.addProjectMaterials([material(identity:"volume:file-2")],to:projectID).first)
        XCTAssertEqual(second.position,1)
        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try reopened.materials(projectID:projectID).map(\.id),[first.id,second.id])
        XCTAssertEqual(try reopened.materials(projectID:projectID).first?.bookmark_data,Data([9,0,8]))
    }
    func testSameFileAcrossProjectsAndSameNameForDifferentFiles() throws {
        _ = try store.addTask(input(project:"A"))
        _ = try store.addTask(input(project:"B"))
        let a = try XCTUnwrap(store.project(named:"A")?.id)
        let b = try XCTUnwrap(store.project(named:"B")?.id)
        let aFirst = try XCTUnwrap(store.addProjectMaterials([material()],to:a).first)
        let aSecond = try XCTUnwrap(store.addProjectMaterials([material(identity:"volume:file-2")],to:a).first)
        let bFirst = try XCTUnwrap(store.addProjectMaterials([material()],to:b).first)
        XCTAssertNotEqual(aFirst.id,aSecond.id)
        XCTAssertNotEqual(aFirst.id,bFirst.id)
        XCTAssertEqual(try store.materials(projectID:a).count,2)
        XCTAssertEqual(try store.materials(projectID:b).count,1)
    }
    func testProjectMaterialBatchValidationIsAtomicAndUnknownProjectRejected() throws {
        _ = try store.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(store.project(named:"Работа")?.id)
        var invalid = material(identity:"bad")
        invalid.bookmark_data = Data()
        XCTAssertThrowsError(try store.addProjectMaterials([material(),invalid],to:projectID))
        XCTAssertTrue(try store.materials(projectID:projectID).isEmpty)
        XCTAssertThrowsError(try store.addProjectMaterials([material()],to:999))
        XCTAssertThrowsError(try store.materials(projectID:999))
    }
    func testRefreshReorderAndRemoveMaterialKeepIdentityAndExternalFile() throws {
        _ = try store.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(store.project(named:"Работа")?.id)
        let added = try store.addProjectMaterials([
            material(identity:"one",name:"one.txt"),material(identity:"two",name:"two.txt"),material(identity:"three",name:"three.txt")
        ],to:projectID)
        let createdAt = added[0].created_at
        let refreshed = try store.refreshProjectMaterial(
            id:added[0].id,input:material(identity:"one-new",name:"renamed.txt",bookmark:Data([7,0,7]))
        )
        XCTAssertEqual(refreshed.id,added[0].id)
        XCTAssertEqual(refreshed.created_at,createdAt)
        XCTAssertEqual(refreshed.position,0)
        XCTAssertThrowsError(try store.refreshProjectMaterial(id:added[0].id,input:material(identity:"two")))

        try store.reorderProjectMaterials(projectID:projectID,orderedIDs:[added[2].id,added[0].id,added[1].id])
        XCTAssertEqual(try store.materials(projectID:projectID).map(\.id),[added[2].id,added[0].id,added[1].id])
        XCTAssertThrowsError(try store.reorderProjectMaterials(projectID:projectID,orderedIDs:[added[0].id]))

        let source = directory.appendingPathComponent("user-owned.txt")
        let bytes = Data("не удалять".utf8)
        try bytes.write(to:source)
        _ = try store.refreshProjectMaterial(
            id:added[0].id,input:material(identity:"one-new",name:source.lastPathComponent,path:source.path)
        )
        try store.removeProjectMaterial(id:added[0].id)
        XCTAssertEqual(try Data(contentsOf:source),bytes)
        XCTAssertEqual(try store.materials(projectID:projectID).map(\.position),[0,1])
        XCTAssertThrowsError(try store.removeProjectMaterial(id:added[0].id))
    }
    func testRenameProjectPreservesMaterialIdentityAndUpdatesTaskFamily() throws {
        let root = try store.addTask(input(project:"Старое имя"))
        let child = try store.addSubtask(input(project:"Другое"),to:root)
        _ = try store.addTask(input(project:"Занято"))
        let project = try XCTUnwrap(store.project(named:"Старое имя"))
        let materialID = try XCTUnwrap(store.addProjectMaterials([material()],to:project.id).first?.id)

        let renamed = try store.renameProject(id:project.id,to:"Новое имя")
        XCTAssertEqual(renamed.id,project.id)
        XCTAssertEqual(renamed.name,"Новое имя")
        XCTAssertNil(try store.project(named:"Старое имя"))
        XCTAssertEqual(try store.task(id:root)?.project,"Новое имя")
        XCTAssertEqual(try store.task(id:child)?.project,"Новое имя")
        XCTAssertEqual(try store.materials(projectID:project.id).first?.id,materialID)
        XCTAssertThrowsError(try store.renameProject(id:project.id,to:"Занято"))
        XCTAssertEqual(try store.project(named:"Новое имя")?.id,project.id)
    }
    func testMaterialBackupIsCompleteButJSONExportIsSanitized() throws {
        _ = try store.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(store.project(named:"Работа")?.id)
        let secretBookmark = Data("secret-bookmark-token".utf8)
        let secretPath = "/Users/private/secret.pdf"
        let added = try XCTUnwrap(store.addProjectMaterials([
            material(path:secretPath,bookmark:secretBookmark)
        ],to:projectID).first)

        let backupURL = directory.appendingPathComponent("materials-backup.sqlite3")
        try store.backup(to:backupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.materials(projectID:projectID).first,added)
        XCTAssertEqual(try permissions(backupURL),0o600)

        let data = try store.exportJSON()
        let text = String(decoding:data,as:UTF8.self)
        XCTAssertFalse(text.contains("secret-bookmark-token"))
        XCTAssertFalse(text.contains(secretPath))
        let exported = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(exported["schema_version"] as? Int,16)
        XCTAssertEqual((exported["projects"] as? [[String:Any]])?.count,1)
        let materials = try XCTUnwrap(exported["project_materials"] as? [[String:Any]])
        XCTAssertEqual(materials.count,1)
        XCTAssertNil(materials[0]["bookmark_data"])
        XCTAssertNil(materials[0]["last_known_path"])
        XCTAssertEqual(materials[0]["file_identity"] as? String,added.file_identity)
    }
    func testProjectSettingsSurviveBackupAndAppearInExportVersionTen() throws {
        let input = ProjectInput(
            name:"Инфраструктура",goal:"Стабильный деплой",
            definition_of_done:"SLO подтверждён",state:.paused,
            planned_start_date:"2026-09-13",planned_end_date:"2026-11-01",
            accent:.orange,owner:"Platform Team"
        )
        let created = try store.createProject(input:input)
        let backupURL = directory.appendingPathComponent("project-settings-backup.sqlite3")
        try store.backup(to:backupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.project(named:input.name)?.input,input)

        let exported = try export()
        XCTAssertEqual(exported["schema_version"] as? Int,16)
        let projects = try XCTUnwrap(exported["projects"] as? [[String:Any]])
        XCTAssertEqual(projects.count,1)
        XCTAssertEqual(projects[0]["id"] as? Int64,created.project.id)
        XCTAssertEqual(projects[0]["name"] as? String,input.name)
        let details = try XCTUnwrap(exported["project_details"] as? [[String:Any]])
        XCTAssertEqual(details.count,1)
        XCTAssertEqual(details[0]["project_id"] as? Int64,created.project.id)
        XCTAssertEqual(details[0]["goal"] as? String,input.goal)
        XCTAssertEqual(details[0]["definition_of_done"] as? String,input.definition_of_done)
        XCTAssertEqual(details[0]["state"] as? String,input.state.rawValue)
        XCTAssertEqual(details[0]["planned_start_date"] as? String,input.planned_start_date)
        XCTAssertEqual(details[0]["planned_end_date"] as? String,input.planned_end_date)
        XCTAssertEqual(details[0]["accent"] as? String,input.accent.rawValue)
        XCTAssertEqual(details[0]["owner"] as? String,input.owner)
    }
    func testProjectStagesCRUDKeepsDenseOrderAndDeletionUnassignsTasks() throws {
        let taskID = try store.addTask(input(project:"Запуск"))
        let detailedTaskID = try store.addTask(input(project:"Запуск"))
        let projectID = try XCTUnwrap(store.project(named:"Запуск")?.id)
        let research = try store.addProjectStage(name:"Исследование",to:projectID)
        let release = try store.addProjectStage(name:"Релиз",to:projectID)
        let build = try store.addProjectStage(name:"Разработка",to:projectID,at:1)

        XCTAssertEqual(try store.projectStages(projectID:projectID).map(\.id),
                       [research.id,build.id,release.id])
        XCTAssertEqual(try store.projectStages(projectID:projectID).map(\.position),[0,1,2])
        XCTAssertThrowsError(try store.addProjectStage(name:"Разработка",to:projectID))

        let renamed = try store.renameProjectStage(id:build.id,to:"MVP")
        XCTAssertEqual(renamed.name,"MVP")
        try store.reorderProjectStages(projectID:projectID,
                                       orderedIDs:[release.id,research.id,build.id])
        XCTAssertEqual(try store.projectStages(projectID:projectID).map(\.position),[0,1,2])
        XCTAssertEqual(try store.projectStages(projectID:projectID).map(\.id),
                       [release.id,research.id,build.id])

        _ = try store.setTaskStage(taskID:taskID,stageID:research.id)
        _ = try store.updateTaskPlanning(
            taskID:detailedTaskID,stageID:research.id,startDate:"2026-09-01",
            dueDate:"2026-09-10",manualBlockReason:"Ждём решение",predecessorIDs:[]
        )
        try executeSQL(at:url,sql:"UPDATE task_planning SET updated_at='old' WHERE task_id=\(detailedTaskID)")
        try store.deleteProjectStage(id:research.id)
        XCTAssertNil(try store.taskPlanning(taskID:taskID).stage_id)
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM task_planning WHERE task_id=\(taskID)"
        ),0,"A stage-only row must not survive as empty planning metadata.")
        let detailed = try store.taskPlanning(taskID:detailedTaskID)
        XCTAssertNil(detailed.stage_id)
        XCTAssertEqual(detailed.start_date,"2026-09-01")
        XCTAssertEqual(detailed.manual_block_reason,"Ждём решение")
        XCTAssertNotEqual(detailed.updated_at,"old")
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM task_planning WHERE task_id=\(detailedTaskID)"
        ),1,"Meaningful planning metadata must survive stage deletion.")
        XCTAssertNotEqual(try textScalar(
            at:url,sql:"SELECT updated_at FROM task_planning WHERE task_id=\(detailedTaskID)"
        ),"old","The surviving planning row must record the ON DELETE SET NULL change.")
        XCTAssertEqual(try store.projectStages(projectID:projectID).map(\.position),[0,1])
        XCTAssertThrowsError(try store.reorderProjectStages(projectID:projectID,
                                                             orderedIDs:[release.id]))
    }
    func testProjectStageDetailsCreateUpdateMoveAndLegacyRenameAreAtomic() throws {
        _ = try store.addTask(input(project:"Платформа"))
        let projectID = try XCTUnwrap(store.project(named:"Платформа")?.id)
        let research = try store.createProjectStage(
            input:ProjectStageInput(
                name:"  Исследование  ",goal:"  Проверить технические риски  ",
                definition_of_done:"  Архитектура согласована  "
            ),to:projectID
        )
        let delivery = try store.addProjectStage(name:"Реализация",to:projectID)

        XCTAssertEqual(research.name,"Исследование")
        XCTAssertEqual(research.goal,"Проверить технические риски")
        XCTAssertEqual(research.definition_of_done,"Архитектура согласована")
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_details WHERE stage_id=\(research.id)"
        ),1)
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_details WHERE stage_id=\(delivery.id)"
        ),0,"Пустые дополнительные настройки не должны создавать лишнюю строку.")

        XCTAssertThrowsError(try store.createProjectStage(
            input:ProjectStageInput(name:"иСсЛеДоВаНиЕ"),to:projectID
        ))
        let beforeInvalidUpdate = try store.projectStages(projectID:projectID)
        XCTAssertThrowsError(try store.updateProjectStage(
            id:delivery.id,input:ProjectStageInput(
                name:"Реализация",goal:String(repeating:"x",count:1_201)
            ),position:0
        ))
        XCTAssertEqual(try store.projectStages(projectID:projectID),beforeInvalidUpdate)

        let moved = try store.updateProjectStage(
            id:delivery.id,input:ProjectStageInput(
                name:"Разработка",goal:"Собрать MVP",definition_of_done:"Пройдены smoke-тесты"
            ),position:0
        )
        XCTAssertEqual(moved.position,0)
        XCTAssertEqual(moved.goal,"Собрать MVP")
        XCTAssertEqual(try store.projectStages(projectID:projectID).map(\.id),
                       [delivery.id,research.id])

        let renamed = try store.renameProjectStage(id:delivery.id,to:"Разработка MVP")
        XCTAssertEqual(renamed.goal,"Собрать MVP")
        XCTAssertEqual(renamed.definition_of_done,"Пройдены smoke-тесты")
        XCTAssertEqual(try store.projectPlanning(projectID:projectID).stages,
                       try store.projectStages(projectID:projectID))

        try store.deleteProjectStage(id:delivery.id)
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_details WHERE stage_id=\(delivery.id)"
        ),0,"Удаление этапа должно каскадно удалить его дополнительные настройки.")
    }
    func testProjectStageControlsRoundTripSparseStorageAndStateInvalidatesPlans() throws {
        let taskID = try store.addTask(input(project:"Платформа"))
        let projectID = try XCTUnwrap(store.project(named:"Платформа")?.id)
        var stage = try store.createProjectStage(
            input:ProjectStageInput(
                name:"Реализация",goal:"Собрать MVP",definition_of_done:"Пройдены тесты",
                state:.active,planned_start_date:"2026-09-01",planned_end_date:"2026-09-30",
                accent:.purple,wip_limit:4,owner:"Команда платформы"
            ),to:projectID
        )
        XCTAssertEqual(stage.state,.active)
        XCTAssertEqual(stage.planned_start_date,"2026-09-01")
        XCTAssertEqual(stage.planned_end_date,"2026-09-30")
        XCTAssertEqual(stage.accent,.purple)
        XCTAssertEqual(stage.wip_limit,4)
        XCTAssertEqual(stage.owner,"Команда платформы")
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_controls WHERE stage_id=\(stage.id)"
        ),1)

        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try reopened.projectStages(projectID:projectID).first,stage)
        _ = try store.setTaskStage(taskID:taskID,stageID:stage.id)
        _ = try store.savePlan(settings())
        XCTAssertNotNil(try store.plan(day:settings().day))

        var unchangedState = stage.input
        unchangedState.owner = "Владелец потока"
        stage = try store.updateProjectStage(id:stage.id,input:unchangedState)
        XCTAssertNotNil(try store.plan(day:settings().day),
                        "Изменение подписи владельца не меняет сохранённый календарный план.")

        var paused = stage.input
        paused.state = .paused
        stage = try store.updateProjectStage(id:stage.id,input:paused)
        XCTAssertEqual(stage.state,.paused)
        XCTAssertNil(try store.plan(day:settings().day),
                     "Смена состояния этапа должна инвалидировать планы назначенных ему задач.")

        let automatic = try store.updateProjectStage(
            id:stage.id,input:ProjectStageInput(
                name:stage.name,goal:stage.goal,definition_of_done:stage.definition_of_done,
                state:.automatic
            )
        )
        XCTAssertEqual(automatic.state,.automatic)
        XCTAssertEqual(automatic.owner,"")
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_controls WHERE stage_id=\(stage.id)"
        ),0,"Полностью автоматические настройки хранятся разреженно.")

        let defaultStage = try store.addProjectStage(name:"Тестирование",to:projectID)
        XCTAssertEqual(defaultStage.state,.planned,
                       "Новый этап должен быть явно запланирован, а не выглядеть как legacy-этап.")
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_controls WHERE stage_id=\(defaultStage.id)"
        ),1)
        try store.deleteProjectStage(id:defaultStage.id)
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM project_stage_controls WHERE stage_id=\(defaultStage.id)"
        ),0)
    }
    func testProjectNotesCRUDOrderingPinningStageGuardAndPlanningSnapshot() throws {
        _ = try store.addTask(input(project:"Платформа"))
        _ = try store.addTask(input(project:"Сайт"))
        let projectID = try XCTUnwrap(store.project(named:"Платформа")?.id)
        let foreignProjectID = try XCTUnwrap(store.project(named:"Сайт")?.id)
        let research = try store.addProjectStage(name:"Исследование",to:projectID)
        let delivery = try store.addProjectStage(name:"Реализация",to:projectID)
        let foreignStage = try store.addProjectStage(name:"Дизайн",to:foreignProjectID)

        let general = try store.addProjectNote(
            input:ProjectNoteInput(title:"Контекст",body:"Общая информация"),to:projectID
        )
        let risk = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Риск API",body:"Поставщик не подтвердил SLA",kind:.risk,
                stage_id:research.id,is_pinned:true,owner:"Андрей",tags:["API","SLA"],
                target_date:"2026-09-20",risk_impact:.critical,risk_probability:.high,
                mitigation:"Подготовить резервного поставщика"
            ),to:projectID,at:0
        )
        let decision = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Решение",body:"Переносим кэш на клиент",kind:.decision,
                stage_id:delivery.id,status:.resolved,owner:"Команда платформы",
                tags:["ADR"],decision_rationale:"Снижаем нагрузку на API",
                decision_date:"2026-09-12"
            ),to:projectID,at:1
        )
        XCTAssertEqual(try store.projectNotes(projectID:projectID).map(\.id),
                       [risk.id,decision.id,general.id])
        XCTAssertEqual(try store.projectNotes(projectID:projectID).map(\.position),[0,1,2])
        XCTAssertTrue(try XCTUnwrap(store.projectNotes(projectID:projectID).first).is_pinned)
        XCTAssertEqual(risk.risk_impact,.critical)
        XCTAssertEqual(risk.risk_probability,.high)
        XCTAssertEqual(risk.mitigation,"Подготовить резервного поставщика")
        XCTAssertEqual(decision.status,.resolved)
        XCTAssertEqual(decision.decision_rationale,"Снижаем нагрузку на API")
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_details"),2)

        let beforeCrossProjectEdit = try store.projectNotes(projectID:projectID)
        XCTAssertThrowsError(try store.updateProjectNote(
            id:decision.id,input:ProjectNoteInput(
                title:"Решение",body:"Другой этап",kind:.decision,stage_id:foreignStage.id
            ),position:0
        ))
        XCTAssertEqual(try store.projectNotes(projectID:projectID),beforeCrossProjectEdit,
                       "Ошибка связи с чужим этапом не должна частично менять заметку или порядок.")

        let edited = try store.updateProjectNote(
            id:general.id,input:ProjectNoteInput(
                title:"Итоги встречи",body:"Зафиксировали владельца API",kind:.meeting,
                stage_id:research.id,is_pinned:true,owner:"Андрей",tags:["API"],
                occurred_date:"2026-09-12",participants:["Андрей","Ирина"],
                action_items:["Уточнить SLA","Подготовить прототип"]
            ),position:0
        )
        XCTAssertEqual(edited.kind,.meeting)
        XCTAssertEqual(edited.stage_id,research.id)
        XCTAssertEqual(edited.position,0)
        XCTAssertEqual(edited.occurred_date,"2026-09-12")
        XCTAssertEqual(edited.participants,["Андрей","Ирина"])
        XCTAssertEqual(edited.action_items,["Уточнить SLA","Подготовить прототип"])
        XCTAssertEqual(try store.projectNotes(projectID:projectID).map(\.id),
                       [general.id,risk.id,decision.id])

        let unpinned = try store.setProjectNotePinned(id:general.id,isPinned:false)
        XCTAssertFalse(unpinned.is_pinned)
        XCTAssertEqual(unpinned.position,0,"Закрепление — представление, а не отдельный порядок.")
        XCTAssertEqual(unpinned.title,"Итоги встречи")
        XCTAssertEqual(unpinned.body,"Зафиксировали владельца API")
        XCTAssertEqual(unpinned.stage_id,research.id)
        XCTAssertEqual(unpinned.owner,"Андрей")
        XCTAssertEqual(unpinned.tags,["API"])
        try store.reorderProjectNotes(
            projectID:projectID,orderedIDs:[decision.id,general.id,risk.id]
        )
        XCTAssertEqual(try store.projectNotes(projectID:projectID).map(\.position),[0,1,2])
        let beforePartialReorder = try store.projectNotes(projectID:projectID)
        XCTAssertThrowsError(try store.reorderProjectNotes(
            projectID:projectID,orderedIDs:[decision.id,general.id]
        ))
        XCTAssertEqual(try store.projectNotes(projectID:projectID),beforePartialReorder)

        let planning = try store.projectPlanning(projectID:projectID)
        XCTAssertEqual(planning.notes,try store.projectNotes(projectID:projectID))
        try store.deleteProjectNote(id:general.id)
        XCTAssertEqual(try store.projectNotes(projectID:projectID).map(\.id),[decision.id,risk.id])
        XCTAssertEqual(try store.projectNotes(projectID:projectID).map(\.position),[0,1])
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_details"),2,
                       "Расширенные поля удалённой заметки должны каскадно удаляться.")

        try store.deleteProjectStage(id:delivery.id)
        let detached = try XCTUnwrap(store.projectNotes(projectID:projectID).first(where:{ $0.id == decision.id }))
        XCTAssertNil(detached.stage_id,"Заметка должна пережить удаление этапа и потерять только связь.")
        XCTAssertEqual(detached.body,"Переносим кэш на клиент")

        let reset = try store.updateProjectNote(
            id:decision.id,
            input:ProjectNoteInput(
                title:"Решение",body:"Переносим кэш на клиент",kind:.decision
            )
        )
        XCTAssertEqual(reset.status,.active)
        XCTAssertEqual(reset.owner,"")
        XCTAssertEqual(reset.tags,[])
        XCTAssertEqual(reset.decision_rationale,"")
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_details"),1,
                       "Сброс всех расширенных полей должен удалить разреженную companion-строку.")
    }
    func testProjectNoteArchiveRestoresOriginalStatusAcrossBackupAndReopen() throws {
        _ = try store.addTask(input(project:"Платформа"))
        let projectID = try XCTUnwrap(store.project(named:"Платформа")?.id)
        let draft = try store.addProjectNote(
            input:ProjectNoteInput(title:"Пустой черновик",status:.draft),to:projectID
        )
        let active = try store.addProjectNote(
            input:ProjectNoteInput(title:"Контекст",body:"Рабочая заметка"),to:projectID
        )
        let resolved = try store.addProjectNote(
            input:ProjectNoteInput(title:"Решение",body:"Решение принято",status:.resolved),
            to:projectID
        )

        XCTAssertEqual(try store.setProjectNoteArchived(id:draft.id,isArchived:true).status,.archived)
        XCTAssertEqual(try store.setProjectNoteArchived(id:active.id,isArchived:true).status,.archived)
        XCTAssertEqual(try store.setProjectNoteArchived(id:resolved.id,isArchived:true).status,.archived)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_archive_states"),3)

        var editedDraft = try XCTUnwrap(
            store.projectNotes(projectID:projectID).first(where:{ $0.id == draft.id })
        ).input
        editedDraft.title = "Переименованный черновик"
        _ = try store.updateProjectNote(id:draft.id,input:editedDraft)

        let backupURL = directory.appendingPathComponent("archive-backup.sqlite3")
        try store.backup(to:backupURL)
        let reopened = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try reopened.setProjectNoteArchived(id:draft.id,isArchived:false).status,.draft)
        XCTAssertEqual(try reopened.projectNotes(projectID:projectID)
            .first(where:{ $0.id == draft.id })?.body,"")
        XCTAssertEqual(try reopened.setProjectNoteArchived(id:active.id,isArchived:false).status,.active)
        XCTAssertEqual(try reopened.setProjectNoteArchived(id:resolved.id,isArchived:false).status,.resolved)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"SELECT count(*) FROM project_note_archive_states"),0)

        let exported = try export()
        XCTAssertEqual((exported["project_note_archive_states"] as? [[String:Any]])?.count,3,
                       "JSON v9 должен сохранять возможность вернуть исходный статус заметки.")
    }
    func testDeletingArchivedNoteCascadesItsRestoreState() throws {
        _ = try store.addTask(input(project:"Платформа"))
        let projectID = try XCTUnwrap(store.project(named:"Платформа")?.id)
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Черновик",status:.draft),to:projectID
        )
        _ = try store.setProjectNoteArchived(id:note.id,isArchived:true)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_archive_states"),1)
        try store.deleteProjectNote(id:note.id)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_archive_states"),0)

        let projectNote = try store.addProjectNote(
            input:ProjectNoteInput(title:"Решение",body:"Принято",status:.resolved),to:projectID
        )
        _ = try store.setProjectNoteArchived(id:projectNote.id,isArchived:true)
        store = nil
        try executeSQL(at:url,sql:"""
        PRAGMA foreign_keys=ON;
        DELETE FROM tasks WHERE project='Платформа';
        DELETE FROM projects WHERE id=\(projectID);
        """)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_notes"),0)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_archive_states"),0)
        store = try PlannerStore(url:url,backupBeforeNative:false)
    }
    func testProjectKnowledgeIsIncludedInBackupAndSafeJSONExport() throws {
        _ = try store.addTask(input(project:"Платформа"))
        let projectID = try XCTUnwrap(store.project(named:"Платформа")?.id)
        let stage = try store.createProjectStage(
            input:ProjectStageInput(
                name:"Релиз",goal:"Передать MVP пользователям",
                definition_of_done:"Релиз развернут и метрики доступны"
            ),to:projectID
        )
        let note = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Go / No-Go",body:"Решение принимается после нагрузочного теста",
                kind:.decision,stage_id:stage.id,is_pinned:true,status:.resolved,
                owner:"Tech Lead",tags:["ADR","Release"],target_date:"2026-09-20",
                decision_rationale:"Метрики должны подтвердить запас производительности",
                decision_date:"2026-09-18"
            ),to:projectID
        )

        let backupURL = directory.appendingPathComponent("knowledge-backup.sqlite3")
        try store.backup(to:backupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.projectStages(projectID:projectID).first,stage)
        XCTAssertEqual(try backup.projectNotes(projectID:projectID).first,note)

        let exported = try export()
        XCTAssertEqual(exported["schema_version"] as? Int,16)
        let details = try XCTUnwrap(exported["project_stage_details"] as? [[String:Any]])
        let notes = try XCTUnwrap(exported["project_notes"] as? [[String:Any]])
        let noteDetails = try XCTUnwrap(exported["project_note_details"] as? [[String:Any]])
        XCTAssertEqual(details.count,1)
        XCTAssertEqual(details[0]["goal"] as? String,"Передать MVP пользователям")
        XCTAssertEqual(notes.count,1)
        XCTAssertEqual(notes[0]["kind"] as? String,"decision")
        XCTAssertEqual(notes[0]["body"] as? String,"Решение принимается после нагрузочного теста")
        XCTAssertEqual(noteDetails.count,1)
        XCTAssertEqual(noteDetails[0]["note_id"] as? Int,Int(note.id))
        XCTAssertEqual(noteDetails[0]["status"] as? String,"resolved")
        XCTAssertEqual(noteDetails[0]["owner"] as? String,"Tech Lead")
        XCTAssertEqual(noteDetails[0]["tags_json"] as? String,"[\"ADR\",\"Release\"]")
        XCTAssertEqual(noteDetails[0]["decision_date"] as? String,"2026-09-18")
    }
    func testCorruptProjectKnowledgeIsRejectedBeforeBackupOrWrite() throws {
        let gapURL = directory.appendingPathComponent("note-gap.sqlite3")
        var gapStore:PlannerStore? = try PlannerStore(url:gapURL,backupBeforeNative:false)
        _ = try gapStore!.addTask(input(project:"A"))
        let gapProjectID = try XCTUnwrap(gapStore!.project(named:"A")?.id)
        _ = try gapStore!.addProjectNote(
            input:ProjectNoteInput(title:"Первая",body:"Текст"),to:gapProjectID
        )
        _ = try gapStore!.addProjectNote(
            input:ProjectNoteInput(title:"Вторая",body:"Текст"),to:gapProjectID
        )
        gapStore = nil
        try executeSQL(at:gapURL,sql:"UPDATE project_notes SET position=3 WHERE position=1")
        let gapBytes = try Data(contentsOf:gapURL)
        XCTAssertThrowsError(try PlannerStore(url:gapURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Порядок заметок"))
        }
        XCTAssertEqual(try Data(contentsOf:gapURL),gapBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:gapURL.deletingLastPathComponent().appendingPathComponent("Backups").path
        ))

        let crossURL = directory.appendingPathComponent("note-cross-stage.sqlite3")
        var crossStore:PlannerStore? = try PlannerStore(url:crossURL,backupBeforeNative:false)
        _ = try crossStore!.addTask(input(project:"A"))
        _ = try crossStore!.addTask(input(project:"B"))
        let aProjectID = try XCTUnwrap(crossStore!.project(named:"A")?.id)
        let bProjectID = try XCTUnwrap(crossStore!.project(named:"B")?.id)
        let aStage = try crossStore!.addProjectStage(name:"A1",to:aProjectID)
        let bStage = try crossStore!.addProjectStage(name:"B1",to:bProjectID)
        _ = try crossStore!.addProjectNote(
            input:ProjectNoteInput(title:"Связь",body:"Текст",stage_id:aStage.id),to:aProjectID
        )
        crossStore = nil
        try executeSQL(at:crossURL,sql:"UPDATE project_notes SET stage_id=\(bStage.id)")
        let crossBytes = try Data(contentsOf:crossURL)
        XCTAssertThrowsError(try PlannerStore(url:crossURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("этапом другого проекта"))
        }
        XCTAssertEqual(try Data(contentsOf:crossURL),crossBytes)

        let canonicalURL = directory.appendingPathComponent("noncanonical-stage-details.sqlite3")
        var canonicalStore:PlannerStore? = try PlannerStore(url:canonicalURL,backupBeforeNative:false)
        _ = try canonicalStore!.addTask(input(project:"A"))
        let canonicalProjectID = try XCTUnwrap(canonicalStore!.project(named:"A")?.id)
        let detailed = try canonicalStore!.createProjectStage(
            input:ProjectStageInput(name:"Этап",goal:"Цель"),to:canonicalProjectID
        )
        canonicalStore = nil
        try executeSQL(
            at:canonicalURL,
            sql:"UPDATE project_stage_details SET goal='  неконаничное значение  ' WHERE stage_id=\(detailed.id)"
        )
        XCTAssertThrowsError(try PlannerStore(url:canonicalURL,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("настройках этапов"))
        }

        let noteDetailsURL = directory.appendingPathComponent("corrupt-note-details.sqlite3")
        var noteDetailsStore:PlannerStore? = try PlannerStore(
            url:noteDetailsURL,backupBeforeNative:false
        )
        _ = try noteDetailsStore!.addTask(input(project:"A"))
        let detailsProjectID = try XCTUnwrap(noteDetailsStore!.project(named:"A")?.id)
        _ = try noteDetailsStore!.addProjectNote(
            input:ProjectNoteInput(
                title:"Риск",body:"Описание",kind:.risk,tags:["API"],risk_impact:.high
            ),to:detailsProjectID
        )
        noteDetailsStore = nil
        try executeSQL(at:noteDetailsURL,sql:"UPDATE project_note_details SET tags_json='not-json'")
        let noteDetailsBytes = try Data(contentsOf:noteDetailsURL)
        XCTAssertThrowsError(try PlannerStore(url:noteDetailsURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("заметках проекта"))
        }
        XCTAssertEqual(try Data(contentsOf:noteDetailsURL),noteDetailsBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:noteDetailsURL.deletingLastPathComponent().appendingPathComponent("Backups").path
        ))
    }
    func testCorruptStageControlsAndTaskPlanningDetailsAreRejectedBeforeWrites() throws {
        let controlsURL = directory.appendingPathComponent("corrupt-stage-controls.sqlite3")
        var controlsStore:PlannerStore? = try PlannerStore(url:controlsURL,backupBeforeNative:false)
        _ = try controlsStore!.addTask(input(project:"A"))
        let controlsProjectID = try XCTUnwrap(controlsStore!.project(named:"A")?.id)
        _ = try controlsStore!.addProjectStage(name:"Этап",to:controlsProjectID)
        controlsStore = nil
        try executeSQL(at:controlsURL,sql:"UPDATE project_stage_controls SET owner='  bad  '")
        let controlsBytes = try Data(contentsOf:controlsURL)
        XCTAssertThrowsError(try PlannerStore(url:controlsURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("настройках этапов"))
        }
        XCTAssertEqual(try Data(contentsOf:controlsURL),controlsBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:controlsURL.deletingLastPathComponent().appendingPathComponent("Backups").path
        ))

        let detailsURL = directory.appendingPathComponent("corrupt-task-details/case.sqlite3")
        var detailsStore:PlannerStore? = try PlannerStore(url:detailsURL,backupBeforeNative:false)
        let detailsTaskID = try detailsStore!.addTask(input(project:"A"))
        _ = try detailsStore!.updateTaskPlanning(
            taskID:detailsTaskID,stageID:nil,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[],
            details:TaskPlanningDetailsInput(labels:["backend"])
        )
        detailsStore = nil
        try executeSQL(
            at:detailsURL,
            sql:#"UPDATE task_planning_details SET labels_json='["API","api"]'"#
        )
        let detailsBytes = try Data(contentsOf:detailsURL)
        XCTAssertThrowsError(try PlannerStore(url:detailsURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("дополнительных настройках задач"))
        }
        XCTAssertEqual(try Data(contentsOf:detailsURL),detailsBytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:detailsURL.deletingLastPathComponent().appendingPathComponent("Backups").path
        ))
    }
    func testTaskScheduleUsesDueDateAsSourceOfTruthAndShiftsMilestonesAndIntervals() throws {
        let intervalID = try store.addTask(input(project:"План"))
        var planning = try store.setTaskSchedule(
            taskID:intervalID,startDate:"2026-09-10",dueDate:"2026-09-12"
        )
        XCTAssertEqual(planning.start_date,"2026-09-10")
        XCTAssertEqual(planning.due_date,"2026-09-12")
        XCTAssertEqual(try store.task(id:intervalID)?.due_date,"2026-09-12")

        planning = try store.shiftTaskSchedule(taskID:intervalID,byDays:3)
        XCTAssertEqual(planning.start_date,"2026-09-13")
        XCTAssertEqual(planning.due_date,"2026-09-15")
        var edited = try XCTUnwrap(store.task(id:intervalID)?.input)
        edited.due_date = "2026-09-16"
        try store.updateTask(id:intervalID,input:edited)
        XCTAssertEqual(try store.taskPlanning(taskID:intervalID).due_date,"2026-09-16")
        edited.due_date = "2026-09-01"
        XCTAssertThrowsError(try store.updateTask(id:intervalID,input:edited))
        XCTAssertEqual(try store.task(id:intervalID)?.due_date,"2026-09-16")

        let milestoneID = try store.addTask(input(project:"План",due:"2026-10-01"))
        let milestone = try store.shiftTaskSchedule(taskID:milestoneID,byDays:2)
        XCTAssertEqual(milestone.start_date,"")
        XCTAssertEqual(milestone.due_date,"2026-10-03")
        XCTAssertThrowsError(try store.setTaskSchedule(
            taskID:milestoneID,startDate:"2026-10-05",dueDate:""
        ))
    }
    func testDependenciesRejectDuplicatesSelfCrossProjectAndCycles() throws {
        let first = try store.addTask(input(project:"A"))
        let second = try store.addTask(input(project:"A"))
        let third = try store.addTask(input(project:"A"))
        let foreign = try store.addTask(input(project:"B"))

        _ = try store.addTaskDependency(taskID:second,predecessorID:first)
        _ = try store.addTaskDependency(taskID:third,predecessorID:second)
        XCTAssertEqual(try store.taskPlanning(taskID:third).predecessor_ids,[second])
        XCTAssertThrowsError(try store.addTaskDependency(taskID:second,predecessorID:first))
        XCTAssertThrowsError(try store.addTaskDependency(taskID:first,predecessorID:first))
        XCTAssertThrowsError(try store.addTaskDependency(taskID:first,predecessorID:foreign))
        XCTAssertThrowsError(try store.addTaskDependency(taskID:first,predecessorID:third))
        XCTAssertTrue(try store.taskPlanning(taskID:first).predecessor_ids.isEmpty)

        try store.setStatus(id:first,status:"archived")
        XCTAssertEqual(try store.dependencies(taskID:second).map(\.predecessor_task_id),[first])
        try store.removeTaskDependency(taskID:second,predecessorID:first)
        XCTAssertTrue(try store.dependencies(taskID:second).isEmpty)
        XCTAssertThrowsError(try store.removeTaskDependency(taskID:second,predecessorID:first))
    }
    func testDependenciesCannotConnectParentAndChildAndHierarchyMoveIsAtomic() throws {
        let parent = try store.addTask(input(project:"A"))
        let child = try store.addSubtask(input(project:"A"),to:parent)
        XCTAssertThrowsError(try store.addTaskDependency(taskID:child,predecessorID:parent))
        XCTAssertThrowsError(try store.addTaskDependency(taskID:parent,predecessorID:child))
        XCTAssertTrue(try store.dependencies(taskID:child).isEmpty)
        XCTAssertTrue(try store.dependencies(taskID:parent).isEmpty)

        let futureParent = try store.addTask(input(project:"A"))
        let futureChild = try store.addTask(input(project:"A"))
        _ = try store.addTaskDependency(taskID:futureChild,predecessorID:futureParent)
        XCTAssertThrowsError(try store.moveSubtask(id:futureChild,to:futureParent))
        XCTAssertNil(try store.task(id:futureChild)?.parent_task_id)
        XCTAssertEqual(try store.dependencies(taskID:futureChild).map(\.predecessor_task_id),
                       [futureParent])
    }
    func testBulkPlanningMutationIsAtomicWhenDependencyWouldCycle() throws {
        let first = try store.addTask(input(project:"A"))
        let second = try store.addTask(input(project:"A"))
        let projectID = try XCTUnwrap(store.project(named:"A")?.id)
        let firstStage = try store.addProjectStage(name:"Первый",to:projectID)
        let secondStage = try store.addProjectStage(name:"Второй",to:projectID)
        _ = try store.updateTaskPlanning(
            taskID:first,stageID:firstStage.id,startDate:"2026-09-01",dueDate:"2026-09-05",
            manualBlockReason:"Ждём решение",predecessorIDs:[]
        )
        _ = try store.addTaskDependency(taskID:second,predecessorID:first)
        let before = try store.projectPlanning(projectID:projectID)

        XCTAssertThrowsError(try store.updateTaskPlanning(
            taskID:first,stageID:secondStage.id,startDate:"2026-10-01",dueDate:"2026-10-10",
            manualBlockReason:"Новое значение",predecessorIDs:[second]
        ))
        XCTAssertEqual(try store.projectPlanning(projectID:projectID),before)
        XCTAssertEqual(try store.task(id:first)?.due_date,"2026-09-05")
    }
    func testProjectRenamePreservesPlanningAndTaskFamilyMoveDropsProjectSpecificLinks() throws {
        let root = try store.addTask(input(project:"Старый"))
        let child = try store.addSubtask(input(),to:root)
        let peer = try store.addTask(input(project:"Старый"))
        let oldProject = try XCTUnwrap(store.project(named:"Старый"))
        let stage = try store.addProjectStage(name:"Работа",to:oldProject.id)
        _ = try store.updateTaskPlanning(
            taskID:root,stageID:stage.id,startDate:"2026-09-01",dueDate:"2026-09-10",
            manualBlockReason:"Ручная причина",predecessorIDs:[peer]
        )
        _ = try store.updateTaskPlanning(
            taskID:child,stageID:stage.id,startDate:"2026-09-02",dueDate:"2026-09-08",
            manualBlockReason:"Причина шага",predecessorIDs:[peer]
        )

        _ = try store.renameProject(id:oldProject.id,to:"Переименованный")
        XCTAssertEqual(try store.taskPlanning(taskID:root).stage_id,stage.id)
        XCTAssertEqual(try store.projectStages(projectID:oldProject.id).first?.id,stage.id)

        var changed = try XCTUnwrap(store.task(id:root)?.input)
        changed.project = "Новый"
        try store.updateTask(id:root,input:changed)
        for taskID in [root,child] {
            let planning = try store.taskPlanning(taskID:taskID)
            XCTAssertNil(planning.stage_id)
            XCTAssertFalse(planning.start_date.isEmpty)
            XCTAssertFalse(planning.manual_block_reason.isEmpty)
            XCTAssertTrue(planning.predecessor_ids.isEmpty)
        }
        XCTAssertTrue(try store.dependencies(taskID:peer).isEmpty)
        XCTAssertEqual(try store.task(id:child)?.project,"Новый")
    }
    func testMovingSubtaskAcrossProjectsClearsStageAndEdgesButKeepsPortableMetadata() throws {
        let source = try store.addTask(input(project:"A"))
        let child = try store.addSubtask(input(),to:source)
        let predecessor = try store.addTask(input(project:"A"))
        let destination = try store.addTask(input(project:"B"))
        let projectID = try XCTUnwrap(store.project(named:"A")?.id)
        let stage = try store.addProjectStage(name:"В работе",to:projectID)
        _ = try store.updateTaskPlanning(
            taskID:child,stageID:stage.id,startDate:"2026-09-03",dueDate:"2026-09-08",
            manualBlockReason:"Ждём макет",predecessorIDs:[predecessor]
        )

        try store.moveSubtask(id:child,to:destination)

        let planning = try store.taskPlanning(taskID:child)
        XCTAssertEqual(try store.task(id:child)?.project,"B")
        XCTAssertNil(planning.stage_id)
        XCTAssertEqual(planning.start_date,"2026-09-03")
        XCTAssertEqual(planning.due_date,"2026-09-08")
        XCTAssertEqual(planning.manual_block_reason,"Ждём макет")
        XCTAssertTrue(planning.predecessor_ids.isEmpty)
    }
    func testPlanningMetadataIsIncludedInSafeJSONExport() throws {
        let predecessor = try store.addTask(input(project:"A"))
        let taskID = try store.addTask(input(project:"A"))
        let projectID = try XCTUnwrap(store.project(named:"A")?.id)
        let stage = try store.addProjectStage(name:"MVP",to:projectID)
        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:stage.id,startDate:"2026-09-01",dueDate:"2026-09-20",
            manualBlockReason:"Нужен API",predecessorIDs:[predecessor],
            details:TaskPlanningDetailsInput(
                kind:.feature,state:.in_progress,assignee:"Андрей",story_points:5,
                labels:["mvp"],description:"Собрать рабочий сценарий.",schedule_mode:.task
            )
        )

        let backupURL = directory.appendingPathComponent("planning-backup.sqlite3")
        try store.backup(to:backupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.projectPlanning(projectID:projectID),
                       try store.projectPlanning(projectID:projectID))

        let exported = try export()
        XCTAssertEqual(exported["schema_version"] as? Int,16)
        XCTAssertEqual((exported["project_stages"] as? [[String:Any]])?.count,1)
        XCTAssertEqual((exported["project_stage_controls"] as? [[String:Any]])?.count,1)
        XCTAssertEqual((exported["task_planning"] as? [[String:Any]])?.count,1)
        let taskDetails = try XCTUnwrap(exported["task_planning_details"] as? [[String:Any]])
        XCTAssertEqual(taskDetails.count,1)
        XCTAssertEqual(taskDetails[0]["kind"] as? String,"feature")
        XCTAssertEqual(taskDetails[0]["state"] as? String,"in_progress")
        XCTAssertEqual(taskDetails[0]["description"] as? String,"Собрать рабочий сценарий.")
        XCTAssertEqual(taskDetails[0]["schedule_mode"] as? String,"task")
        XCTAssertEqual((exported["task_dependencies"] as? [[String:Any]])?.count,1)
        let tasks = try XCTUnwrap(exported["tasks"] as? [[String:Any]])
        XCTAssertEqual(tasks.first(where:{ $0["id"] as? Int64 == taskID })?["due_date"] as? String,
                       "2026-09-20")
    }
    func testTaskPlanningDetailsEstimateAndPriorityRoundTripAtomically() throws {
        let predecessor = try store.addTask(input(project:"A"))
        let taskID = try store.addTask(input(project:"A"))
        let projectID = try XCTUnwrap(store.project(named:"A")?.id)
        let stage = try store.addProjectStage(name:"Разработка",to:projectID)
        let details = TaskPlanningDetailsInput(
            kind:.bug,state:.review,assignee:"Ирина",story_points:8,
            labels:["backend","critical"],description:"Устранить гонку при синхронизации.",
            schedule_mode:.milestone
        )
        var snapshot = try store.updateTaskPlanning(
            taskID:taskID,stageID:stage.id,startDate:"2026-09-10",dueDate:"2026-09-20",
            manualBlockReason:"Нужен стенд",predecessorIDs:[predecessor],details:details,
            remainingMinutes:90,priority:1
        )
        var planning = try XCTUnwrap(snapshot.task_planning.first(where:{ $0.task_id == taskID }))
        XCTAssertEqual(planning.detailsInput,details)
        XCTAssertEqual(planning.predecessor_ids,[predecessor])
        XCTAssertEqual(try store.task(id:taskID)?.minutes,90)
        XCTAssertEqual(try store.task(id:taskID)?.priority,1)
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM task_planning_details WHERE task_id=\(taskID)"
        ),1)

        let backupURL = directory.appendingPathComponent("workflow-backup.sqlite3")
        try store.backup(to:backupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.taskPlanning(taskID:taskID).detailsInput,details)

        snapshot = try store.updateTaskPlanning(
            taskID:taskID,stageID:stage.id,startDate:"2026-09-10",dueDate:"2026-09-21",
            manualBlockReason:"Стенд доступен",predecessorIDs:[predecessor]
        )
        planning = try XCTUnwrap(snapshot.task_planning.first(where:{ $0.task_id == taskID }))
        XCTAssertEqual(planning.detailsInput,details,
                       "Старая сигнатура обновления не должна затирать новые настройки.")
        XCTAssertEqual(try store.task(id:taskID)?.minutes,90)
        XCTAssertEqual(try store.task(id:taskID)?.priority,1)

        let beforeInvalid = try store.projectPlanning(projectID:projectID)
        XCTAssertThrowsError(try store.updateTaskPlanning(
            taskID:taskID,stageID:nil,startDate:"",dueDate:"2026-10-01",
            manualBlockReason:"Будет отменено",predecessorIDs:[],
            details:TaskPlanningDetailsInput(labels:["API","api"]),
            remainingMinutes:120,priority:3
        ))
        XCTAssertEqual(try store.projectPlanning(projectID:projectID),beforeInvalid,
                       "Ошибка новых полей должна откатить даты, связи и старые поля задачи.")

        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:stage.id,startDate:"2026-09-10",dueDate:"2026-09-21",
            manualBlockReason:"Стенд доступен",predecessorIDs:[predecessor],
            details:TaskPlanningDetailsInput()
        )
        planning = try store.taskPlanning(taskID:taskID)
        XCTAssertEqual(planning.detailsInput,TaskPlanningDetailsInput())
        XCTAssertEqual(try intScalar(
            at:url,sql:"SELECT count(*) FROM task_planning_details WHERE task_id=\(taskID)"
        ),0,"Значения по умолчанию не должны создавать строку companion-таблицы.")
    }
    func testAllPlanningMutationsInvalidatePlansContainingChangedTask() throws {
        let predecessor = try store.addTask(input(project:"MindFlow"))
        let taskID = try store.addTask(input(project:"MindFlow"))

        func assertInvalidated(_ mutation:() throws -> Void,
                               file:StaticString = #filePath,line:UInt = #line) throws {
            _ = try store.savePlan(settings())
            XCTAssertNotNil(try store.plan(day:settings().day),file:file,line:line)
            try mutation()
            XCTAssertNil(try store.plan(day:settings().day),file:file,line:line)
        }

        try assertInvalidated {
            _ = try store.setTaskSchedule(
                taskID:taskID,startDate:"2026-09-10",dueDate:"2026-09-20"
            )
        }
        try assertInvalidated {
            _ = try store.setTaskManualBlockReason(taskID:taskID,reason:"Ждём API")
        }
        try assertInvalidated {
            _ = try store.addTaskDependency(taskID:taskID,predecessorID:predecessor)
        }
        try assertInvalidated {
            _ = try store.updateTaskPlanning(
                taskID:taskID,stageID:nil,startDate:"2026-09-10",dueDate:"2026-09-20",
                manualBlockReason:"Ждём API",predecessorIDs:[predecessor],
                details:TaskPlanningDetailsInput(kind:.feature,state:.in_progress)
            )
        }
        try assertInvalidated {
            _ = try store.updateTaskPlanning(
                taskID:taskID,stageID:nil,startDate:"2026-09-10",dueDate:"2026-09-20",
                manualBlockReason:"Ждём API",predecessorIDs:[predecessor],remainingMinutes:45
            )
        }
        try assertInvalidated {
            _ = try store.updateTaskPlanning(
                taskID:taskID,stageID:nil,startDate:"2026-09-10",dueDate:"2026-09-20",
                manualBlockReason:"Ждём API",predecessorIDs:[predecessor],priority:1
            )
        }
    }
    func testDayPlanEligibilityUsesWorkflowDependenciesDatesAndStageState() throws {
        func add(_ title:String) throws -> Int64 {
            var value = input(project:"MindFlow")
            value.title = title
            return try store.addTask(value)
        }
        func configure(
            _ taskID:Int64,stageID:Int64? = nil,start:String = "",due:String = "",
            reason:String = "",predecessors:[Int64] = [],
            details:TaskPlanningDetailsInput? = nil
        ) throws {
            _ = try store.updateTaskPlanning(
                taskID:taskID,stageID:stageID,startDate:start,dueDate:due,
                manualBlockReason:reason,predecessorIDs:predecessors,details:details
            )
        }
        func consideredIDs(_ plan:DayPlan) -> Set<Int64> {
            Set(plan.blocks.compactMap(\.task_id)).union(plan.remaining.map(\.task_id))
        }

        let eligible = try add("Доступна автоматически")
        let inReview = try add("На проверке")
        try configure(inReview,details:TaskPlanningDetailsInput(state:.review))

        let manuallyBlocked = try add("Ручная блокировка")
        try configure(manuallyBlocked,reason:"Ждём доступ")
        let future = try add("Будущая задача")
        try configure(future,start:"2026-09-13",due:"2026-09-20")
        let backlog = try add("Бэклог")
        try configure(backlog,details:TaskPlanningDetailsInput(state:.backlog))
        let paused = try add("На паузе")
        try configure(paused,details:TaskPlanningDetailsInput(state:.paused))
        let milestone = try add("Контрольная точка")
        try configure(milestone,details:TaskPlanningDetailsInput(schedule_mode:.milestone))

        let projectID = try XCTUnwrap(store.project(named:"MindFlow")?.id)
        let plannedStage = try store.addProjectStage(name:"Запланирован",to:projectID)
        let automaticStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Автоматический",state:.automatic),to:projectID
        )
        let activeStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Активный",state:.active),to:projectID
        )
        let pausedStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Пауза",state:.paused),to:projectID
        )
        let completedStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Завершён",state:.completed),to:projectID
        )
        let skippedStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Пропущен",state:.skipped),to:projectID
        )
        let plannedStageTask = try add("Задача будущего этапа")
        let automaticStageTask = try add("Задача автоматического этапа")
        let activeStageTask = try add("Задача активного этапа")
        let pausedStageTask = try add("Задача этапа на паузе")
        let completedStageTask = try add("Задача завершённого этапа")
        let skippedStageTask = try add("Задача пропущенного этапа")
        try configure(plannedStageTask,stageID:plannedStage.id)
        try configure(automaticStageTask,stageID:automaticStage.id)
        try configure(activeStageTask,stageID:activeStage.id)
        try configure(pausedStageTask,stageID:pausedStage.id)
        try configure(completedStageTask,stageID:completedStage.id)
        try configure(skippedStageTask,stageID:skippedStage.id)

        let predecessor = try add("Незавершённый предшественник")
        let dependent = try add("Зависимая задача")
        try configure(dependent,predecessors:[predecessor])

        let first = try store.savePlan(settings())
        XCTAssertEqual(consideredIDs(first),Set([
            eligible,inReview,automaticStageTask,activeStageTask,predecessor
        ]))
        XCTAssertFalse(consideredIDs(first).contains(dependent))

        try store.setStatus(id:predecessor,status:"done")
        let second = try store.savePlan(settings())
        XCTAssertEqual(consideredIDs(second),Set([
            eligible,inReview,automaticStageTask,activeStageTask,dependent
        ]))

        _ = try store.updateProjectStage(
            id:plannedStage.id,input:ProjectStageInput(name:"Запланирован",state:.active)
        )
        XCTAssertNil(try store.plan(day:settings().day))
        XCTAssertTrue(consideredIDs(try store.savePlan(settings())).contains(plannedStageTask))
    }
    func testDayPlanSubtaskInheritsParentStageUntilExplicitlyAssigned() throws {
        var parentInput = input(project:"MindFlow")
        parentInput.title = "Контейнер"
        let parentID = try store.addTask(parentInput)
        var childInput = input(project:"MindFlow")
        childInput.title = "Исполнимый шаг"
        let childID = try store.addSubtask(childInput,to:parentID)
        let projectID = try XCTUnwrap(store.project(named:"MindFlow")?.id)
        let pausedStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Приостановлен",state:.paused),to:projectID
        )
        let activeStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Активен",state:.active),to:projectID
        )
        _ = try store.setTaskStage(taskID:parentID,stageID:pausedStage.id)

        var plan = try store.savePlan(settings())
        XCTAssertFalse(plan.blocks.contains(where:{ $0.task_id == childID }))
        XCTAssertFalse(plan.remaining.contains(where:{ $0.task_id == childID }))

        _ = try store.setTaskStage(taskID:childID,stageID:activeStage.id)
        plan = try store.savePlan(settings())
        XCTAssertTrue(
            plan.blocks.contains(where:{ $0.task_id == childID }) ||
            plan.remaining.contains(where:{ $0.task_id == childID }),
            "Явный этап подзадачи должен иметь приоритет над унаследованным этапом родителя."
        )

        _ = try store.setTaskStage(taskID:childID,stageID:nil)
        _ = try store.updateProjectStage(
            id:pausedStage.id,
            input:ProjectStageInput(name:"Приостановлен",state:.active)
        )
        plan = try store.savePlan(settings())
        XCTAssertTrue(
            plan.blocks.contains(where:{ $0.task_id == childID }) ||
            plan.remaining.contains(where:{ $0.task_id == childID })
        )
    }
    func testTaskPlanningReadUsesOneSnapshotAcrossBaseAndDependencyQueries() throws {
        let predecessor = try store.addTask(input(project:"A"))
        let taskID = try store.addTask(input(project:"A",due:"2026-09-10"))
        let reader = try PlannerStore(url:url,backupBeforeNative:false)
        let reachedCheckpoint = DispatchSemaphore(value:0)
        let resumeRead = DispatchSemaphore(value:0)
        let readDone = DispatchSemaphore(value:0)
        let writerDone = DispatchSemaphore(value:0)
        let readResult = LockedBox<Result<TaskPlanning,Error>>()
        let writeResult = LockedBox<Result<Void,Error>>()
        reader.readCheckpointForTesting = { checkpoint in
            guard checkpoint == "taskPlanning.base" else { return }
            reachedCheckpoint.signal()
            _ = resumeRead.wait(timeout:.now()+5)
        }

        DispatchQueue.global().async {
            defer { readDone.signal() }
            do { readResult.set(.success(try reader.taskPlanning(taskID:taskID))) }
            catch { readResult.set(.failure(error)) }
        }
        XCTAssertEqual(reachedCheckpoint.wait(timeout:.now()+5),.success)
        DispatchQueue.global().async { [store] in
            defer { writerDone.signal() }
            do {
                _ = try store!.updateTaskPlanning(
                    taskID:taskID,stageID:nil,startDate:"2026-09-11",dueDate:"2026-09-12",
                    manualBlockReason:"",predecessorIDs:[predecessor]
                )
                writeResult.set(.success(()))
            } catch { writeResult.set(.failure(error)) }
        }
        XCTAssertEqual(writerDone.wait(timeout:.now()+0.1),.timedOut,
                       "Writer must not commit between the two logical read steps.")
        resumeRead.signal()
        XCTAssertEqual(readDone.wait(timeout:.now()+5),.success)
        XCTAssertEqual(writerDone.wait(timeout:.now()+5),.success)

        let read = try readResult.get()?.get()
        XCTAssertEqual(read?.due_date,"2026-09-10")
        XCTAssertTrue(read?.predecessor_ids.isEmpty == true)
        XCTAssertNoThrow(try writeResult.get()?.get())
        XCTAssertEqual(try store.taskPlanning(taskID:taskID).predecessor_ids,[predecessor])
    }
    func testDependenciesReadUsesOneSnapshotAcrossProjectAndEdgeQueries() throws {
        let oldPredecessor = try store.addTask(input(project:"A"))
        let taskID = try store.addTask(input(project:"A"))
        let newPredecessor = try store.addTask(input(project:"B"))
        _ = try store.addTaskDependency(taskID:taskID,predecessorID:oldPredecessor)
        let reader = try PlannerStore(url:url,backupBeforeNative:false)
        let reachedCheckpoint = DispatchSemaphore(value:0)
        let resumeRead = DispatchSemaphore(value:0)
        let readDone = DispatchSemaphore(value:0)
        let writerDone = DispatchSemaphore(value:0)
        let readResult = LockedBox<Result<[TaskDependency],Error>>()
        let writeResult = LockedBox<Result<Void,Error>>()
        reader.readCheckpointForTesting = { checkpoint in
            guard checkpoint == "dependencies.project" else { return }
            reachedCheckpoint.signal()
            _ = resumeRead.wait(timeout:.now()+5)
        }

        DispatchQueue.global().async {
            defer { readDone.signal() }
            do { readResult.set(.success(try reader.dependencies(taskID:taskID))) }
            catch { readResult.set(.failure(error)) }
        }
        XCTAssertEqual(reachedCheckpoint.wait(timeout:.now()+5),.success)
        let databaseURL = url
        DispatchQueue.global().async {
            defer { writerDone.signal() }
            do {
                try executeSQLiteSQL(at:databaseURL,sql:"""
                BEGIN IMMEDIATE;
                UPDATE tasks SET project='B',updated_at='new' WHERE id=\(taskID);
                DELETE FROM task_dependencies WHERE task_id=\(taskID) OR predecessor_task_id=\(taskID);
                INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at)
                VALUES(\(taskID),\(newPredecessor),'new');
                COMMIT;
                """)
                writeResult.set(.success(()))
            } catch { writeResult.set(.failure(error)) }
        }
        XCTAssertEqual(writerDone.wait(timeout:.now()+0.1),.timedOut,
                       "Writer must not commit after only the project lookup.")
        resumeRead.signal()
        XCTAssertEqual(readDone.wait(timeout:.now()+5),.success)
        XCTAssertEqual(writerDone.wait(timeout:.now()+5),.success)

        XCTAssertEqual(try readResult.get()?.get().map(\.predecessor_task_id),[oldPredecessor])
        XCTAssertNoThrow(try writeResult.get()?.get())
        XCTAssertEqual(try store.dependencies(taskID:taskID).map(\.predecessor_task_id),[newPredecessor])
    }
    func testStoreSnapshotCannotMixProjectsWithTasksFromConcurrentCommit() throws {
        let originalTask = try store.addTask(input(project:"A"))
        let reader = try PlannerStore(url:url,backupBeforeNative:false)
        let reachedCheckpoint = DispatchSemaphore(value:0)
        let resumeRead = DispatchSemaphore(value:0)
        let readDone = DispatchSemaphore(value:0)
        let writerDone = DispatchSemaphore(value:0)
        let readResult = LockedBox<Result<PlannerStoreSnapshot,Error>>()
        let writeResult = LockedBox<Result<Void,Error>>()
        reader.readCheckpointForTesting = { checkpoint in
            guard checkpoint == "snapshot.projects" else { return }
            reachedCheckpoint.signal()
            _ = resumeRead.wait(timeout:.now()+5)
        }

        DispatchQueue.global().async {
            defer { readDone.signal() }
            do { readResult.set(.success(try reader.snapshot(day:"2026-09-12"))) }
            catch { readResult.set(.failure(error)) }
        }
        XCTAssertEqual(reachedCheckpoint.wait(timeout:.now()+5),.success)
        DispatchQueue.global().async { [store] in
            defer { writerDone.signal() }
            do {
                _ = try store!.addTask(input(project:"B"))
                writeResult.set(.success(()))
            } catch { writeResult.set(.failure(error)) }
        }
        XCTAssertEqual(writerDone.wait(timeout:.now()+0.1),.timedOut)
        resumeRead.signal()
        XCTAssertEqual(readDone.wait(timeout:.now()+5),.success)
        XCTAssertEqual(writerDone.wait(timeout:.now()+5),.success)

        let snapshot = try readResult.get()?.get()
        XCTAssertEqual(snapshot?.projects.map(\.name),["A"])
        XCTAssertEqual(snapshot?.tasks.map(\.id),[originalTask])
        XCTAssertEqual(snapshot?.project_planning.map(\.project.name),["A"])
        XCTAssertNoThrow(try writeResult.get()?.get())
        XCTAssertEqual(Set(try store.projects().map(\.name)),Set(["A","B"]))
    }
    func testConcurrentDuplicateMaterialInsertIsIdempotent() throws {
        _ = try store.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(store.project(named:"Работа")?.id)
        let second = try PlannerStore(url:url,backupBeforeNative:false)
        let group = DispatchGroup()
        let errors = LockedErrors()
        for index in 0..<12 {
            let target = index.isMultiple(of:2) ? store! : second
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do { _ = try target.addProjectMaterials([material()],to:projectID) }
                catch { errors.add(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout:.now()+20),.success)
        XCTAssertEqual(errors.count,0)
        XCTAssertEqual(try store.materials(projectID:projectID).count,1)
        XCTAssertEqual(try store.materials(projectID:projectID).first?.position,0)
    }
    func testPermanentDeleteRejectsContainerAndCompactsSiblingOrder() throws {
        let parent = try store.addTask(input())
        let first = try store.addSubtask(input(),to:parent)
        let second = try store.addSubtask(input(),to:parent)
        XCTAssertThrowsError(try store.deleteTask(id:parent))

        try store.deleteTask(id:first)
        XCTAssertNil(try store.task(id:first,includeArchived:true))
        XCTAssertEqual(try store.subtasks(of:parent).map(\.id),[second])
        XCTAssertEqual(try store.subtasks(of:parent).first?.subtask_position,0)
        try store.deleteTask(id:second)
        try store.deleteTask(id:parent)
        XCTAssertTrue(try store.tasks(includeArchived:true).isEmpty)
    }
    func testMessageOrderAndLimits() throws {
        for n in 0..<90 { try store.addMessage(role:"user",content:"\(n)") }
        let messages = try store.messages()
        XCTAssertEqual(messages.count,80); XCTAssertEqual(messages.first?.content,"10"); XCTAssertEqual(messages.last?.content,"89")
        XCTAssertEqual((try export()["messages"] as? [[String:Any]])?.count,90)
    }
    func testInvalidDraftsAtomic() throws {
        XCTAssertThrowsError(try store.addMessage(role:"assistant",content:"Шаг",drafts:[input(),input(0)]))
        XCTAssertTrue(try store.messages().isEmpty)
        XCTAssertThrowsError(try store.addTask(input(),draftID:999))
        XCTAssertTrue(try store.tasks().isEmpty)
    }
    func testUnknownStatusAndTask() {
        XCTAssertThrowsError(try store.setStatus(id:1,status:"oops"))
        XCTAssertThrowsError(try store.updateTask(id:999,input:input()))
        XCTAssertThrowsError(try store.setStatus(id:999,status:"done"))
    }
    func testBackupAndNoOverwrite() throws {
        try store.addTask(input()); try store.addMessage(role:"user",content:"Личная запись")
        let backup = directory.appendingPathComponent("copy.sqlite3")
        try store.backup(to:backup)
        XCTAssertEqual(try permissions(backup),0o600)
        let copy = try PlannerStore(url:backup,backupBeforeNative:false)
        XCTAssertEqual(try store.tasks(),try copy.tasks()); XCTAssertEqual(try store.messages(),try copy.messages())
        XCTAssertThrowsError(try store.backup(to:backup))
    }
    func testSecureExportAndNoOverwrite() throws {
        try store.addTask(input())
        let destination = directory.appendingPathComponent("export.json")
        try store.exportJSON(to:destination)
        XCTAssertEqual(try permissions(destination),0o600)
        let original = try Data(contentsOf:destination)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with:original) as? [String:Any])
        XCTAssertThrowsError(try store.exportJSON(to:destination))
        XCTAssertEqual(try Data(contentsOf:destination),original)
    }
    func testCorruptPlanStillAllowsRecoveryExportAndBackup() throws {
        try store.addTask(input())
        try store.savePlan(settings())
        store = nil
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='{'")

        let recoveryStore = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertThrowsError(try recoveryStore.plan(day:"2026-09-12"))
        let exported = try XCTUnwrap(JSONSerialization.jsonObject(with:recoveryStore.exportJSON()) as? [String:Any])
        XCTAssertEqual((exported["tasks"] as? [[String:Any]])?.count,1)
        XCTAssertEqual((exported["plans"] as? [[String:Any]])?.first?["plan_json"] as? String,"{")

        let copyURL = directory.appendingPathComponent("recovery-copy.sqlite3")
        try recoveryStore.backup(to:copyURL)
        XCTAssertEqual(try permissions(copyURL),0o600)
        let copy = try PlannerStore(url:copyURL,backupBeforeNative:false)
        XCTAssertEqual(try copy.tasks().count,1)
        XCTAssertThrowsError(try copy.plan(day:"2026-09-12"))
    }
    func testFirstNativeLaunchBacksUpOnce() throws {
        try store.addTask(input())
        let native = try PlannerStore(url:url)
        XCTAssertNotNil(native.initialBackupURL)
        let second = try PlannerStore(url:url)
        XCTAssertNil(second.initialBackupURL)
        let backup = try PlannerStore(url:XCTUnwrap(native.initialBackupURL),backupBeforeNative:false)
        XCTAssertEqual(try backup.tasks(),try native.tasks())
    }
    func testReplacingDatabaseInvalidatesNativeBackupMarker() throws {
        try store.addTask(input())
        var firstNative:PlannerStore? = try PlannerStore(url:url)
        XCTAssertNotNil(firstNative?.initialBackupURL)
        store = nil
        firstNative = nil

        let replacementURL = directory.appendingPathComponent("replacement.sqlite3")
        var replacement:PlannerStore? = try PlannerStore(url:replacementURL,backupBeforeNative:false)
        var replacementInput = input(); replacementInput.title = "Задача из замены"
        _ = try replacement?.addTask(replacementInput)
        replacement = nil
        try FileManager.default.removeItem(at:url)
        try FileManager.default.moveItem(at:replacementURL,to:url)

        let reopened = try PlannerStore(url:url)
        let backupURL = try XCTUnwrap(reopened.initialBackupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.tasks().first?.title,"Задача из замены")
        XCTAssertNil(try PlannerStore(url:url).initialBackupURL)
    }
    func testLegacyNativeMarkerTriggersOneReplacementBackup() throws {
        let legacyMarker = directory.appendingPathComponent(".native-v03-initialized")
        try Data("Native 0.3 initialized. Backup, when required, completed before writes.\n".utf8).write(to:legacyMarker)
        let migrated = try PlannerStore(url:url)
        XCTAssertNotNil(migrated.initialBackupURL)
        let marker = directory.appendingPathComponent(".native-v16-initialized")
        XCTAssertTrue(String(decoding:try Data(contentsOf:marker),as:UTF8.self).hasPrefix("AndreyPlanner native marker v16\n"))
        XCTAssertNil(try PlannerStore(url:url).initialBackupURL)
    }
    func testReplacingDatabaseContentsOnSameInodeInvalidatesMarker() throws {
        try store.addTask(input())
        var firstNative:PlannerStore? = try PlannerStore(url:url)
        XCTAssertNotNil(firstNative?.initialBackupURL)
        store = nil
        firstNative = nil

        let originalInode = try fileNumber(url)
        let replacementURL = directory.appendingPathComponent("same-inode-replacement.sqlite3")
        var replacement:PlannerStore? = try PlannerStore(url:replacementURL,backupBeforeNative:false)
        var replacementInput = input(); replacementInput.title = "Задача после перезаписи"
        _ = try replacement?.addTask(replacementInput)
        replacement = nil
        try Data(contentsOf:replacementURL).write(to:url)
        XCTAssertEqual(try fileNumber(url),originalInode)

        let reopened = try PlannerStore(url:url)
        let backupURL = try XCTUnwrap(reopened.initialBackupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.tasks().first?.title,"Задача после перезаписи")
    }
    func testFutureSchemaRejectedWithoutDowngrade() throws {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        sqlite3_exec(handle,"PRAGMA user_version=99",nil,nil,nil); sqlite3_close(handle)
        XCTAssertThrowsError(try PlannerStore(url:url))
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        var statement:OpaquePointer?
        sqlite3_prepare_v2(handle,"PRAGMA user_version",-1,&statement,nil); sqlite3_step(statement)
        XCTAssertEqual(sqlite3_column_int(statement,0),99)
        sqlite3_finalize(statement); sqlite3_close(handle)
    }
    func testV1MigrationBacksUpBeforeWritesEvenWhenNativeBackupIsDisabled() throws {
        _ = try store.addTask(input())
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        DROP TABLE task_dependencies;
        DROP TABLE task_planning;
        DROP TABLE project_stages;
        DROP TABLE project_materials;
        DROP TABLE projects;
        DROP TABLE task_hierarchy;
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        PRAGMA user_version=1;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try migrated.tasks().count,1)
        XCTAssertTrue(isHexDatabaseID(try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
    }
    func testV2MigrationAddsEmptyHierarchyAfterMandatoryBackup() throws {
        let id = try store.addTask(input())
        let databaseID = try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))
        store = nil
        try executeSQL(at:url,sql:"DROP TABLE project_archive_states; DROP TABLE project_details; DROP TABLE project_note_archive_states; DROP TABLE project_note_details; DROP TABLE task_planning_details; DROP TABLE project_stage_controls; DROP TABLE project_notes; DROP TABLE project_stage_details; DROP TABLE task_dependencies; DROP TABLE task_planning; DROP TABLE project_stages; DROP TABLE project_materials; DROP TABLE projects; DROP TABLE task_hierarchy; PRAGMA user_version=2")

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),2)
        XCTAssertFalse(try tableNames(at:backupURL).contains("task_hierarchy"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertTrue(try tableNames(at:url).contains("task_hierarchy"))
        XCTAssertEqual(try migrated.rootTasks().map(\.id),[id])
        XCTAssertEqual(try textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"),databaseID)
    }
    func testV3MigrationSeedsStableProjectsAfterMandatoryBackup() throws {
        _ = try store.addTask(input(project:"Сайт для йоги"))
        _ = try store.addTask(input(project:"MindFlow"))
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        DROP TABLE task_dependencies;
        DROP TABLE task_planning;
        DROP TABLE project_stages;
        DROP TABLE project_materials;
        DROP TABLE projects;
        PRAGMA user_version=3;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),3)
        XCTAssertFalse(try tableNames(at:backupURL).contains("projects"))
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_materials"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(Set(try migrated.projects().map(\.name)),Set(["Сайт для йоги","MindFlow"]))
        XCTAssertTrue(try migrated.allProjectMaterials().isEmpty)
    }
    func testV4MigrationAddsEmptyProjectPlanningAfterMandatoryBackup() throws {
        let taskID = try store.addTask(input(project:"Существующий проект",due:"2026-09-30"))
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        DROP TABLE task_dependencies;
        DROP TABLE task_planning;
        DROP TABLE project_stages;
        PRAGMA user_version=4;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),4)
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_stages"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        let projectID = try XCTUnwrap(migrated.project(named:"Существующий проект")?.id)
        let snapshot = try migrated.projectPlanning(projectID:projectID)
        XCTAssertTrue(snapshot.stages.isEmpty)
        XCTAssertEqual(snapshot.tasks.map(\.id),[taskID])
        XCTAssertEqual(snapshot.task_planning.first?.due_date,"2026-09-30")
        XCTAssertTrue(snapshot.dependencies.isEmpty)
    }
    func testV5MigrationAddsProjectKnowledgeWithoutChangingExistingStages() throws {
        _ = try store.addTask(input(project:"Существующий проект"))
        let projectID = try XCTUnwrap(store.project(named:"Существующий проект")?.id)
        let legacyStage = try store.addProjectStage(name:"Реализация",to:projectID)
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        PRAGMA user_version=5;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),5)
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_stage_details"))
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_notes"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertTrue(try tableNames(at:url).contains("project_stage_details"))
        XCTAssertTrue(try tableNames(at:url).contains("project_notes"))
        let stage = try XCTUnwrap(migrated.projectStages(projectID:projectID).first)
        XCTAssertEqual(stage.id,legacyStage.id)
        XCTAssertEqual(stage.name,"Реализация")
        XCTAssertEqual(stage.goal,"")
        XCTAssertEqual(stage.definition_of_done,"")
        XCTAssertTrue(try migrated.projectNotes(projectID:projectID).isEmpty)
    }
    func testV6MigrationAddsProjectControlsWithLegacyAutomaticDefaults() throws {
        let taskID = try store.addTask(input(project:"Существующий проект",due:"2026-09-30"))
        let projectID = try XCTUnwrap(store.project(named:"Существующий проект")?.id)
        let legacyStage = try store.addProjectStage(name:"Реализация",to:projectID)
        _ = try store.setTaskStage(taskID:taskID,stageID:legacyStage.id)
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE project_note_details;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        PRAGMA user_version=6;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),6)
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_stage_controls"))
        XCTAssertFalse(try tableNames(at:backupURL).contains("task_planning_details"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertTrue(try tableNames(at:url).contains("project_stage_controls"))
        XCTAssertTrue(try tableNames(at:url).contains("task_planning_details"))

        let stage = try XCTUnwrap(migrated.projectStages(projectID:projectID).first)
        XCTAssertEqual(stage.id,legacyStage.id)
        XCTAssertEqual(stage.state,.automatic)
        XCTAssertEqual(stage.accent,.automatic)
        XCTAssertEqual(stage.planned_start_date,"")
        XCTAssertEqual(stage.planned_end_date,"")
        XCTAssertEqual(stage.wip_limit,0)
        XCTAssertEqual(stage.owner,"")
        let planning = try migrated.taskPlanning(taskID:taskID)
        XCTAssertEqual(planning.stage_id,legacyStage.id)
        XCTAssertEqual(planning.due_date,"2026-09-30")
        XCTAssertEqual(planning.kind,.task)
        XCTAssertEqual(planning.state,.automatic)
        XCTAssertEqual(planning.schedule_mode,.automatic)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_stage_controls"),0)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM task_planning_details"),0)
    }
    func testV7MigrationAddsProjectNoteDetailsWithLegacyDefaults() throws {
        _ = try store.addTask(input(project:"Существующий проект"))
        let projectID = try XCTUnwrap(store.project(named:"Существующий проект")?.id)
        let legacy = try store.addProjectNote(
            input:ProjectNoteInput(title:"Старая заметка",body:"Важный контекст"),to:projectID
        )
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_details"),0)
        store = nil
        try executeSQL(at:url,sql:"DROP TABLE project_archive_states; DROP TABLE project_details; DROP TABLE project_note_archive_states; DROP TABLE project_note_details; PRAGMA user_version=7")

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),7)
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_note_details"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertTrue(try tableNames(at:url).contains("project_note_details"))
        let restored = try XCTUnwrap(migrated.projectNotes(projectID:projectID).first)
        XCTAssertEqual(restored.id,legacy.id)
        XCTAssertEqual(restored.title,"Старая заметка")
        XCTAssertEqual(restored.body,"Важный контекст")
        XCTAssertEqual(restored.status,.active)
        XCTAssertEqual(restored.owner,"")
        XCTAssertEqual(restored.tags,[])
        XCTAssertEqual(restored.target_date,"")
    }
    func testV8MigrationAddsArchiveRestoreStateWithoutChangingLegacyNotes() throws {
        _ = try store.addTask(input(project:"Существующий проект"))
        let projectID = try XCTUnwrap(store.project(named:"Существующий проект")?.id)
        let legacyArchived = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Старая архивная заметка",body:"Контекст",status:.archived
            ),to:projectID
        )
        store = nil
        try executeSQL(at:url,sql:"DROP TABLE project_archive_states; DROP TABLE project_details; DROP TABLE project_note_archive_states; PRAGMA user_version=8")

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),8)
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_note_archive_states"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertTrue(try tableNames(at:url).contains("project_note_archive_states"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_note_archive_states"),1)
        XCTAssertEqual(
            try migrated.setProjectNoteArchived(id:legacyArchived.id,isArchived:false).status,
            .active,
            "У старых архивных заметок нет истории, поэтому используется безопасный active."
        )
    }
    func testV9MigrationAddsProjectDetailsWithSafeDefaultsAfterMandatoryBackup() throws {
        let taskID = try store.addTask(input(project:"Старый проект"))
        let legacy = try XCTUnwrap(store.project(named:"Старый проект"))
        _ = try store.addProjectStage(name:"Существующий этап",to:legacy.id)
        store = nil
        try executeSQL(at:url,sql:"DROP TABLE project_archive_states; DROP TABLE project_details; PRAGMA user_version=9")

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),9)
        XCTAssertFalse(try tableNames(at:backupURL).contains("project_details"))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertTrue(try tableNames(at:url).contains("project_details"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM project_details"),0)

        let restored = try XCTUnwrap(migrated.project(named:"Старый проект"))
        XCTAssertEqual(restored.id,legacy.id)
        XCTAssertEqual(restored.input,ProjectInput(name:"Старый проект"))
        let planning = try migrated.projectPlanning(projectID:legacy.id)
        XCTAssertEqual(planning.project,restored)
        XCTAssertEqual(planning.tasks.map(\.id),[taskID])
        XCTAssertEqual(planning.stages.map(\.name),["Существующий этап"])
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
    }
    func testV11MigrationCreatesTypedTeamGraphAndKeepsLegacyFallbacks() throws {
        let first = try store.createProject(
            input:ProjectInput(
                name:"Платформа",goal:"Сохранить данные при миграции",owner:"Мария Иванова"
            )
        ).project
        let stage = try store.createProjectStage(
            input:ProjectStageInput(name:"Разработка",owner:"  мария   иванова  "),to:first.id
        )
        let firstTaskID = try store.addTask(input(project:first.name))
        _ = try store.updateTaskPlanning(
            taskID:firstTaskID,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
            predecessorIDs:[],details:TaskPlanningDetailsInput(assignee:"МАРИЯ ИВАНОВА")
        )
        let meeting = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Синхронизация",body:"Обсудили миграцию",kind:.meeting,
                owner:"мария иванова",participants:["Ирина Петрова","..."]
            ),to:first.id
        )
        let secondTaskID = try store.addTask(input(project:"Мобильное приложение"))
        _ = try store.updateTaskPlanning(
            taskID:secondTaskID,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
            predecessorIDs:[],details:TaskPlanningDetailsInput(assignee:"ИРИНА  ПЕТРОВА")
        )
        let expectedProjects = try store.projects()
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE IF EXISTS project_team_assignments;
        DROP TABLE IF EXISTS project_memberships;
        DROP TABLE IF EXISTS project_team_scopes;
        DROP TABLE IF EXISTS team_members;
        DROP TABLE IF EXISTS team_workspaces;
        PRAGMA user_version=11;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),11)
        for table in [
            "team_workspaces","team_members","project_team_scopes",
            "project_memberships","project_team_assignments"
        ] {
            XCTAssertFalse(try tableNames(at:backupURL).contains(table))
            XCTAssertTrue(try tableNames(at:url).contains(table))
        }
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try migrated.projects(),expectedProjects)
        XCTAssertEqual(try migrated.task(id:secondTaskID)?.project,"Мобильное приложение")
        XCTAssertEqual(
            try migrated.projects().first(where:{ $0.id == first.id })?.goal,
            "Сохранить данные при миграции"
        )

        let directory = try migrated.teamDirectory()
        XCTAssertEqual(directory.workspaces.filter { !$0.metadata.isArchived }.count,1)
        XCTAssertEqual(Set(directory.members.map(\.displayName)),["Мария Иванова","ИРИНА ПЕТРОВА"])
        XCTAssertEqual(directory.members.count,2,"Варианты регистра, пробелов и разделителей должны объединяться.")
        XCTAssertEqual(directory.memberships.count,3)
        XCTAssertEqual(directory.assignments.count,6)
        let maria = try XCTUnwrap(directory.members.first { $0.displayName == "Мария Иванова" })
        let irina = try XCTUnwrap(directory.members.first { $0.displayName == "ИРИНА ПЕТРОВА" })
        XCTAssertEqual(
            directory.memberships.first { $0.projectID == first.id && $0.memberID == maria.id }?.role,
            .owner
        )
        XCTAssertTrue(directory.assignments.contains {
            $0.memberID == maria.id && $0.targetKind == .project && $0.targetID == first.id &&
                $0.responsibility == .projectOwner
        })
        XCTAssertTrue(directory.assignments.contains {
            $0.memberID == maria.id && $0.targetKind == .stage && $0.targetID == stage.id &&
                $0.responsibility == .stageOwner
        })
        XCTAssertTrue(directory.assignments.contains {
            $0.memberID == maria.id && $0.targetKind == .task && $0.targetID == firstTaskID &&
                $0.responsibility == .primaryAssignee
        })
        XCTAssertTrue(directory.assignments.contains {
            $0.memberID == maria.id && $0.targetKind == .note && $0.targetID == meeting.id &&
                $0.responsibility == .noteOwner
        })
        XCTAssertTrue(directory.assignments.contains {
            $0.memberID == irina.id && $0.targetKind == .note && $0.targetID == meeting.id &&
                $0.responsibility == .meetingParticipant
        })
        let secondProject = try XCTUnwrap(migrated.project(named:"Мобильное приложение"))
        XCTAssertEqual(
            directory.memberships.first {
                $0.projectID == secondProject.id && $0.memberID == irina.id
            }?.role,.member,
            "Исполнитель задачи не должен автоматически становиться владельцем проекта."
        )
        XCTAssertFalse(directory.assignments.contains {
            $0.projectID == secondProject.id && $0.responsibility == .projectOwner
        })

        // Typed links are additive during migration. Original strings remain
        // available to older exports and as a manual fallback until edited.
        XCTAssertEqual(try migrated.project(named:first.name)?.owner,"Мария Иванова")
        XCTAssertEqual(try migrated.projectStages(projectID:first.id).first?.owner,"мария   иванова")
        XCTAssertEqual(try migrated.taskPlanning(taskID:firstTaskID).assignee,"МАРИЯ ИВАНОВА")
        let restoredMeeting = try XCTUnwrap(
            migrated.projectNotes(projectID:first.id).first { $0.id == meeting.id }
        )
        XCTAssertEqual(restoredMeeting.owner,"мария иванова")
        XCTAssertEqual(restoredMeeting.participants,["Ирина Петрова","..."])
        XCTAssertFalse(directory.members.contains { $0.displayName == "..." })
        XCTAssertEqual(Set(directory.projectScopes.map(\.projectID)),Set(expectedProjects.map(\.id)))
        XCTAssertEqual(Set(directory.projectScopes.map(\.workspaceID)),Set(directory.workspaces.map(\.id)))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)

        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try reopened.teamDirectory(),directory,"Повторное открытие не должно повторять миграцию.")
    }
    func testPythonV0SchemaMigratesToV14WithoutLosingData() throws {
        _ = try store.addTask(input())
        try store.addMessage(role:"user",content:"Из Python")
        store = nil
        try executeSQL(at:url,sql:"""
        DROP INDEX idx_drafts_message_id;
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        DROP TABLE task_dependencies;
        DROP TABLE task_planning;
        DROP TABLE project_stages;
        DROP TABLE project_materials;
        DROP TABLE projects;
        DROP TABLE task_hierarchy;
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        PRAGMA user_version=0;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try migrated.tasks().count,1)
        XCTAssertEqual(try migrated.messages().first?.content,"Из Python")
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA application_id"),0x41504C4E)
        XCTAssertTrue(isHexDatabaseID(try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))))
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),0)
        XCTAssertFalse(try tableNames(at:backupURL).contains("app_metadata"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
    }
    func testMigrationStopsBeforeWritesWhenMandatoryBackupFails() throws {
        store = nil
        try executeSQL(at:url,sql:"DROP TABLE project_archive_states; DROP TABLE project_details; DROP TABLE project_note_archive_states; DROP TABLE project_note_details; DROP TABLE task_planning_details; DROP TABLE project_stage_controls; DROP TABLE project_notes; DROP TABLE project_stage_details; DROP TABLE task_dependencies; DROP TABLE task_planning; DROP TABLE project_stages; DROP TABLE project_materials; DROP TABLE projects; DROP TABLE task_hierarchy; DROP TABLE app_metadata; PRAGMA application_id=0; PRAGMA user_version=1")
        let blockedPath = directory.appendingPathComponent("Backups")
        XCTAssertTrue(FileManager.default.createFile(atPath:blockedPath.path,contents:Data("blocked".utf8)))

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),1)
    }
    func testMarkerFailureRollsBackMigrationBeforeCommit() throws {
        store = nil
        try executeSQL(at:url,sql:"DROP TABLE project_archive_states; DROP TABLE project_details; DROP TABLE project_note_archive_states; DROP TABLE project_note_details; DROP TABLE task_planning_details; DROP TABLE project_stage_controls; DROP TABLE project_notes; DROP TABLE project_stage_details; DROP TABLE task_dependencies; DROP TABLE task_planning; DROP TABLE project_stages; DROP TABLE project_materials; DROP TABLE projects; DROP TABLE task_hierarchy; DROP TABLE app_metadata; PRAGMA application_id=0; PRAGMA user_version=1")
        let marker = directory.appendingPathComponent(".native-v16-initialized",isDirectory:true)
        try FileManager.default.createDirectory(at:marker,withIntermediateDirectories:false)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:true))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),1)
        let backups = try FileManager.default.contentsOfDirectory(
            at:directory.appendingPathComponent("Backups"),includingPropertiesForKeys:nil
        )
        XCTAssertEqual(backups.count,1)
        XCTAssertEqual(try intScalar(at:backups[0],sql:"PRAGMA user_version"),1)
    }
    func testOrphanDraftIsRejectedBeforeMigrationWithoutWrites() throws {
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        DROP TABLE task_dependencies;
        DROP TABLE task_planning;
        DROP TABLE project_stages;
        DROP TABLE project_materials;
        DROP TABLE projects;
        DROP TABLE task_hierarchy;
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        PRAGMA user_version=1;
        INSERT INTO drafts(message_id,task_json,status) VALUES(999,'{}','pending');
        """)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("нарушенные связи"))
        }
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM drafts WHERE message_id=999"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testInvalidOrMissingDatabaseIDsAreBackedUpAndRepaired() throws {
        store = nil
        let corruptValues:[String?] = [nil,"",String(repeating:"a",count:31),String(repeating:"a",count:33),
                                        String(repeating:"g",count:32),String(repeating:"é",count:16)]
        for (index,value) in corruptValues.enumerated() {
            let candidate = directory.appendingPathComponent("invalid-id-\(index).sqlite3")
            var candidateStore:PlannerStore? = try PlannerStore(url:candidate,backupBeforeNative:false)
            candidateStore = nil
            if let value {
                try executeSQL(at:candidate,sql:"UPDATE app_metadata SET value='\(value)' WHERE key='database_id'")
            } else {
                try executeSQL(at:candidate,sql:"DELETE FROM app_metadata WHERE key='database_id'")
            }

            candidateStore = try PlannerStore(url:candidate,backupBeforeNative:false)
            let backupURL = try XCTUnwrap(candidateStore?.initialBackupURL)
            let repaired = try XCTUnwrap(textScalar(at:candidate,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))
            XCTAssertTrue(isHexDatabaseID(repaired),"case \(index)")
            XCTAssertNotEqual(repaired,value,"case \(index)")
            XCTAssertEqual(try textScalar(at:backupURL,sql:"SELECT value FROM app_metadata WHERE key='database_id'"),value)
            candidateStore = nil
        }
    }
    func testDatabaseIDRepairUpdatesMarkerAndDoesNotRepeatBackup() throws {
        store = nil
        try executeSQL(at:url,sql:"UPDATE app_metadata SET value='' WHERE key='database_id'")

        let repaired = try PlannerStore(url:url)
        XCTAssertNotNil(repaired.initialBackupURL)
        let identifier = try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))
        XCTAssertTrue(isHexDatabaseID(identifier))
        let marker = directory.appendingPathComponent(".native-v16-initialized")
        XCTAssertEqual(try Data(contentsOf:marker),Data("AndreyPlanner native marker v16\ndatabase_id=\(identifier)\n".utf8))
        XCTAssertNil(try PlannerStore(url:url).initialBackupURL)
    }
    func testMalformedDraftIndexIsBackedUpThenRepaired() throws {
        store = nil
        try executeSQL(at:url,sql:"""
        DROP INDEX idx_drafts_message_id;
        CREATE UNIQUE INDEX idx_drafts_message_id ON drafts(message_id);
        """)

        let repaired = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(repaired.initialBackupURL)
        let query = "SELECT \"unique\" FROM pragma_index_list('drafts') WHERE name='idx_drafts_message_id'"
        XCTAssertEqual(try intScalar(at:backupURL,sql:query),1)
        XCTAssertEqual(try intScalar(at:url,sql:query),0)
    }
    func testUppercase32HexDatabaseIDIsAcceptedWithoutRepair() throws {
        store = nil
        let uppercase = String(repeating:"A1",count:16)
        try executeSQL(at:url,sql:"UPDATE app_metadata SET value='\(uppercase)' WHERE key='database_id'")
        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertNil(reopened.initialBackupURL)
        XCTAssertEqual(try textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"),uppercase)
    }
    func testExistingEmptySQLiteIsInitialized() throws {
        let empty = directory.appendingPathComponent("empty.sqlite3")
        XCTAssertTrue(FileManager.default.createFile(atPath:empty.path,contents:Data()))
        let recovered = try PlannerStore(url:empty,backupBeforeNative:false)
        let backup = try XCTUnwrap(recovered.initialBackupURL)
        XCTAssertEqual(try permissions(backup),0o600)
        XCTAssertEqual(try intScalar(at:backup,sql:"PRAGMA user_version"),0)
        XCTAssertEqual(try recovered.addTask(input()),1)
        XCTAssertEqual(try recovered.tasks().count,1)
    }
    func testDatabasePopulatedAfterAtomicReservationIsBackedUpBeforeMigration() throws {
        let fixture = directory.appendingPathComponent("race-fixture.sqlite3")
        var fixtureStore:PlannerStore? = try PlannerStore(url:fixture,backupBeforeNative:false)
        var sentinel = input(); sentinel.title = "Данные конкурирующего процесса"
        _ = try fixtureStore?.addTask(sentinel)
        fixtureStore = nil
        try executeSQL(at:fixture,sql:"""
        DROP INDEX idx_drafts_message_id;
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        DROP TABLE task_dependencies;
        DROP TABLE task_planning;
        DROP TABLE project_stages;
        DROP TABLE project_materials;
        DROP TABLE projects;
        DROP TABLE task_hierarchy;
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        PRAGMA user_version=1;
        """)
        let fixtureData = try Data(contentsOf:fixture)
        let candidate = directory.appendingPathComponent("race-target/planner.sqlite3")

        let migrated = try PlannerStore(
            url:candidate,backupBeforeNative:false,
            afterFileReservationForTesting:{ try fixtureData.write(to:candidate) }
        )
        let backup = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backup,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try textScalar(at:backup,sql:"SELECT title FROM tasks LIMIT 1"),sentinel.title)
            XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try migrated.tasks().first?.title,sentinel.title)
    }
    func testDatabasePathReplacementBeforeSQLiteOpenIsRejectedWithoutWrites() throws {
        let replacement = directory.appendingPathComponent("replacement.sqlite3")
        try executeSQL(at:replacement,sql:"CREATE TABLE sentinel(value TEXT); INSERT INTO sentinel VALUES('safe'); PRAGMA user_version=1;")
        let replacementData = try Data(contentsOf:replacement)
        let candidate = directory.appendingPathComponent("replacement-race/planner.sqlite3")

        XCTAssertThrowsError(try PlannerStore(
            url:candidate,backupBeforeNative:false,
            afterFileReservationForTesting:{
                try FileManager.default.removeItem(at:candidate)
                try replacementData.write(to:candidate)
            }
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("заменён"))
        }
        XCTAssertEqual(try tableNames(at:candidate),["sentinel"])
        XCTAssertEqual(try textScalar(at:candidate,sql:"SELECT value FROM sentinel"),"safe")
        XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
    }
    func testPlannerStoreRejectsDatabaseSymlink() throws {
        let link = directory.appendingPathComponent("linked.sqlite3")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:url)

        XCTAssertThrowsError(try PlannerStore(url:link,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("обычный файл"))
        }
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
    }
    func testExactPartialPlannerSchemaIsCompleted() throws {
        let partial = directory.appendingPathComponent("partial.sqlite3")
        try executeSQL(at:partial,sql:"""
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT NOT NULL,
          content TEXT NOT NULL, created_at TEXT NOT NULL
        );
        """)
        let recovered = try PlannerStore(url:partial,backupBeforeNative:false)
        try recovered.addMessage(role:"user",content:"После восстановления")
        _ = try recovered.addTask(input())
        XCTAssertEqual(try recovered.messages().count,1)
        XCTAssertEqual(try recovered.tasks().count,1)
    }
    func testForeignAndMalformedPartialSQLiteAreRejectedWithoutWrites() throws {
        let foreign = directory.appendingPathComponent("foreign.sqlite3")
        try executeSQL(at:foreign,sql:"CREATE TABLE contacts(id INTEGER PRIMARY KEY, name TEXT);")
        XCTAssertThrowsError(try PlannerStore(url:foreign,backupBeforeNative:false))
        XCTAssertEqual(try tableNames(at:foreign),["contacts"])

        let malformed = directory.appendingPathComponent("malformed.sqlite3")
        try executeSQL(at:malformed,sql:"CREATE TABLE tasks(id INTEGER PRIMARY KEY, title TEXT);")
        XCTAssertThrowsError(try PlannerStore(url:malformed,backupBeforeNative:false))
        XCTAssertEqual(try tableNames(at:malformed),["tasks"])
    }
    func testUnexpectedUniqueConstraintIsRejectedWithoutWritesOrBackup() throws {
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE tasks;
        CREATE TABLE tasks (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          title TEXT NOT NULL UNIQUE ON CONFLICT REPLACE,
          project TEXT NOT NULL, result TEXT NOT NULL,
          minutes INTEGER NOT NULL CHECK(minutes BETWEEN 5 AND 480),
          priority INTEGER NOT NULL CHECK(priority BETWEEN 1 AND 3),
          due_date TEXT NOT NULL DEFAULT '',
          status TEXT NOT NULL DEFAULT 'todo' CHECK(status IN ('todo','done','archived')),
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT
        );
        INSERT INTO tasks(title,project,result,minutes,priority,due_date,status,created_at,updated_at)
        VALUES('sentinel','p','r',30,2,'','todo','now','now');
        """)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM tasks WHERE title='sentinel'"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_index_list('tasks')"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testUnexpectedExplicitIndexIsRejectedWithoutWritesOrBackup() throws {
        store = nil
        try executeSQL(at:url,sql:"CREATE INDEX extra_tasks_title ON tasks(title)")

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_index_list('tasks')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),16)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testMissingDraftForeignKeyIsRejectedForEverySupportedVersion() throws {
        for version in [Int64(0),1,2,3,4,5,6,7,8] {
            let candidate = try foreignKeyCase(name:"missing-v\(version)",version:version,foreignKey:nil)
            XCTAssertThrowsError(try PlannerStore(url:candidate,backupBeforeNative:false)) { error in
                XCTAssertTrue(error.localizedDescription.contains("drafts.message_id"))
            }
            XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),version)
            XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM pragma_foreign_key_list('drafts')"),0)
            XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
        }
    }
    func testWrongDraftForeignKeyTargetsAreRejectedForEverySupportedVersion() throws {
        let wrongTargets = [
            "FOREIGN KEY(message_id) REFERENCES messages(created_at)",
            "FOREIGN KEY(message_id) REFERENCES tasks(id)"
        ]
        for version in [Int64(0),1,2,3,4,5,6,7,8] {
            for (target,definition) in wrongTargets.enumerated() {
                let candidate = try foreignKeyCase(name:"wrong-v\(version)-\(target)",version:version,foreignKey:definition)
                XCTAssertThrowsError(try PlannerStore(url:candidate,backupBeforeNative:false)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("drafts.message_id"))
                }
                XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),version)
                XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
            }
        }
    }
    func testOrphanWithoutDeclaredForeignKeyIsRejectedWithoutWritesOrBackup() throws {
        let candidate = try foreignKeyCase(name:"orphan-no-fk",version:1,foreignKey:nil,orphan:true)
        XCTAssertThrowsError(try PlannerStore(url:candidate,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM drafts WHERE message_id=999"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
    }
    func testCorrectFiveTableLegacyForeignKeyMigratesFromV0AndV1() throws {
        let expected = "FOREIGN KEY(message_id) REFERENCES messages(id)"
        for version in [Int64(0),1] {
            let candidate = try foreignKeyCase(name:"valid-legacy-v\(version)",version:version,foreignKey:expected)
            let migrated = try PlannerStore(url:candidate,backupBeforeNative:false)
            XCTAssertNotNil(migrated.initialBackupURL)
            XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),16)
            XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM pragma_foreign_key_list('drafts')"),1)
            XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
        }
    }
    func testNewDatabaseUsesSchemaVersionSixteenWithDiscussionsTeamArchiveActivityAndPlanning() throws {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle,"PRAGMA index_info(idx_drafts_message_id)",-1,&statement,nil),SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement),SQLITE_ROW)
        XCTAssertEqual(String(cString:sqlite3_column_text(statement,2)),"message_id")
        var version:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle,"PRAGMA user_version",-1,&version,nil),SQLITE_OK)
        defer { sqlite3_finalize(version) }
        XCTAssertEqual(sqlite3_step(version),SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(version,0),16)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('task_hierarchy')"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_details')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_archive_states')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_materials')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_stages')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_stage_details')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_stage_controls')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_notes')"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_note_details')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_note_archive_states')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('task_planning')"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('task_planning_details')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('task_dependencies')"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_comments')"),4)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('project_sprints')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('task_sprint_assignments')"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_list('activity_log')"),3)
    }
    func testProjectMaterialForeignKeyAndDenseOrderAreStrictlyValidated() throws {
        let gapURL = directory.appendingPathComponent("material-gap.sqlite3")
        var gapStore:PlannerStore? = try PlannerStore(url:gapURL,backupBeforeNative:false)
        _ = try gapStore!.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(gapStore!.project(named:"Работа")?.id)
        _ = try gapStore!.addProjectMaterials([material(identity:"one"),material(identity:"two")],to:projectID)
        gapStore = nil
        try executeSQL(at:gapURL,sql:"UPDATE project_materials SET position=2 WHERE position=1")
        XCTAssertThrowsError(try PlannerStore(url:gapURL,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("пропуск"))
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:gapURL.deletingLastPathComponent().appendingPathComponent("Backups").path
        ))

        let foreignKeyURL = directory.appendingPathComponent("material-fk.sqlite3")
        _ = try PlannerStore(url:foreignKeyURL,backupBeforeNative:false)
        try executeSQL(at:foreignKeyURL,sql:"""
        DROP TABLE project_materials;
        CREATE TABLE project_materials (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          project_id INTEGER NOT NULL,
          display_name TEXT NOT NULL,
          content_type TEXT NOT NULL DEFAULT '',
          byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
          bookmark_data BLOB NOT NULL CHECK(typeof(bookmark_data) = 'blob' AND length(bookmark_data) BETWEEN 1 AND 4194304),
          last_known_path TEXT NOT NULL,
          file_identity TEXT NOT NULL,
          position INTEGER NOT NULL CHECK(position >= 0),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          UNIQUE(project_id, position),
          UNIQUE(project_id, file_identity)
        );
        """)
        XCTAssertThrowsError(try PlannerStore(url:foreignKeyURL,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("project_materials.project_id"))
        }
    }
    func testNoncanonicalProjectMaterialIsRejectedBeforeBackupOrWrite() throws {
        _ = try store.addTask(input(project:"Работа"))
        let projectID = try XCTUnwrap(store.project(named:"Работа")?.id)
        _ = try store.addProjectMaterials([material(identity:"stable-identity")],to:projectID)

        try executeSQL(
            at:url,
            sql:"UPDATE project_materials SET file_identity=file_identity || char(10)"
        )
        XCTAssertThrowsError(try store.materials(projectID:projectID)) { error in
            XCTAssertTrue(error.localizedDescription.contains("каноническими"))
        }

        store = nil
        let bytesBeforeOpen = try Data(contentsOf:url)
        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("повреждённые данные"))
        }
        XCTAssertEqual(try Data(contentsOf:url),bytesBeforeOpen)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent(".native-v16-initialized").path))
    }
    func testCycleInHierarchyIsRejectedBeforeAnyBackupOrWrite() throws {
        let first = try store.addTask(input())
        let second = try store.addTask(input())
        store = nil
        try executeSQL(at:url,sql:"""
        INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(\(first),\(second),0);
        INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(\(second),\(first),0);
        """)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("цикл"))
        }
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM task_hierarchy"),2)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testNestedAndCrossProjectHierarchyAreRejectedOnOpen() throws {
        let nestedURL = directory.appendingPathComponent("nested.sqlite3")
        var nested:PlannerStore? = try PlannerStore(url:nestedURL,backupBeforeNative:false)
        let root = try nested!.addTask(input())
        let child = try nested!.addTask(input())
        let grandchild = try nested!.addTask(input())
        nested = nil
        try executeSQL(at:nestedURL,sql:"""
        INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(\(child),\(root),0);
        INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(\(grandchild),\(child),0);
        """)
        XCTAssertThrowsError(try PlannerStore(url:nestedURL,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("глубже одного уровня"))
        }

        let crossURL = directory.appendingPathComponent("cross-project.sqlite3")
        var cross:PlannerStore? = try PlannerStore(url:crossURL,backupBeforeNative:false)
        let first = try cross!.addTask(input(project:"A"))
        let second = try cross!.addTask(input(project:"B"))
        cross = nil
        try executeSQL(at:crossURL,sql:"INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(\(second),\(first),0)")
        XCTAssertThrowsError(try PlannerStore(url:crossURL,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("разных проектах"))
        }
    }
    func testHierarchyOverlapDependencyIsBackedUpAndRepairedOnOpen() throws {
        let parent = try store.addTask(input(project:"A"))
        let child = try store.addSubtask(input(project:"A"),to:parent)
        let peerPredecessor = try store.addTask(input(project:"A"))
        let peer = try store.addTask(input(project:"A"))
        _ = try store.addTaskDependency(taskID:peer,predecessorID:peerPredecessor)
        store = nil
        try executeSQL(at:url,sql:"""
        INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at)
        VALUES(\(child),\(parent),'now')
        """)

        let repaired = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(repaired.initialBackupURL)
        XCTAssertEqual(try permissions(backupURL),0o600)
        XCTAssertEqual(try intScalar(
            at:backupURL,
            sql:"SELECT count(*) FROM task_dependencies WHERE task_id=\(child) AND predecessor_task_id=\(parent)"
        ),1)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"SELECT count(*) FROM task_dependencies"),2)

        XCTAssertEqual(try intScalar(
            at:url,
            sql:"SELECT count(*) FROM task_dependencies WHERE task_id=\(child) AND predecessor_task_id=\(parent)"
        ),0)
        XCTAssertEqual(try repaired.dependencies(taskID:peer).map(\.predecessor_task_id),
                       [peerPredecessor])
        XCTAssertEqual(Set(try repaired.tasks(includeArchived:true).map(\.id)),
                       Set([parent,child,peerPredecessor,peer]))
        XCTAssertEqual(Set(try repaired.rootTasks(includeArchived:true).map(\.id)),
                       Set([parent,peerPredecessor,peer]))
        XCTAssertEqual(try repaired.subtasks(of:parent,includeArchived:true).map(\.id),[child])
        XCTAssertEqual(try intScalar(
            at:url,
            sql:"SELECT count(*) FROM task_hierarchy WHERE child_task_id=\(child) AND parent_task_id=\(parent)"
        ),1)

        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertNil(reopened.initialBackupURL)
        XCTAssertEqual(try reopened.dependencies(taskID:peer).map(\.predecessor_task_id),
                       [peerPredecessor])
    }
    func testReverseHierarchyOverlapDependencyIsBackedUpAndRepairedOnOpen() throws {
        let candidate = directory.appendingPathComponent("reverse-hierarchy-dependency.sqlite3")
        var fixture:PlannerStore? = try PlannerStore(url:candidate,backupBeforeNative:false)
        let parent = try fixture!.addTask(input(project:"A"))
        let child = try fixture!.addSubtask(input(project:"A"),to:parent)
        fixture = nil
        try executeSQL(at:candidate,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE project_note_details;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at)
        VALUES(\(parent),\(child),'now');
        PRAGMA user_version=5;
        """)

        let repaired = try PlannerStore(url:candidate,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(repaired.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),5)
        XCTAssertEqual(try intScalar(
            at:backupURL,
            sql:"SELECT count(*) FROM task_dependencies WHERE task_id=\(parent) AND predecessor_task_id=\(child)"
        ),1)
        XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM task_dependencies"),0)
        XCTAssertEqual(Set(try repaired.tasks(includeArchived:true).map(\.id)),Set([parent,child]))
        XCTAssertEqual(try repaired.rootTasks(includeArchived:true).map(\.id),[parent])
        XCTAssertEqual(try repaired.subtasks(of:parent,includeArchived:true).map(\.id),[child])
        XCTAssertNil(try PlannerStore(url:candidate,backupBeforeNative:false).initialBackupURL)
    }
    func testCorruptV7PlanningIsRejectedBeforeBackupOrWrite() throws {
        let gapURL = directory.appendingPathComponent("stage-gap.sqlite3")
        var gapStore:PlannerStore? = try PlannerStore(url:gapURL,backupBeforeNative:false)
        _ = try gapStore!.addTask(input(project:"A"))
        let gapProjectID = try XCTUnwrap(gapStore!.project(named:"A")?.id)
        _ = try gapStore!.addProjectStage(name:"Один",to:gapProjectID)
        _ = try gapStore!.addProjectStage(name:"Два",to:gapProjectID)
        gapStore = nil
        try executeSQL(at:gapURL,sql:"UPDATE project_stages SET position=3 WHERE position=1")
        let bytesBeforeGapOpen = try Data(contentsOf:gapURL)
        XCTAssertThrowsError(try PlannerStore(url:gapURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Порядок этапов"))
        }
        XCTAssertEqual(try Data(contentsOf:gapURL),bytesBeforeGapOpen)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))

        let crossURL = directory.appendingPathComponent("cross-dependency.sqlite3")
        var crossStore:PlannerStore? = try PlannerStore(url:crossURL,backupBeforeNative:false)
        let a = try crossStore!.addTask(input(project:"A"))
        let b = try crossStore!.addTask(input(project:"B"))
        crossStore = nil
        try executeSQL(at:crossURL,sql:"""
        INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at)
        VALUES(\(a),\(b),'now')
        """)
        XCTAssertThrowsError(try PlannerStore(url:crossURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("разных проектах"))
        }
        XCTAssertEqual(try intScalar(at:crossURL,sql:"SELECT count(*) FROM task_dependencies"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))

        let cycleURL = directory.appendingPathComponent("dependency-cycle.sqlite3")
        var cycleStore:PlannerStore? = try PlannerStore(url:cycleURL,backupBeforeNative:false)
        let first = try cycleStore!.addTask(input(project:"A"))
        let second = try cycleStore!.addTask(input(project:"A"))
        cycleStore = nil
        try executeSQL(at:cycleURL,sql:"""
        INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at)
        VALUES(\(first),\(second),'now'),(\(second),\(first),'now')
        """)
        XCTAssertThrowsError(try PlannerStore(url:cycleURL,backupBeforeNative:true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("цикл"))
        }
        XCTAssertEqual(try intScalar(at:cycleURL,sql:"SELECT count(*) FROM task_dependencies"),2)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testAutomaticBackupsRespectIntervalAndRotateOnlyManagedFiles() throws {
        var task = input(project:"Резервирование")
        task.title = "Данные для копии"
        _ = try store.addTask(task)
        let backups = directory.appendingPathComponent("Automatic",isDirectory:true)
        let firstDate = Date(timeIntervalSince1970:2_000_000_000)
        let policy = AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:2)

        let firstURL:URL
        switch try store.createAutomaticBackupIfNeeded(in:backups,policy:policy,now:firstDate) {
        case .created(let url,let removed):
            firstURL = url
            XCTAssertTrue(removed.isEmpty)
        case .skipped:
            return XCTFail("Первая автоматическая копия не должна пропускаться.")
        }
        XCTAssertEqual(try permissions(firstURL),0o600)
        XCTAssertEqual(try PlannerStore.inspectSQLiteRestore(at:firstURL).summary.tasks,1)

        switch try store.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:firstDate.addingTimeInterval(900)
        ) {
        case .created:
            XCTFail("Копия внутри минимального интервала не должна создаваться.")
        case .skipped(let latest):
            XCTAssertEqual(latest?.lastPathComponent,firstURL.lastPathComponent)
        }

        let unrelated = backups.appendingPathComponent("manual.sqlite3")
        try Data("не управляется ротацией".utf8).write(to:unrelated)
        _ = try store.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:firstDate.addingTimeInterval(3_600)
        )
        let last:AutomaticBackupResult = try store.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:firstDate.addingTimeInterval(7_200)
        )
        guard case .created(_,let removed) = last else {
            return XCTFail("Третья плановая копия должна быть создана.")
        }
        XCTAssertEqual(removed.map(\.lastPathComponent),[firstURL.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath:firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:unrelated.path))
        let managed = try FileManager.default.contentsOfDirectory(
            at:backups,includingPropertiesForKeys:nil
        ).filter { $0.lastPathComponent.hasPrefix("automatic-") }
        XCTAssertEqual(managed.count,2)
    }
    func testAutomaticBackupAppliesReducedRetentionWhenFreshSnapshotSkipsCreation() throws {
        _ = try store.addTask(input(project:"Retention"))
        let backups = directory.appendingPathComponent("ReducedRetentionAutomatic",isDirectory:true)
        let firstDate = Date(timeIntervalSince1970:2_000_000_000)
        let initialPolicy = AutomaticBackupPolicy(minimumInterval:0,maximumCount:3)

        var created:[URL] = []
        for offset in [0.0,60.0,120.0] {
            guard case .created(let url,_) = try store.createAutomaticBackupIfNeeded(
                in:backups,policy:initialPolicy,now:firstDate.addingTimeInterval(offset)
            ) else {
                return XCTFail("Копия с нулевым интервалом должна создаваться.")
            }
            created.append(url)
        }
        XCTAssertEqual(created.count,3)
        let unrelated = backups.appendingPathComponent("manual-retained.sqlite3")
        try Data("not managed by automatic retention".utf8).write(to:unrelated)

        let reducedPolicy = AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:2)
        guard case .skipped(let latest) = try store.createAutomaticBackupIfNeeded(
            in:backups,policy:reducedPolicy,now:firstDate.addingTimeInterval(180)
        ) else {
            return XCTFail("Свежая копия должна подавлять создание дубликата.")
        }
        XCTAssertEqual(latest?.lastPathComponent,created[2].lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath:created[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:created[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:created[2].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:unrelated.path))
        let managed = try FileManager.default.contentsOfDirectory(
            at:backups,includingPropertiesForKeys:nil
        ).filter { $0.lastPathComponent.hasPrefix("automatic-") }
        XCTAssertEqual(managed.count,2,"Retention must apply even when no new snapshot is created.")
    }
    func testAutomaticBackupRetentionNeverDeletesValidatedSkippedSnapshot() throws {
        _ = try store.addTask(input(project:"Protected retention"))
        let backups = directory.appendingPathComponent("ProtectedRetentionAutomatic",isDirectory:true)
        let now = Date(timeIntervalSince1970:2_000_000_000)

        guard case .created(let current,_) = try store.createAutomaticBackupIfNeeded(
            in:backups,
            policy:AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:2),
            now:now
        ) else {
            return XCTFail("Первая копия текущей базы должна быть создана.")
        }
        let future = backups.appendingPathComponent(
            "automatic-20990101T000000000Z-\(UUID().uuidString).sqlite3"
        )
        try store.backup(to:future)

        guard case .skipped(let latest) = try store.createAutomaticBackupIfNeeded(
            in:backups,
            policy:AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:1),
            now:now.addingTimeInterval(60)
        ) else {
            return XCTFail("Проверенная свежая копия должна подавлять создание дубликата.")
        }
        XCTAssertEqual(latest?.lastPathComponent,current.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath:current.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:future.path))
        XCTAssertEqual(try PlannerStore.inspectSQLiteRestore(at:current).summary.tasks,1)
    }
    func testAutomaticBackupDoesNotTrustCorruptOrFutureDatedManagedFiles() throws {
        var task = input(project:"Проверка копий")
        task.title = "Данные для надёжной копии"
        _ = try store.addTask(task)
        let policy = AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:3)
        let now = Date(timeIntervalSince1970:2_000_000_000)

        let corruptDirectory = directory.appendingPathComponent("CorruptAutomatic",isDirectory:true)
        let first:URL
        switch try store.createAutomaticBackupIfNeeded(
            in:corruptDirectory,policy:policy,now:now
        ) {
        case .created(let url,_): first = url
        case .skipped: return XCTFail("Первая копия должна быть создана.")
        }
        try Data("повреждено".utf8).write(to:first)
        guard case .created(let replacement,_) = try store.createAutomaticBackupIfNeeded(
            in:corruptDirectory,policy:policy,now:now.addingTimeInterval(60)
        ) else {
            return XCTFail("Повреждённая копия не должна подавлять новую.")
        }
        XCTAssertNotEqual(replacement,first)
        XCTAssertEqual(try PlannerStore.inspectSQLiteRestore(at:replacement).summary.tasks,1)

        let futureDirectory = directory.appendingPathComponent("FutureAutomatic",isDirectory:true)
        try FileManager.default.createDirectory(
            at:futureDirectory,withIntermediateDirectories:true,
            attributes:[.posixPermissions:0o700]
        )
        let future = futureDirectory.appendingPathComponent(
            "automatic-20990101T000000000Z-\(UUID().uuidString).sqlite3"
        )
        try store.backup(to:future)
        guard case .created(let current,_) = try store.createAutomaticBackupIfNeeded(
            in:futureDirectory,policy:policy,now:now
        ) else {
            return XCTFail("Будущая дата после отката часов не должна подавлять новую копию.")
        }
        XCTAssertNotEqual(current,future)
    }
    func testFreshAutomaticBackupFromDifferentDatabaseDoesNotSuppressCurrentStore() throws {
        _ = try store.addTask(input(project:"Текущая база"))
        let otherURL = directory.appendingPathComponent("other-automatic-source.sqlite3")
        let other = try PlannerStore(url:otherURL,backupBeforeNative:false)
        _ = try other.addTask(input(project:"Другая база"))
        let backups = directory.appendingPathComponent("DatabaseGenerationAutomatic",isDirectory:true)
        let now = Date(timeIntervalSince1970:2_000_000_000)
        let policy = AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:3)

        guard case .created(let foreign,_) = try other.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:now
        ) else {
            return XCTFail("Первая копия другой базы должна быть создана.")
        }
        guard case .created(let current,_) = try store.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:now.addingTimeInterval(60)
        ) else {
            return XCTFail("Свежая копия другой базы не должна подавлять копию текущей базы.")
        }
        XCTAssertNotEqual(current,foreign)
        XCTAssertNotEqual(
            try PlannerStore.inspectSQLiteRestore(at:current).summary.databaseID,
            try PlannerStore.inspectSQLiteRestore(at:foreign).summary.databaseID
        )
    }
    func testFreshAutomaticBackupFromCurrentDatabaseStillSuppressesDuplicate() throws {
        _ = try store.addTask(input(project:"Текущая база"))
        let backups = directory.appendingPathComponent("SameGenerationAutomatic",isDirectory:true)
        let now = Date(timeIntervalSince1970:2_000_000_000)
        let policy = AutomaticBackupPolicy(minimumInterval:3_600,maximumCount:3)

        guard case .created(let first,_) = try store.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:now
        ) else {
            return XCTFail("Первая копия текущей базы должна быть создана.")
        }
        guard case .skipped(let latest) = try store.createAutomaticBackupIfNeeded(
            in:backups,policy:policy,now:now.addingTimeInterval(60)
        ) else {
            return XCTFail("Свежая копия текущей базы должна подавлять дубликат.")
        }
        XCTAssertEqual(latest?.lastPathComponent,first.lastPathComponent)
    }
    func testSQLiteRestoreHoldsWriterExclusionThroughBackupAndReplacement() throws {
        var old = input(project:"Рабочая база")
        old.title = "Исходная задача"
        _ = try store.addTask(old)

        let sourceURL = directory.appendingPathComponent("exclusive-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var fresh = input(project:"Кандидат")
        fresh.title = "Новая задача"
        _ = try source.addTask(fresh)
        let snapshot = directory.appendingPathComponent("exclusive-source-backup.sqlite3")
        try source.backup(to:snapshot)

        let contender = SQLiteCheckpointBox()
        XCTAssertEqual(
            sqlite3_open_v2(
                url.path,&contender.handle,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil
            ),
            SQLITE_OK
        )
        let contenderHandle = try XCTUnwrap(contender.handle)
        defer { sqlite3_exec(contenderHandle,"ROLLBACK",nil,nil,nil); sqlite3_close(contenderHandle) }
        sqlite3_busy_timeout(contenderHandle,0)
        store.recoveryCheckpointForTesting = { point in
            guard point == "restore.afterEmergencyBackup" else { return }
            guard let handle = contender.handle else { return }
            contender.result = sqlite3_exec(handle,"BEGIN IMMEDIATE",nil,nil,nil)
            if contender.result == SQLITE_OK {
                sqlite3_exec(handle,"ROLLBACK",nil,nil,nil)
            }
        }
        defer { store.recoveryCheckpointForTesting = nil }

        _ = try store.restoreSQLite(
            from:snapshot,
            emergencyDirectory:directory.appendingPathComponent("ExclusiveRecovery",isDirectory:true)
        )
        XCTAssertTrue(
            contender.result == SQLITE_BUSY || contender.result == SQLITE_LOCKED,
            "Другой SQLite writer не должен войти между аварийной копией и заменой."
        )
        XCTAssertEqual(sqlite3_exec(contenderHandle,"BEGIN IMMEDIATE",nil,nil,nil),SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(contenderHandle,"ROLLBACK",nil,nil,nil),SQLITE_OK)
        XCTAssertEqual(try store.tasks().map(\.title),["Новая задача"])
    }
    func testSQLiteRestoreFingerprintRejectsSameSizeMutationAfterPreview() throws {
        var old = input(project:"Рабочая база")
        old.title = "Оставить исходную задачу"
        _ = try store.addTask(old)

        func snapshot(named name:String,title:String) throws -> URL {
            let sourceURL = directory.appendingPathComponent("\(name)-source.sqlite3")
            let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
            var task = input(project:"Кандидат")
            task.title = title
            _ = try source.addTask(task)
            let result = directory.appendingPathComponent("\(name)-snapshot.sqlite3")
            try source.backup(to:result)
            return result
        }
        let selected = try snapshot(named:"selected",title:"Версия один")
        let replacement = try snapshot(named:"replacement",title:"Версия дваа")
        let replacementBytes = try Data(contentsOf:replacement)
        XCTAssertEqual(try Data(contentsOf:selected).count,replacementBytes.count)
        let preview = try PlannerStore.inspectSQLiteRestore(at:selected)
        XCTAssertEqual(preview.sourceByteCount,Int64(replacementBytes.count))
        XCTAssertEqual(preview.sourceSHA256.count,64)

        store.recoveryCheckpointForTesting = { point in
            guard point == "candidate.afterSidecarPreflight" else { return }
            let file = try FileHandle(forWritingTo:selected)
            try file.truncate(atOffset:0)
            try file.write(contentsOf:replacementBytes)
            try file.synchronize()
            try file.close()
        }
        defer { store.recoveryCheckpointForTesting = nil }
        XCTAssertThrowsError(try store.restoreSQLite(
            from:selected,
            emergencyDirectory:directory.appendingPathComponent("FingerprintRecovery",isDirectory:true),
            expectedByteCount:preview.sourceByteCount,
            expectedSHA256:preview.sourceSHA256
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("предварительной проверки"))
        }
        XCTAssertEqual(try store.tasks().map(\.title),["Оставить исходную задачу"])
    }
    func testSQLiteRestoreRejectsWALAppearingAfterCandidatePreflight() throws {
        var old = input(project:"Рабочая база")
        old.title = "Не менять"
        _ = try store.addTask(old)

        let sourceURL = directory.appendingPathComponent("wal-race-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        let sourceTaskID = try source.addTask(input(project:"Кандидат"))
        let snapshot = directory.appendingPathComponent("wal-race-snapshot.sqlite3")
        try source.backup(to:snapshot)

        let writer = SQLiteCheckpointBox()
        store.recoveryCheckpointForTesting = { point in
            guard point == "candidate.afterSidecarPreflight" else { return }
            guard sqlite3_open_v2(
                snapshot.path,&writer.handle,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil
            ) == SQLITE_OK,let handle = writer.handle else {
                throw PlannerError.storage("Не удалось открыть тестовый WAL writer.")
            }
            let sql = """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            BEGIN IMMEDIATE;
            UPDATE tasks SET title='Незаписанный кандидат' WHERE id=\(sourceTaskID);
            """
            guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
                throw PlannerError.storage("Не удалось создать тестовый WAL.")
            }
        }
        defer {
            store.recoveryCheckpointForTesting = nil
            if let handle = writer.handle {
                sqlite3_exec(handle,"ROLLBACK",nil,nil,nil)
                sqlite3_close(handle)
            }
        }
        XCTAssertThrowsError(try store.restoreSQLite(
            from:snapshot,
            emergencyDirectory:directory.appendingPathComponent("WALRaceRecovery",isDirectory:true)
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("появился WAL или журнал"))
        }
        XCTAssertEqual(try store.tasks().map(\.title),["Не менять"])
    }
    func testSQLiteRestoreReplacesLiveStoreAndKeepsValidatedEmergencyBackup() throws {
        var old = input(project:"До восстановления")
        old.title = "Исходная задача"
        _ = try store.addTask(old)

        let sourceURL = directory.appendingPathComponent("source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var fresh = input(project:"После восстановления")
        fresh.title = "Задача из копии"
        _ = try source.addTask(fresh)
        let snapshot = directory.appendingPathComponent("source-backup.sqlite3")
        try source.backup(to:snapshot)

        let preview = try PlannerStore.inspectSQLiteRestore(at:snapshot)
        XCTAssertEqual(preview.sourceVersion,16)
        XCTAssertFalse(preview.requiresMigration)
        XCTAssertEqual(preview.summary.tasks,1)

        let recovery = directory.appendingPathComponent("Recovery",isDirectory:true)
        let result = try store.restoreSQLite(from:snapshot,emergencyDirectory:recovery)
        XCTAssertEqual(result.restored,preview.summary)
        XCTAssertEqual(try store.tasks().map(\.title),["Задача из копии"])
        XCTAssertEqual(try permissions(result.emergencyBackupURL),0o600)
        let emergency = try PlannerStore(url:result.emergencyBackupURL,backupBeforeNative:false)
        XCTAssertEqual(try emergency.tasks().map(\.title),["Исходная задача"])
    }
    func testSQLiteRestoreInspectsAndMigratesV5CandidateWithoutMutatingSource() throws {
        var current = input(project:"Текущая база")
        current.title = "Задача до восстановления"
        _ = try store.addTask(current)

        let sourceURL = directory.appendingPathComponent("restore-v5-source.sqlite3")
        var legacyStore:PlannerStore? = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var legacyTask = input(project:"Проект из v5")
        legacyTask.title = "Задача из v5"
        let legacyTaskID = try XCTUnwrap(legacyStore?.addTask(legacyTask))
        let legacyProjectID = try XCTUnwrap(legacyStore?.project(named:"Проект из v5")?.id)
        let legacyStage = try XCTUnwrap(legacyStore?.addProjectStage(name:"Реализация",to:legacyProjectID))
        _ = try legacyStore?.setTaskStage(taskID:legacyTaskID,stageID:legacyStage.id)
        legacyStore = nil
        try executeSQL(at:sourceURL,sql:"""
        DROP TABLE project_archive_states;
        DROP TABLE project_details;
        DROP TABLE project_note_archive_states;
        DROP TABLE task_planning_details;
        DROP TABLE project_stage_controls;
        DROP TABLE project_note_details;
        DROP TABLE project_notes;
        DROP TABLE project_stage_details;
        PRAGMA user_version=5;
        """)
        let sourceBytes = try Data(contentsOf:sourceURL)

        let preview = try PlannerStore.inspectSQLiteRestore(at:sourceURL)
        XCTAssertEqual(preview.sourceVersion,5)
        XCTAssertEqual(preview.finalVersion,16)
        XCTAssertTrue(preview.requiresMigration)
        XCTAssertEqual(preview.summary.tasks,1)
        XCTAssertEqual(preview.summary.projects,1)
        XCTAssertEqual(try Data(contentsOf:sourceURL),sourceBytes,
                       "Предварительная проверка не должна мигрировать выбранный оригинал.")

        let result = try store.restoreSQLite(
            from:sourceURL,
            emergencyDirectory:directory.appendingPathComponent("V5Recovery",isDirectory:true),
            expectedByteCount:preview.sourceByteCount,
            expectedSHA256:preview.sourceSHA256
        )

        XCTAssertEqual(result.restored.sqliteVersion,16)
        XCTAssertEqual(try store.tasks().map(\.title),["Задача из v5"])
        XCTAssertEqual(try store.projects().map(\.name),["Проект из v5"])
        XCTAssertEqual(try store.projectStages(projectID:legacyProjectID).map(\.name),["Реализация"])
        XCTAssertEqual(try store.taskPlanning(taskID:legacyTaskID).stage_id,legacyStage.id)
        let emergency = try PlannerStore(url:result.emergencyBackupURL,backupBeforeNative:false)
        XCTAssertEqual(try emergency.tasks().map(\.title),["Задача до восстановления"])
        XCTAssertEqual(try Data(contentsOf:sourceURL),sourceBytes,
                       "Восстановление должно читать v5 только через изолированную копию.")
    }
    func testSQLiteRestoreCanReplacePhysicallyValidStoreWithCorruptDayPlan() throws {
        var old = input(project:"Повреждённый проект")
        old.title = "Исходная задача"
        _ = try store.addTask(old)
        _ = try store.savePlan(settings())
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='not-json'")

        let sourceURL = directory.appendingPathComponent("repair-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Исправный проект")
        replacement.title = "Задача из исправной копии"
        _ = try source.addTask(replacement)
        let snapshot = directory.appendingPathComponent("repair-source-backup.sqlite3")
        try source.backup(to:snapshot)

        let result = try store.restoreSQLite(
            from:snapshot,
            emergencyDirectory:directory.appendingPathComponent("CorruptPlanRecovery",isDirectory:true)
        )
        XCTAssertEqual(try store.tasks().map(\.title),["Задача из исправной копии"])
        XCTAssertEqual(try textScalar(at:result.emergencyBackupURL,sql:"PRAGMA integrity_check"),"ok")
        XCTAssertThrowsError(try PlannerStore.inspectSQLiteRestore(at:result.emergencyBackupURL)) { error in
            XCTAssertTrue(error.localizedDescription.contains("план дня"))
        }
    }
    func testSQLiteRestoreRollsBackAfterDeterministicPostReplaceFailure() throws {
        var old = input(project:"Рабочая база")
        old.title = "Оставить меня"
        _ = try store.addTask(old)
        let sourceURL = directory.appendingPathComponent("rollback-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Кандидат")
        replacement.title = "Не должен остаться"
        _ = try source.addTask(replacement)
        let snapshot = directory.appendingPathComponent("rollback-source-backup.sqlite3")
        try source.backup(to:snapshot)
        store.recoveryCheckpointForTesting = { point in
            if point == "restore.afterReplace" { throw PlannerError.storage("Тестовый сбой после замены") }
        }

        XCTAssertThrowsError(try store.restoreSQLite(
            from:snapshot,emergencyDirectory:directory.appendingPathComponent("Rollback",isDirectory:true)
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("исходная база возвращена"))
        }
        store.recoveryCheckpointForTesting = nil
        XCTAssertEqual(try store.tasks().map(\.title),["Оставить меня"])
    }
    func testSQLiteRestoreRollsBackToSemanticallyCorruptEmergencySnapshot() throws {
        var old = input(project:"Повреждённая рабочая база")
        old.title = "Вернуть исходную задачу"
        _ = try store.addTask(old)
        _ = try store.savePlan(settings())
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='not-json'")

        let sourceURL = directory.appendingPathComponent("corrupt-rollback-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Кандидат")
        replacement.title = "Не должна остаться"
        _ = try source.addTask(replacement)
        let snapshot = directory.appendingPathComponent("corrupt-rollback-source-backup.sqlite3")
        try source.backup(to:snapshot)
        store.recoveryCheckpointForTesting = { point in
            if point == "restore.afterReplace" { throw PlannerError.storage("Тестовый сбой после замены") }
        }

        XCTAssertThrowsError(try store.restoreSQLite(
            from:snapshot,
            emergencyDirectory:directory.appendingPathComponent("CorruptRollback",isDirectory:true)
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("исходная база возвращена"))
        }
        store.recoveryCheckpointForTesting = nil
        XCTAssertEqual(try store.tasks().map(\.title),["Вернуть исходную задачу"])
        XCTAssertEqual(try textScalar(at:url,sql:"SELECT plan_json FROM plans LIMIT 1"),"not-json")
        XCTAssertEqual(try textScalar(at:url,sql:"PRAGMA integrity_check"),"ok")
    }
    func testStaticSQLiteRestoreRawFallbackNeverRemovesSidecars() throws {
        let sourceURL = directory.appendingPathComponent("static-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Восстановленный проект")
        replacement.title = "Восстановленная задача"
        _ = try source.addTask(replacement)
        let snapshot = directory.appendingPathComponent("static-source-backup.sqlite3")
        try source.backup(to:snapshot)

        store = nil
        let brokenMain = Data("это не SQLite".utf8)
        let staleWAL = Data("старый WAL".utf8)
        try brokenMain.write(to:url)
        let walURL = URL(fileURLWithPath:url.path+"-wal")
        try staleWAL.write(to:walURL)
        let recovery = directory.appendingPathComponent("StaticRecovery",isDirectory:true)

        XCTAssertThrowsError(try PlannerStore.restoreSQLite(
            at:url,from:snapshot,emergencyDirectory:recovery
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("WAL или журнал"))
        }
        XCTAssertEqual(try Data(contentsOf:url),brokenMain)
        XCTAssertEqual(try Data(contentsOf:walURL),staleWAL)

        for suffix in ["-wal","-shm","-journal"] {
            let sidecar = URL(fileURLWithPath:url.path+suffix)
            if FileManager.default.fileExists(atPath:sidecar.path) {
                try FileManager.default.removeItem(at:sidecar)
            }
        }
        let result = try PlannerStore.restoreSQLite(at:url,from:snapshot,emergencyDirectory:recovery)
        XCTAssertEqual(try Data(contentsOf:result.emergencyBackupURL),brokenMain)
        XCTAssertFalse(FileManager.default.fileExists(atPath:walURL.path))
        store = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try store.tasks().map(\.title),["Восстановленная задача"])
    }
    func testStaticSQLiteRestoreStopsWithoutMutationForActiveWALWriter() throws {
        var original = input(project:"Рабочий проект")
        original.title = "Исходная задача"
        _ = try store.addTask(original)
        let taskID = try XCTUnwrap(store.tasks().first?.id)

        let sourceURL = directory.appendingPathComponent("wal-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Новая копия")
        replacement.title = "Не должна примениться"
        _ = try source.addTask(replacement)
        let snapshot = directory.appendingPathComponent("wal-source-backup.sqlite3")
        try source.backup(to:snapshot)

        store = nil
        var writer:OpaquePointer?
        guard sqlite3_open_v2(
            url.path,&writer,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil
        ) == SQLITE_OK,let writer else {
            return XCTFail("Не удалось открыть тестовый WAL writer.")
        }
        var writerIsOpen = true
        defer { if writerIsOpen { sqlite3_exec(writer,"ROLLBACK",nil,nil,nil); sqlite3_close(writer) } }
        sqlite3_busy_timeout(writer,1_000)
        let setupSQL = """
        PRAGMA journal_mode=WAL;
        PRAGMA wal_autocheckpoint=0;
        UPDATE tasks SET title='Зафиксированная WAL-задача' WHERE id=\(taskID);
        BEGIN IMMEDIATE;
        UPDATE tasks SET title='Незафиксированная задача' WHERE id=\(taskID);
        """
        guard sqlite3_exec(writer,setupSQL,nil,nil,nil) == SQLITE_OK else {
            return XCTFail("Не удалось подготовить WAL writer: \(String(cString:sqlite3_errmsg(writer)))")
        }
        let walURL = URL(fileURLWithPath:url.path+"-wal")
        XCTAssertTrue(FileManager.default.fileExists(atPath:walURL.path))
        let committedBefore = try textScalar(at:url,sql:"SELECT title FROM tasks WHERE id=\(taskID)")

        XCTAssertThrowsError(try PlannerStore.restoreSQLite(
            at:url,from:snapshot,
            emergencyDirectory:directory.appendingPathComponent("ActiveWALRecovery",isDirectory:true)
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("Другой процесс сейчас записывает SQLite"))
        }
        XCTAssertEqual(try textScalar(at:url,sql:"SELECT title FROM tasks WHERE id=\(taskID)"),committedBefore)
        XCTAssertEqual(committedBefore,"Зафиксированная WAL-задача")

        XCTAssertEqual(sqlite3_exec(writer,"ROLLBACK",nil,nil,nil),SQLITE_OK)
        XCTAssertEqual(sqlite3_close(writer),SQLITE_OK)
        writerIsOpen = false
        store = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try store.tasks().map(\.title),["Зафиксированная WAL-задача"])
    }
    func testStaticSQLiteRestoreUsesOnlineBackupForCommittedWAL() throws {
        var original = input(project:"WAL проект")
        original.title = "Исходная задача"
        _ = try store.addTask(original)
        let taskID = try XCTUnwrap(store.tasks().first?.id)

        let sourceURL = directory.appendingPathComponent("committed-wal-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Восстановленный проект")
        replacement.title = "Задача из копии"
        _ = try source.addTask(replacement)
        let snapshot = directory.appendingPathComponent("committed-wal-source-backup.sqlite3")
        try source.backup(to:snapshot)

        store = nil
        var writer:OpaquePointer?
        guard sqlite3_open_v2(
            url.path,&writer,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil
        ) == SQLITE_OK,let writer else {
            return XCTFail("Не удалось открыть тестовую WAL connection.")
        }
        var writerIsOpen = true
        defer { if writerIsOpen { sqlite3_close(writer) } }
        let setupSQL = """
        PRAGMA journal_mode=WAL;
        PRAGMA wal_autocheckpoint=0;
        UPDATE tasks SET title='Зафиксированная задача из WAL' WHERE id=\(taskID);
        """
        guard sqlite3_exec(writer,setupSQL,nil,nil,nil) == SQLITE_OK else {
            return XCTFail("Не удалось подготовить WAL: \(String(cString:sqlite3_errmsg(writer)))")
        }
        var persistWAL:Int32 = 1
        XCTAssertEqual(
            sqlite3_file_control(writer,"main",SQLITE_FCNTL_PERSIST_WAL,&persistWAL),
            SQLITE_OK
        )
        XCTAssertEqual(sqlite3_close(writer),SQLITE_OK)
        writerIsOpen = false
        XCTAssertTrue(FileManager.default.fileExists(atPath:url.path+"-wal"))

        let result = try PlannerStore.restoreSQLite(
            at:url,from:snapshot,
            emergencyDirectory:directory.appendingPathComponent("CommittedWALRecovery",isDirectory:true)
        )
        let emergency = try PlannerStore(url:result.emergencyBackupURL,backupBeforeNative:false)
        XCTAssertEqual(try emergency.tasks().map(\.title),["Зафиксированная задача из WAL"])
        store = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try store.tasks().map(\.title),["Задача из копии"])
    }
    func testSQLiteRestoreRejectsHardLinkedSource() throws {
        let snapshot = directory.appendingPathComponent("linked-source.sqlite3")
        try store.backup(to:snapshot)
        let alias = directory.appendingPathComponent("linked-alias.sqlite3")
        try FileManager.default.linkItem(at:snapshot,to:alias)
        XCTAssertThrowsError(try PlannerStore.inspectSQLiteRestore(at:alias)) { error in
            XCTAssertTrue(error.localizedDescription.contains("жёсткие ссылки"))
        }
    }
    func testJSONV14PreviewAndReplaceOmitPrivateMaterialLinks() throws {
        var old = input(project:"Старый проект")
        old.title = "Старая задача"
        _ = try store.addTask(old)

        let sourceURL = directory.appendingPathComponent("json-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var fresh = input(project:"Импортированный проект")
        fresh.title = "Импортированная задача"
        _ = try source.addTask(fresh)
        let projectID = try XCTUnwrap(source.project(named:"Импортированный проект")?.id)
        _ = try source.addProjectMaterials([material()],to:projectID)
        let note = try source.addProjectNote(
            input:ProjectNoteInput(title:"Черновик",status:.draft),to:projectID
        )
        _ = try source.setProjectNoteArchived(id:note.id,isArchived:true)
        let data = try source.exportJSON()

        let preview = try PlannerStore.inspectJSONImport(data)
        XCTAssertEqual(preview.formatVersion,16)
        XCTAssertEqual(preview.summary.tasks,1)
        XCTAssertEqual(preview.summary.notes,1)
        XCTAssertEqual(preview.summary.materials,0)
        XCTAssertEqual(preview.omittedMaterialLinks,1)
        XCTAssertEqual(preview.warnings.count,1)

        let result = try store.replaceAllData(
            withJSON:data,emergencyDirectory:directory.appendingPathComponent("JSONRecovery",isDirectory:true)
        )
        XCTAssertEqual(result.imported.sqliteVersion,preview.summary.sqliteVersion)
        XCTAssertEqual(result.imported.projects,preview.summary.projects)
        XCTAssertEqual(result.imported.tasks,preview.summary.tasks)
        XCTAssertEqual(result.imported.notes,preview.summary.notes)
        XCTAssertEqual(result.imported.materials,preview.summary.materials)
        XCTAssertEqual(result.imported.messages,preview.summary.messages)
        XCTAssertEqual(try store.tasks().map(\.title),["Импортированная задача"])
        let importedProjectID = try XCTUnwrap(store.project(named:"Импортированный проект")?.id)
        XCTAssertTrue(try store.materials(projectID:importedProjectID).isEmpty)
        let importedNote = try XCTUnwrap(store.projectNotes(projectID:importedProjectID).first)
        XCTAssertEqual(try store.setProjectNoteArchived(id:importedNote.id,isArchived:false).status,.draft)
        let emergency = try PlannerStore(url:result.emergencyBackupURL,backupBeforeNative:false)
        XCTAssertEqual(try emergency.tasks().map(\.title),["Старая задача"])
    }
    func testJSONReplaceCanReplacePhysicallyValidStoreWithCorruptDayPlan() throws {
        var old = input(project:"Повреждённый проект")
        old.title = "Старая задача"
        _ = try store.addTask(old)
        _ = try store.savePlan(settings())
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='not-json'")

        let sourceURL = directory.appendingPathComponent("json-repair-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        var replacement = input(project:"Исправный JSON")
        replacement.title = "Импортированная задача"
        _ = try source.addTask(replacement)

        let result = try store.replaceAllData(
            withJSON:source.exportJSON(),
            emergencyDirectory:directory.appendingPathComponent("CorruptPlanJSONRecovery",isDirectory:true)
        )
        XCTAssertEqual(try store.tasks().map(\.title),["Импортированная задача"])
        XCTAssertThrowsError(try PlannerStore.inspectSQLiteRestore(at:result.emergencyBackupURL)) { error in
            XCTAssertTrue(error.localizedDescription.contains("план дня"))
        }
    }
    func testJSONV8ImportSynthesizesArchivedNoteRestoreState() throws {
        let sourceURL = directory.appendingPathComponent("json-v8-source.sqlite3")
        let source = try PlannerStore(url:sourceURL,backupBeforeNative:false)
        _ = try source.addTask(input(project:"Legacy"))
        let projectID = try XCTUnwrap(source.project(named:"Legacy")?.id)
        let note = try source.addProjectNote(
            input:ProjectNoteInput(title:"Старый черновик",status:.draft),to:projectID
        )
        _ = try source.setProjectNoteArchived(id:note.id,isArchived:true)
        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with:source.exportJSON()) as? [String:Any]
        )
        root["schema_version"] = 8
        root.removeValue(forKey:"format")
        root.removeValue(forKey:"project_note_archive_states")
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
        let legacyData = try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])

        let preview = try PlannerStore.inspectJSONImport(legacyData)
        XCTAssertEqual(preview.formatVersion,8)
        XCTAssertEqual(preview.warnings.count,2)
        XCTAssertTrue(preview.warnings.contains {
            $0.contains("предыдущий статус архивных заметок")
        })
        XCTAssertTrue(preview.warnings.contains {
            $0.contains("Командные связи отсутствуют")
        })
        _ = try store.replaceAllData(withJSON:legacyData)
        let importedProjectID = try XCTUnwrap(store.project(named:"Legacy")?.id)
        let imported = try XCTUnwrap(store.projectNotes(projectID:importedProjectID).first)
        XCTAssertEqual(imported.status,.archived)
        XCTAssertEqual(try store.setProjectNoteArchived(id:imported.id,isArchived:false).status,.draft)
    }
    func testJSONImportRejectsUnknownFieldsAndInvalidCompletionWithoutMutation() throws {
        var old = input(project:"Рабочий проект")
        old.title = "Рабочая задача"
        _ = try store.addTask(old)
        var root = try export()
        root["unknown"] = true
        let unknown = try JSONSerialization.data(withJSONObject:root)
        XCTAssertThrowsError(try store.replaceAllData(withJSON:unknown))
        XCTAssertEqual(try store.tasks().map(\.title),["Рабочая задача"])

        root.removeValue(forKey:"unknown")
        var tasks = try XCTUnwrap(root["tasks"] as? [[String:Any]])
        tasks[0]["completed_at"] = PlannerClock.now()
        root["tasks"] = tasks
        let inconsistent = try JSONSerialization.data(withJSONObject:root)
        XCTAssertThrowsError(try PlannerStore.inspectJSONImport(inconsistent)) { error in
            XCTAssertTrue(error.localizedDescription.contains("время завершения"))
        }
        XCTAssertEqual(try store.tasks().map(\.title),["Рабочая задача"])
    }
    func testSQLInjectionTextRemainsData() throws {
        var t = input(); t.title = "'); DROP TABLE tasks; --"; t.result = "<script>alert(1)</script>"
        try store.addTask(t)
        XCTAssertEqual(try store.tasks().first?.input,t)
    }
    func testSimultaneousDraftConfirmation() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let id = try XCTUnwrap(store.messages().first?.drafts.first?.id)
        let second = try PlannerStore(url:url,backupBeforeNative:false)
        let group = DispatchGroup()
        let errors = LockedErrors()
        for i in 0..<8 {
            let target = i%2 == 0 ? store! : second
            group.enter(); DispatchQueue.global().async {
                defer { group.leave() }
                do { _ = try target.addTask(input(),draftID:id) } catch { errors.add(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout:.now()+20),.success)
        XCTAssertEqual(errors.count,0); XCTAssertEqual(try store.tasks().count,1)
    }
    private func permissions(_ url:URL) throws -> Int {
        let value = try XCTUnwrap(FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? NSNumber)
        return value.intValue & 0o777
    }
    private func fileNumber(_ url:URL) throws -> UInt64 {
        let value = try XCTUnwrap(FileManager.default.attributesOfItem(atPath:url.path)[.systemFileNumber] as? NSNumber)
        return value.uint64Value
    }
    private func executeSQL(at url:URL, sql:String) throws {
        // Most migration fixtures start from the current database and then
        // deliberately rewind it to an older schema.  Keep those fixtures
        // historically accurate when the production schema grows: v0...v11
        // databases cannot contain the team tables introduced by v12 and
        // v0...v12 cannot contain the legacy audit table introduced by v13;
        // no pre-v14 fixture can contain the unified activity log.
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
        try executeSQLiteSQL(at:url,sql:preparedSQL)
    }
    private func foreignKeyCase(name:String,version:Int64,foreignKey:String?,orphan:Bool = false) throws -> URL {
        let caseDirectory = directory.appendingPathComponent(name,isDirectory:true)
        let candidate = caseDirectory.appendingPathComponent("planner.sqlite3")
        do { _ = try PlannerStore(url:candidate,backupBeforeNative:false) }
        let constraint = foreignKey.map { ", \($0)" } ?? ""
        let orphanSQL = orphan ? "INSERT INTO drafts(message_id,task_json,status) VALUES(999,'{}','pending');" : ""
        let metadataSQL = version < 2 ? """
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        """ : "CREATE INDEX idx_drafts_message_id ON drafts(message_id);"
        let hierarchySQL = version < 3 ? "DROP TABLE task_hierarchy;" : ""
        let projectsSQL = version < 4 ? "DROP TABLE project_materials; DROP TABLE projects;" : ""
        let planningSQL = version < 5 ? "DROP TABLE task_dependencies; DROP TABLE task_planning; DROP TABLE project_stages;" : ""
        let archiveStateSQL = version < 9 ? "DROP TABLE project_note_archive_states;" : ""
        let noteDetailsSQL = version < 8 ? "DROP TABLE project_note_details;" : ""
        let knowledgeSQL = version < 6 ? "DROP TABLE project_notes; DROP TABLE project_stage_details;" : ""
        let controlsSQL = version < 7 ? "DROP TABLE task_planning_details; DROP TABLE project_stage_controls;" : ""
        let projectDetailsSQL = version < 10 ? "DROP TABLE project_details;" : ""
        let projectArchiveSQL = version < 11 ? "DROP TABLE project_archive_states;" : ""
        try executeSQL(at:candidate,sql:"""
        DROP INDEX IF EXISTS idx_drafts_message_id;
        ALTER TABLE drafts RENAME TO original_drafts;
        CREATE TABLE drafts (
          id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL,
          task_json TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', task_id INTEGER\(constraint)
        );
        INSERT INTO drafts(id,message_id,task_json,status,task_id)
          SELECT id,message_id,task_json,status,task_id FROM original_drafts;
        DROP TABLE original_drafts;
        \(orphanSQL)
        \(metadataSQL)
        \(projectArchiveSQL)
        \(projectDetailsSQL)
        \(archiveStateSQL)
        \(noteDetailsSQL)
        \(controlsSQL)
        \(knowledgeSQL)
        \(planningSQL)
        \(projectsSQL)
        \(hierarchySQL)
        PRAGMA user_version=\(version);
        """)
        return candidate
    }
    private func tableNames(at url:URL) throws -> [String] {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",-1,&statement,nil) == SQLITE_OK,
              let statement else { throw PlannerError.storage(String(cString:sqlite3_errmsg(handle))) }
        defer { sqlite3_finalize(statement) }
        var names:[String] = []
        while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString:sqlite3_column_text(statement,0))) }
        return names
    }
    private func intScalar(at url:URL,sql:String) throws -> Int64 {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK, let statement else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw PlannerError.storage("Тестовый запрос не вернул строку.") }
        return sqlite3_column_int64(statement,0)
    }
    private func textScalar(at url:URL,sql:String) throws -> String? {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK, let statement else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement,0) else { return nil }
        return String(cString:text)
    }
    private func isHexDatabaseID(_ value:String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 32 && bytes.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}
private final class LockedErrors:@unchecked Sendable {
    private let lock = NSLock(); private var values:[Error] = []
    func add(_ error:Error) { lock.lock(); values.append(error); lock.unlock() }
    var count:Int { lock.lock(); defer { lock.unlock() }; return values.count }
}
private final class LockedBox<Value>:@unchecked Sendable {
    private let lock = NSLock()
    private var value:Value?
    func set(_ value:Value) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> Value? { lock.lock(); defer { lock.unlock() }; return value }
}

final class ModelTests:XCTestCase {
    func wrapped(_ inner:String,reason:String = "stop") throws -> Data {
        try JSONSerialization.data(withJSONObject:["message":["content":inner],"done_reason":reason])
    }
    func testStructuredReplyValidation() throws {
        let inner = String(decoding:try JSONEncoder().encode(ModelReply(reply:"Проверь шаг.",tasks:[input()])),as:UTF8.self)
        let answer = try OllamaClient.parseReply(wrapped(inner))
        XCTAssertEqual(answer.tasks.count,1); XCTAssertEqual(answer.reply,"Проверь шаг.")
    }
    func testBadResponsesRejected() throws {
        for raw in ["nonsense","{}",#"{"reply":"ok","tasks":[{"minutes":0}]}"#,#"{"reply":"","tasks":[]}"#] {
            XCTAssertThrowsError(try OllamaClient.parseReply(wrapped(raw)))
        }
    }
    func testLengthAndTooManyDraftsRejected() throws {
        XCTAssertThrowsError(try OllamaClient.parseReply(wrapped(#"{"reply":"ok","tasks":[]}"#,reason:"length")))
        let data = try JSONEncoder().encode(ModelReply(reply:"ok",tasks:Array(repeating:input(),count:9)))
        XCTAssertThrowsError(try OllamaClient.parseReply(wrapped(String(decoding:data,as:UTF8.self))))
    }
    func testPayloadHasNoToolsAndCorrectSettings() throws {
        let data = try OllamaClient.payload(message:"Проверить звук",history:[],tasks:[],day:"2026-09-12",time:"10:00")
        let p = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(p["model"] as? String,"qwen3:4b")
        XCTAssertEqual(p["stream"] as? Bool,false); XCTAssertEqual(p["think"] as? Bool,false); XCTAssertNil(p["tools"])
        XCTAssertEqual((p["options"] as? [String:Any])?["num_ctx"] as? Int,8192)
        XCTAssertNotNil(p["format"])
    }
    func testContextIsBoundedAndExcludesNotices() throws {
        let history = (0..<10).map{ChatMessage(id:Int64($0),role:$0 == 8 ? "notice" : "user",content:String(repeating:"x",count:2500))}
        let tasks = (1...40).map{task(Int64($0))}
        let p = try XCTUnwrap(JSONSerialization.jsonObject(with:OllamaClient.payload(message:"z",history:history,tasks:tasks,day:"2026-09-12",time:"10:00")) as? [String:Any])
        let m = try XCTUnwrap(p["messages"] as? [[String:String]])
        XCTAssertEqual(m.count,7); XCTAssertEqual(m[1]["content"]?.count,2200)
        XCTAssertFalse(m.contains{$0["role"] == "notice"})
        let system = try XCTUnwrap(m.first?["content"])
        XCTAssertFalse(system.contains("\"id\":31"))
    }
    func testAsyncMockTransport() async throws {
        let response = try wrapped(#"{"reply":"Проверь шаг.","tasks":[]}"#)
        let client = OllamaClient { request in
            XCTAssertEqual(request.url?.absoluteString,"http://127.0.0.1:11434/api/chat")
            XCTAssertEqual(request.timeoutInterval,240)
            return response
        }
        let answer = try await client.chat(message:"x",history:[],tasks:[],day:"2026-09-12",time:"10:00")
        XCTAssertTrue(answer.tasks.isEmpty)
    }
    func testHealthWithModelMissing() async {
        let client = OllamaClient { _ in Data(#"{"models":[]}"#.utf8) }
        let result = await client.health()
        XCTAssertTrue(result.connected); XCTAssertFalse(result.ready)
    }
    func testHealthWithModelPresent() async {
        let client = OllamaClient { _ in Data(#"{"models":[{"name":"qwen3:4b"}]}"#.utf8) }
        let result = await client.health(); XCTAssertTrue(result.ready)
    }
    func testInvalidModelNeverAutomaticallyCreatesTask() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let store = try PlannerStore(url:directory.appendingPathComponent("db.sqlite3"),backupBeforeNative:false)
        try store.addMessage(role:"user",content:"Проверить звук")
        let client = OllamaClient { _ in throw PlannerError.model("Нет связи") }
        do { _ = try await client.chat(message:"Проверить звук",history:[],tasks:[],day:"2026-09-12",time:"10:00"); XCTFail("Expected error") }
        catch { try store.addMessage(role:"notice",content:error.localizedDescription) }
        XCTAssertEqual(try store.messages().first?.role,"user"); XCTAssertTrue(try store.tasks().isEmpty)
    }
}
