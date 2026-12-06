import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogMutationTests:XCTestCase {
    func testSharedActivitySanitizerDropsSensitiveKeysAndRedactsUnsafeValues() throws {
        let proposed:[String:ActivityFieldChange] = [
            "secretToken":ActivityFieldChange(oldValue:nil,newValue:"do-not-store"),
            "assignee":ActivityFieldChange(oldValue:nil,newValue:"/Users/private/key"),
            "status":ActivityFieldChange(oldValue:"todo",newValue:String(repeating:"x",count:241)),
            "priority":ActivityFieldChange(oldValue:"1",newValue:"2")
        ]
        let safe = sanitizedActivityChanges(proposed)
        XCTAssertNil(safe["secretToken"])
        XCTAssertEqual(safe["assignee"]?.newValue,activityRedactedValue)
        XCTAssertEqual(safe["status"]?.newValue,activityRedactedValue)
        XCTAssertEqual(safe["priority"]?.newValue,"2")
        XCTAssertFalse(activityChangesAreSanitized(proposed))
        XCTAssertTrue(activityChangesAreSanitized(safe))
    }

    func testRepresentativeProjectAndTaskEventsAreTypedAndNoOpDoesNotDuplicate() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project()
        let predecessorID = try context.task(in:project,title:"Предшественник")
        let taskID = try context.task(in:project,title:"Реализация")

        try store.setStatus(id:taskID,status:"done")
        let statusCount = try store.activityLog(
            projectID:project.id,taskID:taskID,
            filter:ActivityLogFilter(actions:[.statusChanged]),limit:100
        ).entries.count
        try store.setStatus(id:taskID,status:"done")
        XCTAssertEqual(
            try store.activityLog(
                projectID:project.id,taskID:taskID,
                filter:ActivityLogFilter(actions:[.statusChanged]),limit:100
            ).entries.count,statusCount,
            "Повтор того же статуса не должен создавать ложное событие."
        )

        _ = try store.setTaskSchedule(
            taskID:taskID,startDate:"2026-10-01",dueDate:"2026-10-03"
        )
        _ = try store.setTaskManualBlockReason(taskID:taskID,reason:"Ждём API")
        _ = try store.setTaskManualBlockReason(taskID:taskID,reason:"")
        _ = try store.addTaskDependency(taskID:taskID,predecessorID:predecessorID)
        try store.removeTaskDependency(taskID:taskID,predecessorID:predecessorID)
        try store.changeTaskState(id:taskID,change:.archived)
        try store.changeTaskState(id:taskID,change:.restored)

        let history = try store.activityLog(projectID:project.id,taskID:taskID,limit:200).entries
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .created })
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .statusChanged })
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .deadlineChanged })
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .blocked })
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .unblocked })
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .archived })
        XCTAssertTrue(history.contains { $0.entityKind == .task && $0.action == .restored })
        XCTAssertTrue(history.contains {
            $0.entityKind == .taskDependency && $0.action == .dependencyAdded
        })
        XCTAssertTrue(history.contains {
            $0.entityKind == .taskDependency && $0.action == .dependencyRemoved
        })
        XCTAssertTrue(history.allSatisfy { $0.projectID == project.id })
        XCTAssertTrue(history.allSatisfy { PlannerClock.timestampDate($0.occurredAt) != nil })
        let statusEvent = try XCTUnwrap(history.first(where:{ $0.action == .statusChanged }))
        XCTAssertEqual(statusEvent.changedFields["status"],ActivityFieldChange(
            oldValue:"todo",newValue:"done"
        ))
        let deadlineEvent = try XCTUnwrap(history.first(where:{ $0.action == .deadlineChanged }))
        XCTAssertEqual(deadlineEvent.changedFields["startDate"],ActivityFieldChange(
            oldValue:"",newValue:"2026-10-01"
        ))
        XCTAssertEqual(deadlineEvent.changedFields["dueDate"],ActivityFieldChange(
            oldValue:"",newValue:"2026-10-03"
        ))
        let blockEvent = try XCTUnwrap(history.first(where:{ $0.action == .blocked }))
        XCTAssertEqual(blockEvent.changedFields["isBlocked"]?.newValue,"true")
        let unblockEvent = try XCTUnwrap(history.first(where:{ $0.action == .unblocked }))
        XCTAssertEqual(unblockEvent.changedFields["isBlocked"]?.newValue,"false")

        _ = try store.setProjectArchived(id:project.id,isArchived:true)
        _ = try store.setProjectArchived(id:project.id,isArchived:false)
        let lifecycle = try store.activityLog(
            projectID:project.id,
            filter:ActivityLogFilter(entityKinds:[.project]),limit:200
        ).entries
        XCTAssertTrue(lifecycle.contains { $0.action == .created })
        XCTAssertTrue(lifecycle.contains { $0.action == .archived })
        XCTAssertTrue(lifecycle.contains { $0.action == .restored })
    }

    func testActorNameIsSnapshotAndChangedFieldsNeverContainSensitiveContent() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Safe history")
        let member = try store.createTeamMember(input:TeamMemberInput(
            displayName:"Мария до переименования",email:"private@example.test",
            phone:"+7 999 000 00 00",contactNote:"secret member note"
        ))
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)

        store.setAuthorizationPrincipal(.member(member.id))
        let sensitive = "SECRET_BODY password token /Users/private/spec.md"
        let taskID = try store.addTask(TaskInput(
            title:"Безопасная задача",project:project.name,result:sensitive,
            minutes:30,priority:1,due_date:"2026-10-05"
        ))
        var changed = try XCTUnwrap(store.task(id:taskID)).input
        changed.result = sensitive + " updated"
        changed.priority = 2
        try store.updateTask(id:taskID,input:changed)

        store.setAuthorizationPrincipal(.localAdministrator)
        _ = try store.updateTeamMember(id:member.id,input:TeamMemberInput(
            displayName:"Мария после переименования"
        ))
        _ = try store.addProjectNote(
            input:ProjectNoteInput(title:"Риск",body:sensitive),to:project.id
        )
        _ = try store.addProjectMaterials([ProjectMaterialInput(
            display_name:"spec.pdf",content_type:"application/pdf",byte_size:4,
            bookmark_data:Data([1,2,3,4]),last_known_path:"/Users/private/spec.pdf",
            file_identity:"private-file-identity"
        )],to:project.id)

        let taskEvents = try store.activityLog(
            projectID:project.id,taskID:taskID,
            filter:ActivityLogFilter(actorMemberID:member.id),limit:100
        ).entries
        XCTAssertFalse(taskEvents.isEmpty)
        XCTAssertTrue(taskEvents.allSatisfy { $0.actorDisplayName == "Мария до переименования" })
        XCTAssertTrue(taskEvents.allSatisfy { $0.actorMemberID == member.id })
        XCTAssertTrue(taskEvents.allSatisfy { $0.actorKind == .member })
        XCTAssertTrue(taskEvents.allSatisfy { $0.source == .localUser })

        let encodedLog = try JSONEncoder().encode(
            store.activityLog(projectID:project.id,limit:200).entries
        )
        let logText = String(decoding:encodedLog,as:UTF8.self)
        for forbidden in [
            sensitive,"private@example.test","+7 999 000 00 00","secret member note",
            "/Users/private/spec.pdf","private-file-identity","bookmark_data"
        ] {
            XCTAssertFalse(
                logText.localizedCaseInsensitiveContains(forbidden),
                "Журнал раскрыл чувствительное значение: \(forbidden)"
            )
        }
        XCTAssertTrue(
            try store.activityLog(projectID:project.id,limit:200).entries.allSatisfy {
                (try? JSONDecoder().decode(
                    [String:ActivityFieldChange].self,from:Data($0.changedFieldsJSON.utf8)
                )) != nil
            }
        )
    }

    func testExplicitChangesRedactSensitiveValuesAndOversizedMemberListsBeforeStorage() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Strict activity safety")
        let taskID = try context.task(in:project,title:"Safe explicit changes")
        let planning = try store.taskPlanning(taskID:taskID)
        let sensitive = "password token /Users/private/Library/bookmark"

        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:planning.stage_id,startDate:planning.start_date,
            dueDate:planning.due_date,manualBlockReason:planning.manual_block_reason,
            predecessorIDs:planning.predecessor_ids,
            details:TaskPlanningDetailsInput(assignee:sensitive)
        )

        let assigneeEvent = try XCTUnwrap(store.taskActivity(
            taskID:taskID,filter:ActivityLogFilter(actions:[.assigneeChanged]),limit:100
        ).entries.first { $0.changedFields["assignee"] != nil })
        XCTAssertEqual(assigneeEvent.changedFields["assignee"]?.newValue,activityRedactedValue)
        XCTAssertFalse(assigneeEvent.changedFieldsJSON.localizedCaseInsensitiveContains("password"))
        XCTAssertFalse(assigneeEvent.changedFieldsJSON.localizedCaseInsensitiveContains("token"))
        XCTAssertFalse(assigneeEvent.changedFieldsJSON.contains("/Users/private"))

        var collaboratorIDs:[TeamEntityID] = []
        for index in 0..<8 {
            let member = try store.createTeamMember(
                input:TeamMemberInput(displayName:"Long-list member \(index)")
            )
            _ = try store.addProjectMember(
                projectID:project.id,memberID:member.id,role:.member
            )
            collaboratorIDs.append(member.id)
        }
        let teamTaskID = try context.task(in:project,title:"Oversized member history")
        _ = try store.setTaskTeamAssignment(
            projectID:project.id,taskID:teamTaskID,
            assignment:TaskTeamAssignment(collaboratorIDs:collaboratorIDs)
        )
        let teamEvent = try XCTUnwrap(store.taskActivity(
            taskID:teamTaskID,filter:ActivityLogFilter(actions:[.assigneeChanged]),limit:100
        ).entries.first { $0.changedFields["collaboratorIDs"] != nil })
        XCTAssertEqual(teamEvent.changedFields["collaboratorIDs"]?.newValue,activityRedactedValue)
        XCTAssertLessThanOrEqual(
            teamEvent.changedFields["collaboratorIDs"]?.newValue?.utf8.count ?? .max,240
        )

        let raw = try XCTUnwrap(activityLogScalar(
            at:context.databaseURL,
            sql:"SELECT changed_fields_json FROM activity_log WHERE id='\(teamEvent.id.storageValue)'"
        ))
        XCTAssertEqual(raw,teamEvent.changedFieldsJSON)
        XCTAssertFalse(collaboratorIDs.contains { raw.contains($0.storageValue) })

        let portable = try store.portableProjectRecord(projectID:project.id)
        XCTAssertNoThrow(try portable.validated())
        let portableActivityText = (portable.activity ?? [])
            .map(\.changed_fields_json).joined(separator:"\n")
        XCTAssertFalse(portableActivityText.contains(sensitive))
    }

    func testStageNoteMaterialMembershipAndPlanProduceDomainEvents() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Domain events")
        let stage = try store.addProjectStage(name:"Реализация",to:project.id)
        _ = try store.addProjectNote(
            input:ProjectNoteInput(title:"Решение",body:"Проверяемое решение"),to:project.id
        )
        _ = try store.addProjectMaterials([ProjectMaterialInput(
            display_name:"design.pdf",byte_size:1,bookmark_data:Data([7]),
            last_known_path:"/tmp/design.pdf",file_identity:"activity-material"
        )],to:project.id)
        let member = try store.createTeamMember(input:TeamMemberInput(displayName:"Исполнитель"))
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        let taskID = try context.task(in:project)
        _ = try store.setTaskStage(taskID:taskID,stageID:stage.id)

        let entries = try store.activityLog(projectID:project.id,limit:200).entries
        XCTAssertTrue(entries.contains { $0.entityKind == .stage && $0.action == .created })
        XCTAssertTrue(entries.contains { $0.entityKind == .note && $0.action == .created })
        XCTAssertTrue(entries.contains {
            $0.entityKind == .materialCollection && $0.action == .materialAdded
        })
        XCTAssertTrue(entries.contains {
            $0.entityKind == .projectMember && $0.action == .membershipChanged
        })
        XCTAssertTrue(entries.contains { $0.entityKind == .task && $0.action == .stageChanged })
    }
}
