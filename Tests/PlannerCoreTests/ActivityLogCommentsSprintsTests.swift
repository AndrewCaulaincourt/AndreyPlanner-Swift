import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogCommentsSprintsTests:XCTestCase {
    private func sprint(
        _ name:String,state:ProjectSprintState = .planned,
        goal:String = "",start:String = "",end:String = ""
    ) -> ProjectSprintInput {
        ProjectSprintInput(name:name,goal:goal,state:state,startDate:start,endDate:end)
    }

    func testCommentCRUDNoOpTaskHistoryAndTaskDeleteAuditNeverLeakBody() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Comments")
        let taskID = try context.task(in:project,title:"Commented task")
        let projectComment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Project context")
        )
        let secret = "SECRET-BODY-NEVER-IN-ACTIVITY"
        let taskComment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:secret,taskID:taskID)
        )
        XCTAssertNotEqual(projectComment.id,taskComment.id)

        let beforeNoOp = try store.projectActivity(
            projectID:project.id,
            filter:ActivityLogFilter(actions:[.commentAdded,.commentUpdated,.commentDeleted]),
            limit:200
        ).entries
        let unchanged = try store.updateProjectComment(id:taskComment.id,body:secret)
        XCTAssertEqual(unchanged.version,taskComment.version)
        XCTAssertEqual(try store.projectActivity(
            projectID:project.id,
            filter:ActivityLogFilter(actions:[.commentAdded,.commentUpdated,.commentDeleted]),
            limit:200
        ).entries,beforeNoOp)

        let updated = try store.updateProjectComment(
            id:taskComment.id,body:"Updated private discussion"
        )
        XCTAssertEqual(updated.version,taskComment.version + 1)
        try store.deleteProjectComment(id:projectComment.id)
        let taskHistory = try store.taskActivity(taskID:taskID,limit:200).entries
        XCTAssertEqual(
            taskHistory.filter { $0.entityKind == .comment }.map(\.action),
            [.commentUpdated,.commentAdded]
        )
        XCTAssertFalse(taskHistory.contains { $0.entityID == projectComment.id.storageValue })

        let sprint = try store.createProjectSprint(
            projectID:project.id,input:self.sprint("Deletion sprint")
        )
        _ = try store.setTaskSprint(taskID:taskID,sprintID:sprint.id)
        try store.deleteTask(id:taskID)
        let history = try store.projectActivity(projectID:project.id,limit:200).entries
        let deletionEvents = history.filter {
            $0.correlationID != nil &&
            ($0.action == .commentUpdated || $0.action == .sprintChanged || $0.action == .deleted)
        }
        XCTAssertTrue(deletionEvents.contains {
            $0.entityKind == .comment && $0.entityID == taskComment.id.storageValue &&
            $0.action == .commentUpdated
        })
        XCTAssertTrue(deletionEvents.contains {
            $0.entityKind == .task && $0.entityID == String(taskID) &&
            $0.action == .sprintChanged
        })
        XCTAssertEqual(Set(deletionEvents.compactMap(\.correlationID)).count,1)
        XCTAssertTrue(history.allSatisfy {
            !$0.changedFieldsJSON.contains(secret) &&
            !$0.changedFieldsJSON.contains("Updated private discussion")
        })
    }

    func testSprintLifecycleReorderAssignmentDeleteAndFoldedNames() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Sprints")
        let taskID = try context.task(in:project)
        let first = try store.createProjectSprint(
            projectID:project.id,
            input:sprint("Sprint",state:.active,goal:"Ship safely",start:"2026-10-01",end:"2026-10-14")
        )
        XCTAssertThrowsError(try store.createProjectSprint(
            projectID:project.id,input:sprint("Ｓｐｒｉｎｔ")
        ))
        let second = try store.createProjectSprint(
            projectID:project.id,input:sprint("Completed",state:.completed)
        )
        let third = try store.createProjectSprint(
            projectID:project.id,input:sprint("Backlog"),position:1
        )
        XCTAssertEqual(try store.projectSprints(projectID:project.id).map(\.id),[
            first.id,third.id,second.id
        ])
        let firstBeforeOrder = try XCTUnwrap(
            store.projectSprints(projectID:project.id).first { $0.id == first.id }
        )
        let reorderEventsBefore = try store.projectActivity(
            projectID:project.id,
            filter:ActivityLogFilter(actions:[.reordered],entityKinds:[.sprint]),limit:200
        ).entries
        try store.reorderProjectSprints(
            projectID:project.id,orderedIDs:[second.id,third.id,first.id]
        )
        let ordered = try store.projectSprints(projectID:project.id)
        XCTAssertEqual(ordered.map(\.id),[second.id,third.id,first.id])
        XCTAssertGreaterThan(try XCTUnwrap(ordered.first { $0.id == first.id }).version,
                             firstBeforeOrder.version)
        let allReorderEvents = try store.projectActivity(
            projectID:project.id,
            filter:ActivityLogFilter(actions:[.reordered],entityKinds:[.sprint]),limit:200
        ).entries
        let oldReorderIDs = Set(reorderEventsBefore.map(\.id))
        let reorderEvents = allReorderEvents.filter { !oldReorderIDs.contains($0.id) }
        XCTAssertEqual(Set(reorderEvents.compactMap(\.correlationID)).count,1)
        XCTAssertTrue(reorderEvents.allSatisfy {
            TeamEntityID(storageValue:$0.entityID ?? "") != nil
        })

        let archivedActive = try store.setProjectSprintArchived(id:first.id,isArchived:true)
        XCTAssertEqual(archivedActive.state,.archived)
        XCTAssertEqual(archivedActive.archivedPreviousState,.active)
        XCTAssertEqual(archivedActive.goal,"Ship safely")
        XCTAssertThrowsError(try store.setTaskSprint(taskID:taskID,sprintID:first.id))
        let restoredActive = try store.setProjectSprintArchived(id:first.id,isArchived:false)
        XCTAssertEqual(restoredActive.state,.active)
        XCTAssertNil(restoredActive.archivedPreviousState)
        XCTAssertEqual(restoredActive.goal,"Ship safely")
        XCTAssertEqual(restoredActive.startDate,"2026-10-01")

        let archivedCompleted = try store.setProjectSprintArchived(id:second.id,isArchived:true)
        XCTAssertEqual(archivedCompleted.archivedPreviousState,.completed)
        XCTAssertEqual(
            try store.setProjectSprintArchived(id:second.id,isArchived:false).state,.completed
        )

        let other = try context.project("Other sprint project")
        let foreign = try store.createProjectSprint(
            projectID:other.id,input:sprint("Foreign")
        )
        XCTAssertThrowsError(try store.setTaskSprint(taskID:taskID,sprintID:foreign.id))
        let assigned = try XCTUnwrap(store.setTaskSprint(taskID:taskID,sprintID:first.id))
        let beforeNoOp = try store.taskActivity(
            taskID:taskID,filter:ActivityLogFilter(actions:[.sprintChanged]),limit:200
        ).entries
        XCTAssertEqual(try store.setTaskSprint(taskID:taskID,sprintID:first.id),assigned)
        XCTAssertEqual(try store.taskActivity(
            taskID:taskID,filter:ActivityLogFilter(actions:[.sprintChanged]),limit:200
        ).entries,beforeNoOp)
        XCTAssertNil(try store.setTaskSprint(taskID:taskID,sprintID:nil))
        _ = try store.setTaskSprint(taskID:taskID,sprintID:first.id)
        try store.deleteProjectSprint(id:first.id)
        XCTAssertNil(try store.taskSprint(taskID:taskID))
        let deletion = try store.projectActivity(projectID:project.id,limit:200).entries
        let sprintDeleted = try XCTUnwrap(deletion.first {
            $0.entityKind == .sprint && $0.entityID == first.id.storageValue && $0.action == .deleted
        })
        let assignmentCleared = try XCTUnwrap(deletion.first {
            $0.entityKind == .task && $0.entityID == String(taskID) &&
            $0.action == .sprintChanged &&
            $0.changedFields["sprintID"]?.oldValue == first.id.storageValue &&
            $0.changedFields["sprintID"]?.newValue == nil
        })
        XCTAssertEqual(sprintDeleted.correlationID,assignmentCleared.correlationID)
        XCTAssertNotNil(sprintDeleted.correlationID)
    }

    func testPortableActivityPreservesInsertionOrderForSameTimestampBatch() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let source = sourceContext.store
        let project = try sourceContext.project("Portable activity order")
        let first = try source.createProjectSprint(
            projectID:project.id,input:sprint("First")
        )
        let second = try source.createProjectSprint(
            projectID:project.id,input:sprint("Second")
        )
        let third = try source.createProjectSprint(
            projectID:project.id,input:sprint("Third")
        )
        try source.reorderProjectSprints(
            projectID:project.id,orderedIDs:[third.id,first.id,second.id]
        )
        let newestFirst = try source.projectActivity(
            projectID:project.id,
            filter:ActivityLogFilter(actions:[.reordered],entityKinds:[.sprint]),limit:20
        ).entries
        let correlation = try XCTUnwrap(newestFirst.first?.correlationID)
        let batchNewestFirst = newestFirst.filter { $0.correlationID == correlation }
        XCTAssertEqual(batchNewestFirst.count,3)
        XCTAssertEqual(Set(batchNewestFirst.map(\.occurredAt)).count,1)
        let chronological = Array(batchNewestFirst.reversed())

        // Deliberately make lexical UUID order the reverse of insertion order.
        // A portable export sorted by UUID would now fail deterministically.
        let reverseLexicalIDs = [
            "ffffffff-ffff-4fff-8fff-fffffffffff3",
            "88888888-8888-4888-8888-888888888882",
            "00000000-0000-4000-8000-000000000001"
        ]
        for (event,id) in zip(chronological,reverseLexicalIDs) {
            try activityLogExecuteSQL(at:sourceContext.databaseURL,sql:"""
            UPDATE activity_log SET id='\(id)' WHERE id='\(event.id.storageValue)';
            """)
        }

        let expectedChanges = chronological.map(\.changedFieldsJSON)
        let occurredAt = try XCTUnwrap(chronological.first?.occurredAt)
        let record = try source.portableProjectRecord(projectID:project.id)
        let portableBatch = try XCTUnwrap(record.activity).filter {
            $0.action == .reordered && $0.entity_kind == .sprint &&
            $0.occurred_at == occurredAt
        }
        XCTAssertEqual(portableBatch.count,3)
        XCTAssertEqual(portableBatch.map(\.changed_fields_json),expectedChanges)

        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let imported = try destinationContext.store.importPortableProject(
            record,materialInputs:[:]
        )
        let importedNewestFirst = try destinationContext.store.projectActivity(
            projectID:imported.planning.project.id,
            filter:ActivityLogFilter(actions:[.reordered],entityKinds:[.sprint]),limit:20
        ).entries.filter { $0.occurredAt == occurredAt }
        XCTAssertEqual(importedNewestFirst.count,3)
        XCTAssertEqual(
            Array(importedNewestFirst.reversed()).map(\.changedFieldsJSON),expectedChanges
        )
    }

    func testCommentOrderSurvivesPortableImportAndDuplicateWithEqualTimestamps() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let source = sourceContext.store
        let project = try sourceContext.project("Stable comment order")
        let comments = try ["One","Two","Three"].map { body in
            try source.addProjectComment(
                projectID:project.id,input:ProjectCommentInput(body:body)
            )
        }
        let equalTimestamp = comments[0].createdAt
        let reverseLexicalIDs = [
            "ffffffff-ffff-4fff-8fff-fffffffffff3",
            "88888888-8888-4888-8888-888888888882",
            "00000000-0000-4000-8000-000000000001"
        ]
        for (comment,id) in zip(comments,reverseLexicalIDs) {
            try activityLogExecuteSQL(at:sourceContext.databaseURL,sql:"""
            UPDATE project_comments
            SET id='\(id)',created_at='\(equalTimestamp)',updated_at='\(equalTimestamp)'
            WHERE id='\(comment.id.storageValue)';
            UPDATE activity_log SET entity_id='\(id)'
            WHERE entity_kind='comment' AND entity_id='\(comment.id.storageValue)';
            """)
        }
        let expectedBodies = ["One","Two","Three"]
        XCTAssertEqual(try source.projectComments(projectID:project.id).map(\.body),expectedBodies)

        let record = try source.portableProjectRecord(projectID:project.id)
        XCTAssertEqual(try XCTUnwrap(record.comments).map(\.body),expectedBodies)
        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let imported = try destinationContext.store.importPortableProject(
            record,materialInputs:[:]
        )
        XCTAssertEqual(
            try destinationContext.store.projectComments(
                projectID:imported.planning.project.id
            ).map(\.body),expectedBodies
        )

        let duplicate = try source.duplicateProject(
            projectID:project.id,proposedName:"Stable comment order copy"
        )
        XCTAssertEqual(
            try source.projectComments(projectID:duplicate.planning.project.id).map(\.body),
            expectedBodies
        )
    }

    func testCommentAndSprintPermissionsFollowProjectRoles() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Permissions")
        let taskID = try context.task(in:project)
        let manager = try store.createTeamMember(input:TeamMemberInput(displayName:"Manager"))
        let member = try store.createTeamMember(input:TeamMemberInput(displayName:"Member"))
        let viewer = try store.createTeamMember(input:TeamMemberInput(displayName:"Viewer"))
        _ = try store.addProjectMember(projectID:project.id,memberID:manager.id,role:.manager)
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:viewer.id,role:.viewer)
        let sprint = try store.createProjectSprint(projectID:project.id,input:self.sprint("Allowed"))

        store.setAuthorizationPrincipal(.member(member.id))
        let comment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Member comment",taskID:taskID)
        )
        XCTAssertEqual(comment.authorMemberID,member.id)
        XCTAssertEqual(comment.authorDisplayName,"Member")
        XCTAssertNoThrow(try store.setTaskSprint(taskID:taskID,sprintID:sprint.id))
        XCTAssertThrowsError(try store.createProjectSprint(
            projectID:project.id,input:self.sprint("Member cannot manage")
        ))

        store.setAuthorizationPrincipal(.member(viewer.id))
        XCTAssertEqual(try store.taskComments(taskID:taskID).map(\.id),[comment.id])
        XCTAssertEqual(try store.projectSprints(projectID:project.id).count,1)
        XCTAssertThrowsError(try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Viewer write")
        ))
        XCTAssertThrowsError(try store.setTaskSprint(taskID:taskID,sprintID:nil))

        store.setAuthorizationPrincipal(.member(manager.id))
        XCTAssertNoThrow(try store.createProjectSprint(
            projectID:project.id,input:self.sprint("Manager sprint")
        ))
    }

    func testCrossProjectMovesClearSprintDetachCommentsAndRemainReopenable() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let source = try context.project("Move source")
        let destination = try context.project("Move destination")
        let sourceSprint = try store.createProjectSprint(
            projectID:source.id,input:sprint("Source sprint")
        )

        let rootTaskID = try context.task(in:source,title:"Root move")
        let rootComment = try store.addProjectComment(
            projectID:source.id,input:ProjectCommentInput(body:"Root context",taskID:rootTaskID)
        )
        _ = try store.setTaskSprint(taskID:rootTaskID,sprintID:sourceSprint.id)
        var moved = try XCTUnwrap(store.task(id:rootTaskID)).input
        moved.project = destination.name
        try store.updateTask(id:rootTaskID,input:moved)
        XCTAssertNil(try store.taskSprint(taskID:rootTaskID))
        XCTAssertEqual(try XCTUnwrap(
            store.projectComments(projectID:source.id).first { $0.id == rootComment.id }
        ).taskID,nil)

        let sourceParent = try context.task(in:source,title:"Source parent")
        let childID = try store.addSubtask(
            TaskInput(title:"Child move",project:source.name),to:sourceParent
        )
        let destinationParent = try context.task(in:destination,title:"Destination parent")
        let childComment = try store.addProjectComment(
            projectID:source.id,input:ProjectCommentInput(body:"Child context",taskID:childID)
        )
        _ = try store.setTaskSprint(taskID:childID,sprintID:sourceSprint.id)
        try store.moveSubtask(id:childID,to:destinationParent)
        XCTAssertNil(try store.taskSprint(taskID:childID))
        XCTAssertNil(try XCTUnwrap(
            store.projectComments(projectID:source.id).first { $0.id == childComment.id }
        ).taskID)

        for taskID in [rootTaskID,childID] {
            let sourceEvents = try store.projectActivity(
                projectID:source.id,
                filter:ActivityLogFilter(actions:[.sprintChanged]),limit:200
            ).entries.filter {
                $0.entityID == String(taskID) &&
                $0.changedFields["sprintID"]?.oldValue == sourceSprint.id.storageValue &&
                $0.changedFields["sprintID"]?.newValue == nil
            }
            let destinationEvents = try store.projectActivity(
                projectID:destination.id,
                filter:ActivityLogFilter(actions:[.sprintChanged]),limit:200
            ).entries.filter { $0.entityID == String(taskID) }
            XCTAssertEqual(sourceEvents.count,1)
            XCTAssertEqual(destinationEvents.count,1)
            XCTAssertEqual(sourceEvents.first?.correlationID,destinationEvents.first?.correlationID)
        }
        XCTAssertNoThrow(try PlannerStore(url:context.databaseURL,backupBeforeNative:false))
    }

    func testJSONV15RoundTripAndV14DefaultsPreserveCompatibility() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("JSON discussions")
        let taskID = try context.task(in:project,title:"JSON task")
        let comment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"JSON body",taskID:taskID)
        )
        let sprint = try store.createProjectSprint(
            projectID:project.id,input:self.sprint("JSON sprint",state:.active)
        )
        _ = try store.setTaskSprint(taskID:taskID,sprintID:sprint.id)
        let archivedSprint = try store.setProjectSprintArchived(id:sprint.id,isArchived:true)
        XCTAssertEqual(archivedSprint.archivedPreviousState,.active)
        let data = try store.exportJSON()
        var root = try activityLogJSONRoot(data)
        XCTAssertEqual(root["schema_version"] as? Int,16)

        let restored = try PlannerStore(
            url:context.directory.appendingPathComponent("json-v15.sqlite3"),
            backupBeforeNative:false
        )
        _ = try restored.replaceAllData(withJSON:data)
        XCTAssertEqual(try restored.projectComments(projectID:project.id).map(\.id),[comment.id])
        let restoredSprint = try XCTUnwrap(
            restored.projectSprints(projectID:project.id).first
        )
        XCTAssertEqual(restoredSprint.id,sprint.id)
        XCTAssertEqual(restoredSprint.state,.archived)
        XCTAssertEqual(restoredSprint.archivedPreviousState,.active)
        XCTAssertEqual(
            try restored.setProjectSprintArchived(id:sprint.id,isArchived:false).state,.active
        )
        XCTAssertEqual(try restored.taskSprint(taskID:taskID)?.sprintID,sprint.id)

        var maximumVersion = root
        var maximumComments = try XCTUnwrap(
            maximumVersion["project_comments"] as? [[String:Any]]
        )
        maximumComments[0]["version"] = Int64.max
        maximumVersion["project_comments"] = maximumComments
        let maximumData = try JSONSerialization.data(
            withJSONObject:maximumVersion,options:[.sortedKeys]
        )
        let maximumDestination = try PlannerStore(
            url:context.directory.appendingPathComponent("json-v15-maximum.sqlite3"),
            backupBeforeNative:false
        )
        XCTAssertThrowsError(try maximumDestination.replaceAllData(withJSON:maximumData))

        var nearLimit = root
        var nearComments = try XCTUnwrap(nearLimit["project_comments"] as? [[String:Any]])
        var nearSprints = try XCTUnwrap(nearLimit["project_sprints"] as? [[String:Any]])
        nearComments[0]["version"] = Int64.max - 1
        nearSprints[0]["version"] = Int64.max - 1
        nearLimit["project_comments"] = nearComments
        nearLimit["project_sprints"] = nearSprints
        let nearData = try JSONSerialization.data(withJSONObject:nearLimit,options:[.sortedKeys])
        let nearStore = try PlannerStore(
            url:context.directory.appendingPathComponent("json-v15-near-limit.sqlite3"),
            backupBeforeNative:false
        )
        _ = try nearStore.replaceAllData(withJSON:nearData)
        XCTAssertThrowsError(try nearStore.updateProjectComment(
            id:comment.id,body:"Must not overflow"
        ))
        var changedSprintInput = try XCTUnwrap(
            nearStore.projectSprints(projectID:project.id).first
        ).input
        changedSprintInput.goal = "Must not overflow"
        XCTAssertThrowsError(try nearStore.updateProjectSprint(
            id:sprint.id,input:changedSprintInput
        ))
        XCTAssertEqual(
            try nearStore.projectComments(projectID:project.id).first?.version,Int64.max - 1
        )
        XCTAssertEqual(
            try nearStore.projectSprints(projectID:project.id).first?.version,Int64.max - 1
        )

        root["schema_version"] = 14
        root.removeValue(forKey:"project_comments")
        root.removeValue(forKey:"project_discussion_states")
        root.removeValue(forKey:"project_sprints")
        root.removeValue(forKey:"task_sprint_assignments")
        if let events = root["activity_log"] as? [[String:Any]] {
            root["activity_log"] = events.filter {
                !["comment","sprint"].contains($0["entity_kind"] as? String ?? "") &&
                ($0["activity_action"] as? String) != ActivityLogAction.sprintChanged.rawValue
            }
        }
        let legacyData = try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])
        let legacy = try PlannerStore(
            url:context.directory.appendingPathComponent("json-v14.sqlite3"),
            backupBeforeNative:false
        )
        _ = try legacy.replaceAllData(withJSON:legacyData)
        XCTAssertTrue(try legacy.projectComments(projectID:project.id).isEmpty)
        XCTAssertTrue(try legacy.projectSprints(projectID:project.id).isEmpty)
        XCTAssertNil(try legacy.taskSprint(taskID:taskID))
        XCTAssertEqual(try activityLogJSONRoot(legacy.exportJSON())["schema_version"] as? Int,16)
    }

    func testPortableV4AndDuplicateRemapCommentsSprintsAndLegacyV3StaysReadable() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let source = sourceContext.store
        let project = try sourceContext.project("Portable discussions")
        let taskID = try sourceContext.task(in:project,title:"Portable task")
        let comment = try source.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Portable body",taskID:taskID)
        )
        let revisedComment = try source.updateProjectComment(
            id:comment.id,body:"Portable body revised"
        )
        let sprint = try source.createProjectSprint(
            projectID:project.id,input:self.sprint("Portable sprint",state:.active)
        )
        _ = try source.updateProjectSprint(
            id:sprint.id,input:self.sprint(
                "Portable sprint",state:.active,goal:"Portable goal"
            )
        )
        _ = try source.setTaskSprint(taskID:taskID,sprintID:sprint.id)
        let sourceArchivedSprint = try source.setProjectSprintArchived(
            id:sprint.id,isArchived:true
        )
        XCTAssertEqual(sourceArchivedSprint.archivedPreviousState,.active)
        let record = try source.portableProjectRecord(projectID:project.id)
        XCTAssertEqual(record.comments?.count,1)
        XCTAssertEqual(record.sprints?.count,1)
        XCTAssertEqual(record.sprint_assignments?.count,1)
        XCTAssertNoThrow(try record.validated())
        XCTAssertTrue(activityFieldKeyLooksLikeIdentifier("task_id"))
        XCTAssertTrue(activityFieldKeyLooksLikeIdentifier("taskId"))
        XCTAssertTrue(activityFieldKeyLooksLikeIdentifier("taskid"))
        XCTAssertFalse(activityFieldKeyLooksLikeIdentifier("invalid"))
        XCTAssertFalse(activityChangesAreSanitized([
            "body":ActivityFieldChange(newValue:"private body")
        ]))
        XCTAssertFalse(activityChangesAreSanitized([
            "body_changed":ActivityFieldChange(newValue:"private body")
        ]))
        XCTAssertTrue(activityChangesAreSanitized([
            "body_changed":ActivityFieldChange(oldValue:"false",newValue:"true")
        ]))

        var forgedEntity = record
        let forgedIndex = try XCTUnwrap(forgedEntity.activity?.firstIndex {
            $0.entity_kind == .comment && $0.entity_ref != nil
        })
        forgedEntity.activity?[forgedIndex].entity_ref = nil
        forgedEntity.activity?[forgedIndex].entity_key = TeamEntityID().storageValue
        XCTAssertThrowsError(try forgedEntity.validated())

        var forgedSystemActor = record
        let systemActorIndex = try XCTUnwrap(forgedSystemActor.activity?.firstIndex {
            $0.actor_kind != .member
        })
        forgedSystemActor.activity?[systemActorIndex].actor_kind = .system
        forgedSystemActor.activity?[systemActorIndex].actor_member_ref = nil
        XCTAssertThrowsError(try forgedSystemActor.validated())

        var forgedIdentifier = record
        let changedFieldsEncoder = JSONEncoder()
        changedFieldsEncoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        forgedIdentifier.activity?[0].changed_fields_json = String(
            decoding:try changedFieldsEncoder.encode([
                "taskid":ActivityFieldChange(newValue:"42")
            ]),as:UTF8.self
        )
        XCTAssertThrowsError(try forgedIdentifier.validated())

        var forgedContent = record
        forgedContent.activity?[0].changed_fields_json = String(
            decoding:try changedFieldsEncoder.encode([
                "body_changed":ActivityFieldChange(newValue:"private body")
            ]),as:UTF8.self
        )
        XCTAssertThrowsError(try forgedContent.validated())

        let localEvent = try XCTUnwrap(try source.projectActivity(
            projectID:project.id,limit:200
        ).entries.last)
        try activityLogExecuteSQL(at:sourceContext.databaseURL,sql:"""
        UPDATE activity_log
        SET changed_fields_json='{"taskid":{"newValue":"42"}}'
        WHERE id='\(localEvent.id.storageValue)';
        """)
        let redactedRecord = try source.portableProjectRecord(projectID:project.id)
        let redactedEvent = try XCTUnwrap(redactedRecord.activity?.first {
            $0.changed_fields_json.contains("\"taskid\"")
        })
        let redactedChanges = try JSONDecoder().decode(
            [String:ActivityFieldChange].self,
            from:Data(redactedEvent.changed_fields_json.utf8)
        )
        XCTAssertEqual(redactedChanges["taskid"]?.newValue,"[non-portable-identifier]")

        var noncanonical = record
        noncanonical.comments?[0].created_at = "2026-09-27T12:00:00+00:00"
        noncanonical.comments?[0].updated_at = "2026-09-27T12:00:00+00:00"
        XCTAssertThrowsError(try noncanonical.validated())
        var maximumVersionRecord = record
        maximumVersionRecord.comments?[0].version = Int64.max
        XCTAssertThrowsError(try maximumVersionRecord.validated())
        maximumVersionRecord = record
        maximumVersionRecord.sprints?[0].version = Int64.max
        XCTAssertThrowsError(try maximumVersionRecord.validated())

        let completeManifest = PortableProjectArchiveManifest(
            record:record,material_payloads:[]
        )
        XCTAssertEqual(completeManifest.record.comments?.count,1)
        var incompleteObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with:JSONEncoder().encode(completeManifest)
            ) as? [String:Any]
        )
        var incompleteRecord = try XCTUnwrap(incompleteObject["record"] as? [String:Any])
        incompleteRecord.removeValue(forKey:"comments")
        incompleteObject["record"] = incompleteRecord
        let incompleteData = try JSONSerialization.data(
            withJSONObject:incompleteObject,options:[.sortedKeys]
        )
        let decodedIncomplete = try JSONDecoder().decode(
            PortableProjectArchiveManifest.self,from:incompleteData
        )
        XCTAssertThrowsError(try decodedIncomplete.validated())

        for missingKey in ["team","activity"] {
            var malformed = try XCTUnwrap(
                JSONSerialization.jsonObject(
                    with:JSONEncoder().encode(completeManifest)
                ) as? [String:Any]
            )
            var malformedRecord = try XCTUnwrap(malformed["record"] as? [String:Any])
            malformedRecord.removeValue(forKey:missingKey)
            malformed["record"] = malformedRecord
            let malformedData = try JSONSerialization.data(
                withJSONObject:malformed,options:[.sortedKeys]
            )
            XCTAssertThrowsError(try JSONDecoder().decode(
                PortableProjectArchiveManifest.self,from:malformedData
            ).validated())
        }

        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let imported = try destinationContext.store.importPortableProject(
            record,materialInputs:[:]
        )
        let importedProjectID = imported.planning.project.id
        let importedTaskID = try XCTUnwrap(imported.planning.tasks.first?.id)
        let importedComment = try XCTUnwrap(
            destinationContext.store.projectComments(projectID:importedProjectID).first
        )
        let importedSprint = try XCTUnwrap(
            destinationContext.store.projectSprints(projectID:importedProjectID).first
        )
        XCTAssertNotEqual(importedComment.id,comment.id)
        XCTAssertNotEqual(importedSprint.id,sprint.id)
        XCTAssertEqual(importedComment.taskID,importedTaskID)
        XCTAssertEqual(importedComment.version,revisedComment.version)
        XCTAssertEqual(importedSprint.state,.archived)
        XCTAssertEqual(importedSprint.archivedPreviousState,.active)
        XCTAssertEqual(try destinationContext.store.taskSprint(taskID:importedTaskID)?.sprintID,
                       importedSprint.id)
        XCTAssertEqual(
            try destinationContext.store.setProjectSprintArchived(
                id:importedSprint.id,isArchived:false
            ).state,.active
        )

        let duplicate = try source.duplicateProject(
            projectID:project.id,proposedName:"Portable discussions copy"
        )
        let duplicateProjectID = duplicate.planning.project.id
        let duplicateTaskID = try XCTUnwrap(duplicate.planning.tasks.first?.id)
        let duplicateComment = try XCTUnwrap(
            source.projectComments(projectID:duplicateProjectID).first
        )
        let duplicateSprint = try XCTUnwrap(
            source.projectSprints(projectID:duplicateProjectID).first
        )
        XCTAssertNotEqual(duplicateComment.id,comment.id)
        XCTAssertNotEqual(duplicateSprint.id,sprint.id)
        XCTAssertEqual(duplicateComment.taskID,duplicateTaskID)
        XCTAssertEqual(duplicateComment.version,1)
        XCTAssertEqual(duplicateSprint.version,1)
        XCTAssertEqual(duplicateComment.createdAt,duplicate.planning.project.created_at)
        XCTAssertEqual(duplicateComment.updatedAt,duplicate.planning.project.created_at)
        XCTAssertEqual(duplicateSprint.createdAt,duplicate.planning.project.created_at)
        XCTAssertEqual(duplicateSprint.updatedAt,duplicate.planning.project.created_at)
        let duplicateAssignment = try XCTUnwrap(source.taskSprint(taskID:duplicateTaskID))
        XCTAssertEqual(duplicateAssignment.sprintID,duplicateSprint.id)
        XCTAssertEqual(duplicateAssignment.createdAt,duplicate.planning.project.created_at)
        XCTAssertEqual(duplicateAssignment.updatedAt,duplicate.planning.project.created_at)
        XCTAssertEqual(duplicateSprint.archivedPreviousState,.active)
        XCTAssertEqual(
            try source.setProjectSprintArchived(id:duplicateSprint.id,isArchived:false).state,.active
        )

        var legacyRecord = record
        legacyRecord.comments = nil
        legacyRecord.sprints = nil
        legacyRecord.sprint_assignments = nil
        let legacyEvents = legacyRecord.activity?.filter {
            ![.comment,.sprint].contains($0.entity_kind) && $0.action != .sprintChanged
        }
        let oldCorrelations = Array(Set(legacyEvents?.compactMap(\.correlation_ref) ?? [])).sorted()
        let correlationMap = Dictionary(uniqueKeysWithValues:
            oldCorrelations.enumerated().map { ($0.element,$0.offset + 1) }
        )
        legacyRecord.activity = legacyEvents?.enumerated().map { offset,event in
            var value = event
            value.ref = offset + 1
            value.correlation_ref = event.correlation_ref.flatMap { correlationMap[$0] }
            return value
        }
        var legacyManifest = PortableProjectArchiveManifest(
            exported_at:PlannerClock.now(),record:legacyRecord,material_payloads:[]
        )
        legacyManifest.format_version = 3
        legacyManifest.record.comments = nil
        legacyManifest.record.sprints = nil
        legacyManifest.record.sprint_assignments = nil
        XCTAssertNoThrow(try legacyManifest.validated())
    }

    func testPortableFormerMemberKeepsHumanAuthorshipWithoutRestoringAccess() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Former actor source")
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Owner"))
        let author = try store.createTeamMember(input:TeamMemberInput(displayName:"Former author"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:author.id,role:.member)
        store.setAuthorizationPrincipal(.member(author.id))
        let comment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Historical authorship")
        )
        store.setAuthorizationPrincipal(.localAdministrator)
        _ = try store.removeProjectMember(projectID:project.id,memberID:author.id)

        let record = try store.portableProjectRecord(projectID:project.id)
        let team = try XCTUnwrap(record.team)
        let former = try XCTUnwrap(team.members.first {
            $0.source_member_id == author.id
        })
        XCTAssertEqual(former.is_former_member,true)
        XCTAssertEqual(former.source_role,.viewer)
        XCTAssertFalse(team.assignments.contains { $0.member_ref == former.ref })
        XCTAssertTrue(try XCTUnwrap(record.activity).contains {
            $0.action == .commentAdded && $0.actor_kind == .member &&
            $0.actor_member_ref == former.ref
        })

        let choices = try Dictionary(uniqueKeysWithValues:team.members.map { member in
            (member.ref,PortableProjectTeamMemberImportChoice.existing(
                try XCTUnwrap(member.source_member_id)
            ))
        })
        let imported = try store.importPortableProject(
            record,materialInputs:[:],proposedName:"Former actor imported",
            teamResolution:PortableProjectTeamImportResolution(
                destination_workspace_id:try XCTUnwrap(team.source_workspace_id),
                member_choices:choices
            )
        )
        let importedProjectID = imported.planning.project.id
        let directory = try store.teamDirectory()
        let importedMembership = try XCTUnwrap(directory.memberships.first {
            $0.projectID == importedProjectID && $0.memberID == author.id
        })
        XCTAssertTrue(importedMembership.metadata.isArchived)
        let importedComment = try XCTUnwrap(
            store.projectComments(projectID:importedProjectID).first
        )
        XCTAssertNotEqual(importedComment.id,comment.id)
        XCTAssertEqual(importedComment.authorMemberID,author.id)
        XCTAssertTrue(try store.projectActivity(
            projectID:importedProjectID,limit:200
        ).entries.contains {
            $0.action == .commentAdded && $0.actorKind == .member &&
            $0.actorMemberID == author.id
        })
    }

    func testJSONRejectsProjectScopedAuthorsWithoutMembership() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let target = try context.project("Target project")
        let other = try context.project("Other project")
        _ = try store.addProjectComment(
            projectID:target.id,input:ProjectCommentInput(body:"Target comment")
        )
        let outsider = try store.createTeamMember(input:TeamMemberInput(displayName:"Outsider"))
        _ = try store.addProjectMember(projectID:other.id,memberID:outsider.id,role:.owner)
        let original = try activityLogJSONRoot(store.exportJSON())

        var forgedComment = original
        var comments = try XCTUnwrap(forgedComment["project_comments"] as? [[String:Any]])
        let commentIndex = try XCTUnwrap(comments.firstIndex {
            $0["project_id"] as? Int64 == target.id || $0["project_id"] as? Int == Int(target.id)
        })
        comments[commentIndex]["author_member_id"] = outsider.id.storageValue
        comments[commentIndex]["author_display_name"] = outsider.displayName
        forgedComment["project_comments"] = comments
        let forgedCommentData = try JSONSerialization.data(
            withJSONObject:forgedComment,options:[.sortedKeys]
        )
        let commentDestination = try PlannerStore(
            url:context.directory.appendingPathComponent("forged-comment.sqlite3"),
            backupBeforeNative:false
        )
        XCTAssertThrowsError(try commentDestination.replaceAllData(withJSON:forgedCommentData))

        var forgedActivity = original
        var activity = try XCTUnwrap(forgedActivity["activity_log"] as? [[String:Any]])
        let eventIndex = try XCTUnwrap(activity.firstIndex {
            ($0["project_id"] as? Int64 == target.id ||
             $0["project_id"] as? Int == Int(target.id)) &&
            ($0["authorization_action"] as? String) ==
                ProjectAuthorizationAction.editProjectContent.rawValue
        })
        activity[eventIndex]["actor_member_id"] = outsider.id.storageValue
        activity[eventIndex]["actor_display_name"] = outsider.displayName
        activity[eventIndex]["actor_kind"] = ProjectAuditActorKind.member.rawValue
        forgedActivity["activity_log"] = activity
        let forgedActivityData = try JSONSerialization.data(
            withJSONObject:forgedActivity,options:[.sortedKeys]
        )
        let activityDestination = try PlannerStore(
            url:context.directory.appendingPathComponent("forged-activity.sqlite3"),
            backupBeforeNative:false
        )
        XCTAssertThrowsError(try activityDestination.replaceAllData(withJSON:forgedActivityData))

        var forgedSystemActivity = original
        var systemActivity = try XCTUnwrap(
            forgedSystemActivity["activity_log"] as? [[String:Any]]
        )
        systemActivity[eventIndex]["actor_member_id"] = NSNull()
        systemActivity[eventIndex]["actor_kind"] = ProjectAuditActorKind.system.rawValue
        forgedSystemActivity["activity_log"] = systemActivity
        let forgedSystemData = try JSONSerialization.data(
            withJSONObject:forgedSystemActivity,options:[.sortedKeys]
        )
        let systemDestination = try PlannerStore(
            url:context.directory.appendingPathComponent("forged-system-activity.sqlite3"),
            backupBeforeNative:false
        )
        XCTAssertThrowsError(try systemDestination.replaceAllData(withJSON:forgedSystemData))

        var forgedBody = original
        var bodyActivity = try XCTUnwrap(forgedBody["activity_log"] as? [[String:Any]])
        bodyActivity[eventIndex]["changed_fields_json"] =
            "{\"body_changed\":{\"newValue\":\"private body\"}}"
        forgedBody["activity_log"] = bodyActivity
        let forgedBodyData = try JSONSerialization.data(
            withJSONObject:forgedBody,options:[.sortedKeys]
        )
        let bodyDestination = try PlannerStore(
            url:context.directory.appendingPathComponent("forged-body.sqlite3"),
            backupBeforeNative:false
        )
        XCTAssertThrowsError(try bodyDestination.replaceAllData(withJSON:forgedBodyData))
    }

    func testDirectV14ToV15MigrationBacksUpIsIdempotentAndRollsBackOnMarkerFailure() throws {
        func prepareV14(at url:URL) throws {
            var store:PlannerStore? = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try store?.createProject(input:ProjectInput(name:"Legacy v14"))
            store = nil
            try activityLogExecuteSQL(at:url,sql:"""
            DROP TABLE project_discussion_states;
            DROP TABLE project_comments;
            DROP TABLE task_sprint_assignments;
            DROP TABLE project_sprints;
            PRAGMA user_version=14;
            """)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "andreyplanner-v15-migration-\(UUID().uuidString)",isDirectory:true
        )
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("planner.sqlite3")
        try prepareV14(at:url)
        let legacyActivityDDL = try XCTUnwrap(activityLogScalar(
            at:url,sql:"SELECT sql FROM sqlite_master WHERE type='table' AND name='activity_log'"
        ))
        // v14 intentionally reserved this vocabulary before the underlying
        // comment/sprint entities existed. v15 relies on that compatibility
        // promise and therefore does not rebuild the activity table.
        for reserved in [
            "'sprint'","'comment'","'sprintChanged'",
            "'commentAdded'","'commentUpdated'","'commentDeleted'"
        ] {
            XCTAssertTrue(legacyActivityDDL.contains(reserved),reserved)
        }
        var migrated:PlannerStore? = try PlannerStore(url:url,backupBeforeNative:false)
        let backup = try XCTUnwrap(migrated?.initialBackupURL)
        XCTAssertEqual(try activityLogScalar(at:backup,sql:"PRAGMA user_version"),"14")
        XCTAssertEqual(try activityLogScalar(at:url,sql:"PRAGMA user_version"),"16")
        for table in ["project_comments","project_discussion_states","project_sprints","task_sprint_assignments"] {
            XCTAssertEqual(try activityLogScalar(
                at:url,sql:"SELECT count(*) FROM sqlite_master WHERE type='table' AND name='\(table)'"
            ),"1")
        }
        let migratedStore = try XCTUnwrap(migrated)
        let migratedProject = try migratedStore.createProject(
            input:ProjectInput(name:"Migrated v15 features")
        ).project
        let migratedTaskID = try migratedStore.addTask(
            TaskInput(title:"Migrated task",project:migratedProject.name)
        )
        XCTAssertNoThrow(try migratedStore.addProjectComment(
            projectID:migratedProject.id,
            input:ProjectCommentInput(body:"Works after v14 migration",taskID:migratedTaskID)
        ))
        let migratedSprint = try migratedStore.createProjectSprint(
            projectID:migratedProject.id,input:sprint("Migrated sprint")
        )
        XCTAssertNoThrow(try migratedStore.setTaskSprint(
            taskID:migratedTaskID,sprintID:migratedSprint.id
        ))
        let migratedActions = try migratedStore.projectActivity(
            projectID:migratedProject.id,limit:100
        ).entries.map(\.action)
        XCTAssertTrue(migratedActions.contains(.commentAdded))
        XCTAssertTrue(migratedActions.contains(.sprintChanged))
        migrated = nil
        XCTAssertNil(try PlannerStore(url:url,backupBeforeNative:false).initialBackupURL)

        let rollbackDirectory = directory.appendingPathComponent("rollback",isDirectory:true)
        try FileManager.default.createDirectory(at:rollbackDirectory,withIntermediateDirectories:false)
        let rollbackURL = rollbackDirectory.appendingPathComponent("planner.sqlite3")
        try prepareV14(at:rollbackURL)
        try FileManager.default.createDirectory(
            at:rollbackDirectory.appendingPathComponent(".native-v16-initialized"),
            withIntermediateDirectories:false
        )
        XCTAssertThrowsError(try PlannerStore(url:rollbackURL,backupBeforeNative:true))
        XCTAssertEqual(try activityLogScalar(at:rollbackURL,sql:"PRAGMA user_version"),"14")
        XCTAssertNil(try activityLogScalar(
            at:rollbackURL,
            sql:"SELECT name FROM sqlite_master WHERE type='table' AND name='project_sprints'"
        ))
    }
}
