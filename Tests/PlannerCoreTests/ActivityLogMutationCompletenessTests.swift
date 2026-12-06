import XCTest
@testable import PlannerCore

final class ActivityLogMutationCompletenessTests:XCTestCase {
    func testMessageSourceReflectsTheProducingProcess() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let userID = try store.addMessage(role:"user",content:"Запрос пользователя")
        let assistantID = try store.addMessage(role:"assistant",content:"Ответ помощника")
        let noticeID = try store.addMessage(role:"notice",content:"Системное уведомление")

        let messages = try store.activityLog(
            projectID:nil,filter:ActivityLogFilter(entityKinds:[.message]),limit:100
        ).entries
        XCTAssertEqual(messages.first { $0.entityID == String(userID) }?.source,.localUser)
        XCTAssertEqual(messages.first { $0.entityID == String(assistantID) }?.source,.automation)
        XCTAssertEqual(messages.first { $0.entityID == String(noticeID) }?.source,.system)
    }

    func testCompoundPlanningEditorsEmitTypedDependencyEventsWithoutGenericDuplicates() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Dependency compound")
        let firstPredecessor = try context.task(in:project,title:"Первый предшественник")
        let secondPredecessor = try context.task(in:project,title:"Второй предшественник")
        let taskID = try context.task(in:project,title:"Зависимая задача")
        let initial = try store.taskPlanning(taskID:taskID)

        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:nil,startDate:"2026-11-01",dueDate:"2026-11-02",
            manualBlockReason:"",predecessorIDs:[firstPredecessor]
        )
        var entries = try store.activityLog(
            projectID:project.id,taskID:taskID,limit:100
        ).entries
        let firstDependency = try XCTUnwrap(entries.first {
            $0.entityKind == .taskDependency && $0.action == .dependencyAdded &&
            $0.entityID == "\(taskID):\(firstPredecessor)"
        })
        let schedule = try XCTUnwrap(entries.first {
            $0.entityKind == .task && $0.action == .deadlineChanged &&
            $0.changedFields["startDate"] != nil
        })
        XCTAssertNotNil(firstDependency.correlationID)
        XCTAssertEqual(firstDependency.correlationID,schedule.correlationID)
        XCTAssertFalse(entries.contains {
            $0.entityKind == .task && $0.changedFields["predecessorIDs"] != nil
        })

        let saved = try store.taskPlanning(taskID:taskID)
        _ = try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:saved.stage_id,
            startDate:saved.start_date,dueDate:saved.due_date,
            manualBlockReason:saved.manual_block_reason,
            predecessorIDs:[secondPredecessor],remainingMinutes:40,priority:1,
            teamAssignment:TaskTeamAssignment()
        )
        entries = try store.activityLog(projectID:project.id,taskID:taskID,limit:200).entries
        let removed = entries.filter {
            $0.entityKind == .taskDependency && $0.action == .dependencyRemoved &&
            $0.entityID == "\(taskID):\(firstPredecessor)"
        }
        let added = entries.filter {
            $0.entityKind == .taskDependency && $0.action == .dependencyAdded &&
            $0.entityID == "\(taskID):\(secondPredecessor)"
        }
        XCTAssertEqual(removed.count,1)
        XCTAssertEqual(added.count,1)
        XCTAssertNotNil(removed.first?.correlationID)
        XCTAssertEqual(removed.first?.correlationID,added.first?.correlationID)
        let compoundTaskEvent = try XCTUnwrap(entries.first {
            $0.entityKind == .task &&
            $0.changedFields["remainingMinutes"] == ActivityFieldChange(
                oldValue:"30",newValue:"40"
            )
        })
        XCTAssertEqual(compoundTaskEvent.correlationID,added.first?.correlationID)
        XCTAssertFalse(entries.contains {
            $0.entityKind == .task && $0.changedFields["predecessorIDs"] != nil
        })

        let explicitTaskID = try context.task(in:project,title:"Явная зависимость")
        _ = try store.addTaskDependency(
            taskID:explicitTaskID,predecessorID:firstPredecessor
        )
        try store.removeTaskDependency(
            taskID:explicitTaskID,predecessorID:firstPredecessor
        )
        let explicitEntries = try store.activityLog(
            projectID:project.id,taskID:explicitTaskID,limit:100
        ).entries.filter {
            $0.entityKind == .taskDependency &&
            $0.entityID == "\(explicitTaskID):\(firstPredecessor)"
        }
        XCTAssertEqual(explicitEntries.filter { $0.action == .dependencyAdded }.count,1)
        XCTAssertEqual(explicitEntries.filter { $0.action == .dependencyRemoved }.count,1)

        // The initial planning value is referenced so the fixture verifies the
        // public read path before either composed mutation as well.
        XCTAssertTrue(initial.predecessor_ids.isEmpty)
    }

    func testExecutionOnlyPlanningChangesAreLoggedOnceByBothEditors() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Execution changes")
        let taskID = try context.task(in:project)
        let initial = try store.taskPlanning(taskID:taskID)

        _ = try store.updateTaskPlanning(
            taskID:taskID,stageID:initial.stage_id,startDate:initial.start_date,
            dueDate:initial.due_date,manualBlockReason:initial.manual_block_reason,
            predecessorIDs:initial.predecessor_ids,priority:1
        )
        var history = try store.activityLog(
            projectID:project.id,taskID:taskID,limit:100
        ).entries
        let priorityEvents = history.filter {
            $0.action == .priorityChanged &&
            $0.changedFields["priority"] == ActivityFieldChange(oldValue:"2",newValue:"1")
        }
        XCTAssertEqual(priorityEvents.count,1)

        let saved = try store.taskPlanning(taskID:taskID)
        _ = try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:saved.stage_id,
            startDate:saved.start_date,dueDate:saved.due_date,
            manualBlockReason:saved.manual_block_reason,
            predecessorIDs:saved.predecessor_ids,remainingMinutes:45,priority:1,
            teamAssignment:TaskTeamAssignment()
        )
        history = try store.activityLog(projectID:project.id,taskID:taskID,limit:100).entries
        let estimateEvents = history.filter {
            $0.changedFields["remainingMinutes"] == ActivityFieldChange(
                oldValue:"30",newValue:"45"
            )
        }
        XCTAssertEqual(estimateEvents.count,1)

        _ = try store.updateTaskPlanningAndTeam(
            projectID:project.id,taskID:taskID,stageID:saved.stage_id,
            startDate:saved.start_date,dueDate:saved.due_date,
            manualBlockReason:saved.manual_block_reason,
            predecessorIDs:saved.predecessor_ids,remainingMinutes:45,priority:1,
            teamAssignment:TaskTeamAssignment()
        )
        XCTAssertEqual(
            try store.activityLog(projectID:project.id,taskID:taskID,limit:100).entries
                .filter { $0.changedFields["remainingMinutes"] != nil }.count,
            estimateEvents.count,
            "Повтор идентичных настроек не должен создавать второе событие."
        )
    }

    func testRawTeamTargetKindsMapToStageAndNoteEntities() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Team targets")
        let stage = try store.addProjectStage(name:"Разработка",to:project.id)
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Решение",body:"Принято"),to:project.id
        )
        let member = try store.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)

        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.stage,targetID:stage.id,
            responsibility:.stageOwner,memberID:member.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.noteOwner,memberID:member.id
        )

        let entries = try store.activityLog(projectID:project.id,limit:100).entries
        XCTAssertEqual(entries.filter {
            $0.entityKind == .stage && $0.entityID == String(stage.id) &&
            $0.action == .assigneeChanged
        }.count,1)
        XCTAssertEqual(entries.filter {
            $0.entityKind == .note && $0.entityID == String(note.id) &&
            $0.action == .assigneeChanged
        }.count,1)
        XCTAssertFalse(entries.contains {
            $0.entityKind == .workspace &&
            ($0.entityID == String(stage.id) || $0.entityID == String(note.id))
        })
    }

    func testAutomaticParentReopenProducesOneParentStatusEvent() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Parent reopen")
        let parentID = try context.task(in:project,title:"Родитель")
        let childID = try store.addSubtask(
            TaskInput(title:"Подзадача",project:project.name),to:parentID
        )
        try store.setStatus(id:childID,status:"done")
        try store.setStatus(id:parentID,status:"done")

        try store.setStatus(id:childID,status:"todo")

        XCTAssertEqual(try store.task(id:parentID)?.status,"todo")
        let reopenEvents = try store.activityLog(
            projectID:project.id,taskID:parentID,limit:100
        ).entries.filter {
            $0.action == .statusChanged &&
            $0.changedFields["status"] == ActivityFieldChange(oldValue:"done",newValue:"todo")
        }
        XCTAssertEqual(reopenEvents.count,1)
    }

    func testRootProjectMoveLogsEveryInheritedChildInBothProjectFeedsOnce() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let source = try context.project("Source")
        let destination = try context.project("Destination")
        let parentID = try context.task(in:source,title:"Корневая")
        let firstChildID = try store.addSubtask(
            TaskInput(title:"Первая",project:source.name),to:parentID
        )
        let secondChildID = try store.addSubtask(
            TaskInput(title:"Вторая",project:source.name),to:parentID
        )

        var moved = try XCTUnwrap(store.task(id:parentID)).input
        moved.project = destination.name
        try store.updateTask(id:parentID,input:moved)

        for childID in [firstChildID,secondChildID] {
            XCTAssertEqual(try store.task(id:childID)?.project,destination.name)
            let sourceEvents = try store.activityLog(
                projectID:source.id,
                filter:ActivityLogFilter(actions:[.moved]),limit:100
            ).entries.filter { $0.entityKind == .task && $0.entityID == String(childID) }
            let destinationEvents = try store.activityLog(
                projectID:destination.id,
                filter:ActivityLogFilter(actions:[.moved]),limit:100
            ).entries.filter { $0.entityKind == .task && $0.entityID == String(childID) }
            XCTAssertEqual(sourceEvents.count,1)
            XCTAssertEqual(destinationEvents.count,1)
            XCTAssertNotNil(sourceEvents.first?.correlationID)
            XCTAssertEqual(sourceEvents.first?.correlationID,destinationEvents.first?.correlationID)
            XCTAssertEqual(sourceEvents.first?.changedFields["projectID"],ActivityFieldChange(
                oldValue:String(source.id),newValue:String(destination.id)
            ))
        }
    }

    func testDeletingStageLogsTaskAndNoteUnlinksWithSharedCorrelation() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Stage cascade")
        let stage = try store.addProjectStage(name:"Удаляемый",to:project.id)
        let taskID = try context.task(in:project)
        _ = try store.setTaskStage(taskID:taskID,stageID:stage.id)
        let note = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"Заметка этапа",body:"Контекст",stage_id:stage.id
            ),to:project.id
        )

        try store.deleteProjectStage(id:stage.id)

        XCTAssertNil(try store.taskPlanning(taskID:taskID).stage_id)
        XCTAssertNil(try XCTUnwrap(
            store.projectNotes(projectID:project.id).first(where:{ $0.id == note.id })
        ).stage_id)
        let entries = try store.activityLog(projectID:project.id,limit:200).entries
        let deletion = try XCTUnwrap(entries.first {
            $0.entityKind == .stage && $0.entityID == String(stage.id) && $0.action == .deleted
        })
        let taskUnlinks = entries.filter {
            $0.entityKind == .task && $0.entityID == String(taskID) &&
            $0.action == .stageChanged &&
            $0.changedFields["stageID"] == ActivityFieldChange(
                oldValue:String(stage.id),newValue:nil
            )
        }
        let noteUnlinks = entries.filter {
            $0.entityKind == .note && $0.entityID == String(note.id) &&
            $0.action == .stageChanged &&
            $0.changedFields["stageID"] == ActivityFieldChange(
                oldValue:String(stage.id),newValue:nil
            )
        }
        XCTAssertEqual(taskUnlinks.count,1)
        XCTAssertEqual(noteUnlinks.count,1)
        XCTAssertNotNil(deletion.correlationID)
        XCTAssertEqual(taskUnlinks.first?.correlationID,deletion.correlationID)
        XCTAssertEqual(noteUnlinks.first?.correlationID,deletion.correlationID)
    }
}
