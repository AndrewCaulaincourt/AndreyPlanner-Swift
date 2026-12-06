import Foundation
import XCTest
import CSQLite
@testable import PlannerCore

private struct AuthorizationFixture {
    let project:PlannerProject
    let otherProject:PlannerProject
    let owner:TeamMember
    let manager:TeamMember
    let member:TeamMember
    let viewer:TeamMember
    let outsider:TeamMember
    let inactive:TeamMember
    let inactiveMembership:TeamMember
    let freeMember:TeamMember
    let ownerCandidate:TeamMember
    let stage:ProjectStage
    let taskID:Int64
    let note:ProjectNote
}

private func authorizationExecuteSQL(at url:URL,sql:String) throws {
    var handle:OpaquePointer?
    guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK,
          let handle else {
        defer { if let handle { sqlite3_close(handle) } }
        throw PlannerError.storage("Не удалось открыть тестовую SQLite-базу.")
    }
    defer { sqlite3_close(handle) }
    guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
}

private func authorizationInteger(at url:URL,sql:String) throws -> Int64 {
    var handle:OpaquePointer?
    guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK,
          let handle else {
        defer { if let handle { sqlite3_close(handle) } }
        throw PlannerError.storage("Не удалось открыть тестовую SQLite-базу.")
    }
    defer { sqlite3_close(handle) }
    var statement:OpaquePointer?
    guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK,let statement else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw PlannerError.storage("Тестовый SQL не вернул строку.")
    }
    return sqlite3_column_int64(statement,0)
}

final class ProjectAuthorizationTests:XCTestCase {
    private var directory:URL!
    private var databaseURL:URL!
    private var store:PlannerStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "andreyplanner-authorization-\(UUID().uuidString)",isDirectory:true
        )
        try FileManager.default.createDirectory(
            at:directory,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700]
        )
        databaseURL = directory.appendingPathComponent("planner.sqlite3")
        store = try PlannerStore(url:databaseURL,backupBeforeNative:false)
    }

    override func tearDownWithError() throws {
        store = nil
        if let directory { try? FileManager.default.removeItem(at:directory) }
    }

    private func makeFixture() throws -> AuthorizationFixture {
        store.setAuthorizationPrincipal(.localAdministrator)
        let project = try store.createProject(
            input:ProjectInput(name:"Authorization",goal:"Исходная цель")
        ).project
        let other = try store.createProject(input:ProjectInput(name:"Other project")).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Owner"))
        let manager = try store.createTeamMember(input:TeamMemberInput(displayName:"Manager"))
        let member = try store.createTeamMember(input:TeamMemberInput(displayName:"Member"))
        let viewer = try store.createTeamMember(input:TeamMemberInput(displayName:"Viewer"))
        let outsider = try store.createTeamMember(input:TeamMemberInput(displayName:"Outsider"))
        let inactive = try store.createTeamMember(input:TeamMemberInput(displayName:"Inactive"))
        let inactiveMembership = try store.createTeamMember(
            input:TeamMemberInput(displayName:"Archived membership")
        )
        let freeMember = try store.createTeamMember(input:TeamMemberInput(displayName:"Free member"))
        let ownerCandidate = try store.createTeamMember(
            input:TeamMemberInput(displayName:"Owner candidate")
        )
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:manager.id,role:.manager)
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:viewer.id,role:.viewer)
        _ = try store.addProjectMember(projectID:project.id,memberID:inactive.id,role:.member)
        _ = try store.addProjectMember(
            projectID:project.id,memberID:inactiveMembership.id,role:.member
        )
        _ = try store.addProjectMember(projectID:other.id,memberID:outsider.id,role:.owner)
        _ = try store.removeProjectMember(
            projectID:project.id,memberID:inactiveMembership.id
        )
        _ = try store.setTeamMemberActive(id:inactive.id,isActive:false)
        let stage = try store.addProjectStage(name:"Implementation",to:project.id)
        let taskID = try store.addTask(TaskInput(
            title:"Protected task",project:project.name,result:"Deterministic",minutes:30
        ))
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Protected note",body:"Stored body"),to:project.id
        )
        return AuthorizationFixture(
            project:project,otherProject:other,owner:owner,manager:manager,member:member,
            viewer:viewer,outsider:outsider,inactive:inactive,
            inactiveMembership:inactiveMembership,freeMember:freeMember,
            ownerCandidate:ownerCandidate,stage:stage,taskID:taskID,note:note
        )
    }

    private func assertDenied<T>(
        _ action:ProjectAuthorizationAction,projectID:Int64? = nil,
        file:StaticString = #filePath,line:UInt = #line,
        _ operation:() throws -> T
    ) {
        XCTAssertThrowsError(try operation(),file:file,line:line) { error in
            guard case PlannerError.authorizationDenied(let decision) = error else {
                return XCTFail("Ожидался authorizationDenied, получено: \(error)",file:file,line:line)
            }
            XCTAssertEqual(decision.action,action,file:file,line:line)
            XCTAssertEqual(decision.projectID,projectID,file:file,line:line)
            XCTAssertFalse(decision.isAllowed,file:file,line:line)
        }
    }

    func testCompleteRoleActionMatrixAndLocalAdministratorBoundary() throws {
        let fixture = try makeFixture()
        let globalActions:Set<ProjectAuthorizationAction> = [
            .createProject,.manageWorkspaceMembers,.manageWorkspaceData
        ]
        let managerActions:Set<ProjectAuthorizationAction> = [
            .viewProject,.editProjectSettings,.manageProjectTeam,.manageProjectStages,
            .manageTaskAssignments,.editProjectContent,.editProjectTasks,
            .editTaskPlanning,.duplicateProject
        ]
        let memberActions:Set<ProjectAuthorizationAction> = [
            .viewProject,.editProjectContent,.editProjectTasks,.editTaskPlanning
        ]
        let viewerActions:Set<ProjectAuthorizationAction> = [.viewProject]
        let cases:[(TeamMember,ProjectMembershipRole,Set<ProjectAuthorizationAction>)] = [
            (fixture.owner,.owner,Set(ProjectAuthorizationAction.allCases).subtracting(globalActions)),
            (fixture.manager,.manager,managerActions),
            (fixture.member,.member,memberActions),
            (fixture.viewer,.viewer,viewerActions)
        ]

        for (actor,role,allowed) in cases {
            store.setAuthorizationPrincipal(.member(actor.id))
            for action in ProjectAuthorizationAction.allCases {
                let projectID = globalActions.contains(action) ? nil : fixture.project.id
                let decision = try store.authorizationDecision(for:action,projectID:projectID)
                XCTAssertEqual(
                    decision.isAllowed,allowed.contains(action),
                    "\(role.rawValue) × \(action.rawValue)"
                )
                if globalActions.contains(action) {
                    XCTAssertEqual(decision.reasonCode,.administratorRequired)
                } else {
                    XCTAssertEqual(decision.role,role)
                    XCTAssertEqual(
                        decision.reasonCode,allowed.contains(action) ? nil : .insufficientRole
                    )
                }
            }
        }

        store.setAuthorizationPrincipal(.localAdministrator)
        for action in ProjectAuthorizationAction.allCases {
            let projectID = globalActions.contains(action) ? nil : fixture.project.id
            XCTAssertTrue(try store.authorizationDecision(for:action,projectID:projectID).isAllowed)
        }
    }

    func testIdentityIsResolvedFromDatabaseAndRejectsInactiveNonmemberAndCrossProjectActors() throws {
        let fixture = try makeFixture()
        let missing = TeamEntityID()
        store.setAuthorizationPrincipal(.member(missing))
        XCTAssertEqual(
            try store.authorizationDecision(for:.viewProject,projectID:fixture.project.id).reasonCode,
            .actorNotFound
        )

        store.setAuthorizationPrincipal(.member(fixture.inactive.id))
        XCTAssertEqual(
            try store.authorizationDecision(for:.viewProject,projectID:fixture.project.id).reasonCode,
            .actorInactive
        )

        store.setAuthorizationPrincipal(.member(fixture.inactiveMembership.id))
        XCTAssertEqual(
            try store.authorizationDecision(for:.viewProject,projectID:fixture.project.id).reasonCode,
            .membershipInactive
        )

        store.setAuthorizationPrincipal(.member(fixture.outsider.id))
        XCTAssertEqual(
            try store.authorizationDecision(for:.viewProject,projectID:fixture.project.id).reasonCode,
            .membershipMissing
        )
        let otherDecision = try store.authorizationDecision(
            for:.manageProjectOwnership,projectID:fixture.otherProject.id
        )
        XCTAssertTrue(otherDecision.isAllowed)
        XCTAssertEqual(otherDecision.role,.owner)

        store.setAuthorizationPrincipal(.member(fixture.manager.id))
        XCTAssertTrue(try store.authorizationDecision(
            for:.editProjectSettings,projectID:fixture.project.id
        ).isAllowed)
        store.setAuthorizationPrincipal(.localAdministrator)
        _ = try store.updateProjectMembershipRole(
            projectID:fixture.project.id,memberID:fixture.manager.id,role:.member
        )
        store.setAuthorizationPrincipal(.member(fixture.manager.id))
        let refreshed = try store.authorizationDecision(
            for:.editProjectSettings,projectID:fixture.project.id
        )
        XCTAssertFalse(refreshed.isAllowed)
        XCTAssertEqual(refreshed.role,.member,"Роль всегда должна перечитываться из membership базы.")
    }

    func testManagerCanManageNonOwnerMembershipsButCannotTouchOwnership() throws {
        let fixture = try makeFixture()
        store.setAuthorizationPrincipal(.member(fixture.manager.id))

        let added = try store.addProjectMember(
            projectID:fixture.project.id,memberID:fixture.freeMember.id,role:.member
        )
        XCTAssertEqual(added.role,.member)
        XCTAssertTrue(try store.removeProjectMember(
            projectID:fixture.project.id,memberID:fixture.freeMember.id
        ).metadata.isArchived)
        XCTAssertEqual(try store.updateProjectMembershipRole(
            projectID:fixture.project.id,memberID:fixture.viewer.id,role:.member
        ).role,.member)

        assertDenied(.manageProjectOwnership,projectID:fixture.project.id) {
            try store.addProjectMember(
                projectID:fixture.project.id,memberID:fixture.ownerCandidate.id,role:.owner
            )
        }
        assertDenied(.manageProjectOwnership,projectID:fixture.project.id) {
            try store.updateProjectMembershipRole(
                projectID:fixture.project.id,memberID:fixture.member.id,role:.owner
            )
        }
        assertDenied(.manageProjectOwnership,projectID:fixture.project.id) {
            try store.updateProjectMembershipRole(
                projectID:fixture.project.id,memberID:fixture.owner.id,role:.manager
            )
        }
        assertDenied(.manageProjectOwnership,projectID:fixture.project.id) {
            try store.removeProjectMember(
                projectID:fixture.project.id,memberID:fixture.owner.id
            )
        }
        assertDenied(.manageProjectOwnership,projectID:fixture.project.id) {
            try store.setProjectOwner(
                projectID:fixture.project.id,memberID:fixture.member.id
            )
        }

        store.setAuthorizationPrincipal(.localAdministrator)
        let directory = try store.teamDirectory()
        XCTAssertNil(directory.memberships.first(where:{
            $0.projectID == fixture.project.id && $0.memberID == fixture.ownerCandidate.id &&
                !$0.metadata.isArchived
        }))
        XCTAssertEqual(directory.memberships.first(where:{
            $0.projectID == fixture.project.id && $0.memberID == fixture.owner.id &&
                !$0.metadata.isArchived
        })?.role,.owner)
    }

    func testViewerRepresentativeWritesAreRejectedWithoutMutationOrAudit() throws {
        let fixture = try makeFixture()
        store.setAuthorizationPrincipal(.localAdministrator)
        let planningBefore = try store.projectPlanning(projectID:fixture.project.id)
        let materialsBefore = try store.materials(projectID:fixture.project.id)
        let directoryBefore = try store.teamDirectory()
        let auditBefore = try store.auditEvents(projectID:fixture.project.id,limit:1_000)
        var renamed = planningBefore.project.input
        renamed.goal = "Viewer must not persist this"
        let material = ProjectMaterialInput(
            display_name:"blocked.pdf",content_type:"application/pdf",byte_size:1,
            bookmark_data:Data([1]),last_known_path:"/tmp/blocked.pdf",
            file_identity:"viewer-blocked-material"
        )

        store.setAuthorizationPrincipal(.member(fixture.viewer.id))
        assertDenied(.editProjectSettings,projectID:fixture.project.id) {
            try store.updateProject(id:fixture.project.id,input:renamed)
        }
        assertDenied(.manageProjectTeam,projectID:fixture.project.id) {
            try store.addProjectMember(
                projectID:fixture.project.id,memberID:fixture.freeMember.id,role:.member
            )
        }
        assertDenied(.manageProjectLifecycle,projectID:fixture.project.id) {
            try store.setProjectArchived(id:fixture.project.id,isArchived:true)
        }
        assertDenied(.manageProjectStages,projectID:fixture.project.id) {
            try store.addProjectStage(name:"Blocked stage",to:fixture.project.id)
        }
        assertDenied(.editProjectTasks,projectID:fixture.project.id) {
            try store.addTask(TaskInput(title:"Blocked task",project:fixture.project.name))
        }
        assertDenied(.editProjectContent,projectID:fixture.project.id) {
            try store.addProjectNote(
                input:ProjectNoteInput(title:"Blocked note",body:"Blocked"),to:fixture.project.id
            )
        }
        assertDenied(.editProjectContent,projectID:fixture.project.id) {
            try store.addProjectMaterials([material],to:fixture.project.id)
        }
        assertDenied(.editTaskPlanning,projectID:fixture.project.id) {
            try store.setTaskManualBlockReason(taskID:fixture.taskID,reason:"Blocked")
        }
        assertDenied(.duplicateProject,projectID:fixture.project.id) {
            try store.portableProjectRecord(projectID:fixture.project.id)
        }
        assertDenied(.duplicateProject,projectID:fixture.project.id) {
            try store.portableProjectExport(projectID:fixture.project.id)
        }

        store.setAuthorizationPrincipal(.localAdministrator)
        XCTAssertEqual(try store.projectPlanning(projectID:fixture.project.id),planningBefore)
        XCTAssertEqual(try store.materials(projectID:fixture.project.id),materialsBefore)
        XCTAssertEqual(try store.teamDirectory(),directoryBefore)
        XCTAssertEqual(try store.auditEvents(projectID:fixture.project.id,limit:1_000),auditBefore)
    }

    func testAllowedMutationsRecordActorActionTargetAndNoOpOrDenialDoesNotAudit() throws {
        let fixture = try makeFixture()

        store.setAuthorizationPrincipal(.member(fixture.owner.id))
        var projectInput = try XCTUnwrap(store.project(named:fixture.project.name)).input
        projectInput.goal = "Owner-updated goal"
        _ = try store.updateProject(id:fixture.project.id,input:projectInput)
        var event = try XCTUnwrap(store.auditEvents(projectID:fixture.project.id).first)
        XCTAssertEqual(event.actorKind,.member)
        XCTAssertEqual(event.actorMemberID,fixture.owner.id)
        XCTAssertEqual(event.action,.editProjectSettings)
        XCTAssertEqual(event.targetKind,"project")
        XCTAssertEqual(event.targetID,String(fixture.project.id))
        XCTAssertNotNil(PlannerClock.timestampDate(event.occurredAt))
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with:Data(event.detailsJSON.utf8)))

        let countAfterUpdate = try store.auditEvents(projectID:fixture.project.id,limit:1_000).count
        _ = try store.updateProject(id:fixture.project.id,input:projectInput)
        XCTAssertEqual(
            try store.auditEvents(projectID:fixture.project.id,limit:1_000).count,
            countAfterUpdate,"No-op не должен создавать audit-событие."
        )

        store.setAuthorizationPrincipal(.member(fixture.manager.id))
        let stage = try store.addProjectStage(name:"Manager stage",to:fixture.project.id)
        event = try XCTUnwrap(store.auditEvents(projectID:fixture.project.id).first)
        XCTAssertEqual(event.actorMemberID,fixture.manager.id)
        XCTAssertEqual(event.action,.manageProjectStages)
        XCTAssertEqual(event.targetID,String(stage.id))

        store.setAuthorizationPrincipal(.member(fixture.member.id))
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Member note",body:"Allowed"),to:fixture.project.id
        )
        event = try XCTUnwrap(store.auditEvents(projectID:fixture.project.id).first)
        XCTAssertEqual(event.actorMemberID,fixture.member.id)
        XCTAssertEqual(event.action,.editProjectContent)
        XCTAssertEqual(event.targetID,String(note.id))

        store.setAuthorizationPrincipal(.member(fixture.viewer.id))
        XCTAssertEqual(try store.project(named:fixture.project.name)?.id,fixture.project.id)
        let beforeDenied = try store.auditEvents(projectID:fixture.project.id,limit:1_000).count
        assertDenied(.manageProjectStages,projectID:fixture.project.id) {
            try store.addProjectStage(name:"Denied",to:fixture.project.id)
        }
        XCTAssertEqual(
            try store.auditEvents(projectID:fixture.project.id,limit:1_000).count,beforeDenied
        )
    }

    func testAuditCheckpointRollsBackSubjectAndEventTogether() throws {
        let fixture = try makeFixture()
        store.setAuthorizationPrincipal(.member(fixture.owner.id))
        let beforeTask = try XCTUnwrap(store.task(id:fixture.taskID))
        let beforeEvents = try store.auditEvents(projectID:fixture.project.id,limit:1_000)
        var changed = beforeTask.input
        changed.title = "Must roll back"
        store.auditCheckpointForTesting = { checkpoint in
            if checkpoint == "projectAudit.beforeAppend" {
                throw PlannerError.storage("forced audit rollback")
            }
        }
        XCTAssertThrowsError(try store.updateTask(id:fixture.taskID,input:changed)) { error in
            XCTAssertTrue(error.localizedDescription.contains("forced audit rollback"))
        }
        store.auditCheckpointForTesting = nil
        XCTAssertEqual(try store.task(id:fixture.taskID),beforeTask)
        XCTAssertEqual(try store.auditEvents(projectID:fixture.project.id,limit:1_000),beforeEvents)
    }

    func testCrossProjectTaskMoveWritesCorrelatedEventsForBothAuthorizationScopes() throws {
        let fixture = try makeFixture()
        store.setAuthorizationPrincipal(.localAdministrator)
        _ = try store.addProjectMember(
            projectID:fixture.otherProject.id,memberID:fixture.owner.id,role:.member
        )
        let sourceCount = try store.auditEvents(
            projectID:fixture.project.id,limit:1_000
        ).count
        let destinationCount = try store.auditEvents(
            projectID:fixture.otherProject.id,limit:1_000
        ).count

        store.setAuthorizationPrincipal(.member(fixture.owner.id))
        var movedInput = try XCTUnwrap(store.task(id:fixture.taskID)).input
        movedInput.project = fixture.otherProject.name
        _ = try store.updateTask(id:fixture.taskID,input:movedInput)

        let sourceEvents = try store.auditEvents(
            projectID:fixture.project.id,limit:1_000
        )
        let destinationEvents = try store.auditEvents(
            projectID:fixture.otherProject.id,limit:1_000
        )
        XCTAssertEqual(sourceEvents.count,sourceCount + 1)
        XCTAssertEqual(destinationEvents.count,destinationCount + 1)
        let sourceEvent = try XCTUnwrap(sourceEvents.first)
        let destinationEvent = try XCTUnwrap(destinationEvents.first)
        for event in [sourceEvent,destinationEvent] {
            XCTAssertEqual(event.actorMemberID,fixture.owner.id)
            XCTAssertEqual(event.action,.editProjectTasks)
            XCTAssertEqual(event.targetKind,"task")
            XCTAssertEqual(event.targetID,String(fixture.taskID))
        }
        XCTAssertEqual(sourceEvent.occurredAt,destinationEvent.occurredAt)
        let sourceDetails = try XCTUnwrap(
            JSONSerialization.jsonObject(with:Data(sourceEvent.detailsJSON.utf8))
                as? [String:Any]
        )
        let destinationDetails = try XCTUnwrap(
            JSONSerialization.jsonObject(with:Data(destinationEvent.detailsJSON.utf8))
                as? [String:Any]
        )
        XCTAssertEqual(
            sourceDetails["correlationID"] as? String,
            destinationDetails["correlationID"] as? String
        )
        XCTAssertFalse((sourceDetails["correlationID"] as? String)?.isEmpty ?? true)
        XCTAssertEqual(
            (sourceDetails["sourceProjectID"] as? NSNumber)?.int64Value,
            fixture.project.id
        )
        XCTAssertEqual(
            (sourceDetails["destinationProjectID"] as? NSNumber)?.int64Value,
            fixture.otherProject.id
        )
        XCTAssertEqual(sourceDetails as NSDictionary,destinationDetails as NSDictionary)
    }

    func testSQLiteV12ToV14CreatesMandatoryBackupAndEmptyActivityTable() throws {
        _ = try store.createProject(input:ProjectInput(name:"Migrated project"))
        store = nil
        try authorizationExecuteSQL(at:databaseURL,sql:"""
        DROP TABLE project_discussion_states;
        DROP TABLE project_comments;
        DROP TABLE task_sprint_assignments;
        DROP TABLE project_sprints;
        DROP TABLE activity_log;
        PRAGMA user_version=12;
        """)
        try? FileManager.default.removeItem(
            at:directory.appendingPathComponent(".native-v16-initialized")
        )

        store = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        let backup = try XCTUnwrap(store.initialBackupURL)
        XCTAssertEqual(try authorizationInteger(at:backup,sql:"PRAGMA user_version"),12)
        XCTAssertEqual(try authorizationInteger(at:databaseURL,sql:"PRAGMA user_version"),16)
        XCTAssertEqual(try authorizationInteger(
            at:databaseURL,
            sql:"SELECT count(*) FROM sqlite_master WHERE type='table' AND name='activity_log'"
        ),1)
        XCTAssertTrue(try store.auditEvents(limit:1_000).isEmpty)
    }

    func testJSONV12ImportsNoHistoricalActivityAndV14RoundTripPreservesActivity() throws {
        let fixture = try makeFixture()
        store.setAuthorizationPrincipal(.member(fixture.owner.id))
        var input = try XCTUnwrap(store.project(named:fixture.project.name)).input
        input.goal = "Audited JSON"
        _ = try store.updateProject(id:fixture.project.id,input:input)
        let sourceEvents = try store.auditEvents(projectID:fixture.project.id,limit:1_000)
        store.setAuthorizationPrincipal(.localAdministrator)
        let v14Data = try store.exportJSON()
        let v14Root = try XCTUnwrap(
            JSONSerialization.jsonObject(with:v14Data) as? [String:Any]
        )
        XCTAssertEqual(v14Root["schema_version"] as? Int,16)
        XCTAssertEqual(
            (v14Root["activity_log"] as? [[String:Any]])?.count,
            try store.auditEvents(limit:1_000).count
        )

        let roundTrip = try PlannerStore(
            url:directory.appendingPathComponent("json-v14.sqlite3"),backupBeforeNative:false
        )
        _ = try roundTrip.replaceAllData(withJSON:v14Data)
        XCTAssertEqual(
            try roundTrip.auditEvents(projectID:fixture.project.id,limit:1_000),sourceEvents
        )

        var v12Root = v14Root
        v12Root["schema_version"] = 12
        v12Root.removeValue(forKey:"activity_log")
        v12Root.removeValue(forKey:"project_comments")
        v12Root.removeValue(forKey:"project_discussion_states")
        v12Root.removeValue(forKey:"project_sprints")
        v12Root.removeValue(forKey:"task_sprint_assignments")
        let v12Data = try JSONSerialization.data(withJSONObject:v12Root,options:[.sortedKeys])
        XCTAssertEqual(try PlannerStore.inspectJSONImport(v12Data).formatVersion,12)
        let legacy = try PlannerStore(
            url:directory.appendingPathComponent("json-v12.sqlite3"),backupBeforeNative:false
        )
        _ = try legacy.replaceAllData(withJSON:v12Data)
        XCTAssertTrue(try legacy.auditEvents(projectID:fixture.project.id,limit:1_000).isEmpty)
        let upgradedRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with:legacy.exportJSON()) as? [String:Any]
        )
        XCTAssertEqual(upgradedRoot["schema_version"] as? Int,16)
        let recoveryEvents = try legacy.activityLog(limit:200).entries
        XCTAssertEqual(recoveryEvents.count,1)
        XCTAssertEqual(recoveryEvents.first?.projectID,nil)
        XCTAssertEqual(recoveryEvents.first?.entityKind,.workspace)
        XCTAssertEqual(recoveryEvents.first?.action,.restored)
        XCTAssertEqual(recoveryEvents.first?.source,.recovery)
        XCTAssertEqual((upgradedRoot["activity_log"] as? [[String:Any]])?.count,1)
    }

    func testDuplicateDoesNotCloneHistoryAndPortableImportRemapsSafeHistory() throws {
        let fixture = try makeFixture()
        store.setAuthorizationPrincipal(.localAdministrator)
        let sourceBefore = try store.auditEvents(projectID:fixture.project.id,limit:1_000)
        let duplicate = try store.duplicateProject(
            projectID:fixture.project.id,proposedName:"Authorization copy"
        )
        XCTAssertEqual(
            try store.auditEvents(projectID:fixture.project.id,limit:1_000),sourceBefore
        )
        let duplicateEvents = try store.auditEvents(
            projectID:duplicate.planning.project.id,limit:1_000
        )
        XCTAssertEqual(duplicateEvents.count,1)
        XCTAssertEqual(duplicateEvents.first?.action,.duplicateProject)
        XCTAssertEqual(duplicateEvents.first?.actorKind,.localAdministrator)
        XCTAssertNil(duplicateEvents.first?.actorMemberID)
        XCTAssertTrue(Set(duplicateEvents.map(\.id)).isDisjoint(with:Set(sourceBefore.map(\.id))))

        let portableSource = try PlannerStore(
            url:directory.appendingPathComponent("portable-source.sqlite3"),backupBeforeNative:false
        )
        let portableProject = try portableSource.createProject(
            input:ProjectInput(name:"Portable source")
        ).project
        let portableSourceEvents = try portableSource.auditEvents(
            projectID:portableProject.id,limit:1_000
        )
        let record = try portableSource.portableProjectRecord(projectID:portableProject.id)
        let encoded = String(decoding:try JSONEncoder().encode(record),as:UTF8.self)
        XCTAssertFalse(encoded.localizedCaseInsensitiveContains("audit"))

        let destination = try PlannerStore(
            url:directory.appendingPathComponent("portable-destination.sqlite3"),
            backupBeforeNative:false
        )
        let imported = try destination.importPortableProject(record,materialInputs:[:])
        let importedEvents = try destination.auditEvents(
            projectID:imported.planning.project.id,limit:1_000
        )
        XCTAssertEqual(importedEvents.count,portableSourceEvents.count + 1)
        let importedActivity = try destination.activityLog(
            projectID:imported.planning.project.id,limit:200
        ).entries
        XCTAssertTrue(importedActivity.contains {
            $0.action == .imported && $0.source == .importProcess
        })
        XCTAssertTrue(Set(importedEvents.map(\.id)).isDisjoint(
            with:Set(portableSourceEvents.map(\.id))
        ))
    }
}
