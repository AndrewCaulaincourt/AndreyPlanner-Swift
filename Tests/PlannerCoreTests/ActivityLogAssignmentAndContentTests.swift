import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogAssignmentAndContentTests:XCTestCase {
    private let marker = ActivityFieldChange(oldValue:"false",newValue:"true")

    private func correlatedTransferEntries(
        store:PlannerStore,sourceID:TeamEntityID
    ) throws -> [ActivityLogEntry] {
        let all = try store.activityLog(limit:200).entries
        let workspace = try XCTUnwrap(all.first {
            $0.projectID == nil && $0.entityKind == .teamMember &&
            $0.entityID == sourceID.storageValue && $0.correlationID != nil
        })
        return all.filter { $0.correlationID == workspace.correlationID }
    }

    func testTransferAssignmentsAuditsEveryChangedResponsibilityOnceWithOneCorrelation() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Transfer audit")
        let source = try store.createTeamMember(
            input:TeamMemberInput(displayName:"Источник")
        )
        let destination = try store.createTeamMember(
            input:TeamMemberInput(displayName:"Получатель")
        )
        _ = try store.addProjectMember(projectID:project.id,memberID:source.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:destination.id,role:.member)
        let stage = try store.addProjectStage(name:"Этап",to:project.id)
        let taskID = try context.task(in:project,title:"Передаваемая задача")
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Встреча",body:"Итог",kind:.meeting),to:project.id
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.stage,targetID:stage.id,
            responsibility:.stageOwner,memberID:source.id
        )
        _ = try store.setTaskTeamAssignment(
            projectID:project.id,taskID:taskID,
            assignment:TaskTeamAssignment(
                primaryAssigneeID:source.id,
                collaboratorIDs:[destination.id],watcherIDs:[source.id]
            )
        )
        _ = try store.setTeamAssignment(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.noteOwner,memberID:source.id
        )
        _ = try store.setTeamParticipants(
            projectID:project.id,targetKind:.note,targetID:note.id,
            responsibility:.meetingParticipant,memberIDs:[source.id,destination.id]
        )

        _ = try store.transferTeamMemberAssignments(from:source.id,to:destination.id)

        let correlated = try correlatedTransferEntries(store:store,sourceID:source.id)
        let workspace = try XCTUnwrap(correlated.first { $0.projectID == nil })
        XCTAssertEqual(workspace.authorizationAction,.manageWorkspaceMembers)
        XCTAssertEqual(correlated.filter { $0.projectID == nil }.count,1)
        let projectEntries = correlated.filter { $0.projectID == project.id }
        XCTAssertEqual(projectEntries.count,7)
        XCTAssertEqual(Set(projectEntries.compactMap {
            $0.changedFields["responsibility"]?.newValue
        }),Set([
            TeamResponsibilityKind.projectOwner.rawValue,
            TeamResponsibilityKind.stageOwner.rawValue,
            TeamResponsibilityKind.primaryAssignee.rawValue,
            TeamResponsibilityKind.collaborator.rawValue,
            TeamResponsibilityKind.watcher.rawValue,
            TeamResponsibilityKind.noteOwner.rawValue,
            TeamResponsibilityKind.meetingParticipant.rawValue
        ]))
        XCTAssertEqual(projectEntries.filter {
            $0.changedFields["responsibility"]?.newValue ==
                TeamResponsibilityKind.projectOwner.rawValue &&
            $0.authorizationAction == .manageProjectOwnership &&
            $0.action == .ownershipChanged && $0.entityKind == .project
        }.count,1)
        XCTAssertEqual(projectEntries.filter {
            $0.entityKind == .task && $0.entityID == String(taskID) &&
            $0.authorizationAction == .manageTaskAssignments &&
            $0.action == .assigneeChanged
        }.count,3)
        XCTAssertTrue(projectEntries.allSatisfy {
            $0.changedFields["memberIDs"] != nil && $0.correlationID == workspace.correlationID
        })
        let collaborator = try XCTUnwrap(projectEntries.first {
            $0.changedFields["responsibility"]?.newValue ==
                TeamResponsibilityKind.collaborator.rawValue
        })
        XCTAssertEqual(collaborator.changedFields["memberIDs"],ActivityFieldChange(
            oldValue:destination.id.storageValue,newValue:""
        ))

        let countBeforeNoOp = try store.activityLog(limit:200).entries.count
        _ = try store.transferTeamMemberAssignments(from:source.id,to:destination.id)
        XCTAssertEqual(try store.activityLog(limit:200).entries.count,countBeforeNoOp)
    }

    func testMergeAssignmentsUsesOneCorrelationAndDoesNotDuplicateTaskDeltas() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Merge audit")
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Владелец"))
        let source = try store.createTeamMember(input:TeamMemberInput(displayName:"Дубликат"))
        let survivor = try store.createTeamMember(input:TeamMemberInput(displayName:"Основной"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:source.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:survivor.id,role:.member)
        let taskID = try context.task(in:project,title:"Merge task")
        _ = try store.setTaskTeamAssignment(
            projectID:project.id,taskID:taskID,
            assignment:TaskTeamAssignment(
                primaryAssigneeID:source.id,collaboratorIDs:[survivor.id]
            )
        )

        _ = try store.mergeTeamMembers(from:source.id,into:survivor.id)

        let correlated = try correlatedTransferEntries(store:store,sourceID:source.id)
        let workspace = try XCTUnwrap(correlated.first { $0.projectID == nil })
        let taskEntries = correlated.filter {
            $0.projectID == project.id && $0.entityKind == .task &&
            $0.entityID == String(taskID)
        }
        XCTAssertEqual(taskEntries.count,2)
        XCTAssertEqual(Set(taskEntries.compactMap {
            $0.changedFields["responsibility"]?.newValue
        }),Set([
            TeamResponsibilityKind.primaryAssignee.rawValue,
            TeamResponsibilityKind.collaborator.rawValue
        ]))
        XCTAssertTrue(taskEntries.allSatisfy {
            $0.authorizationAction == .manageTaskAssignments &&
            $0.action == .assigneeChanged && $0.correlationID == workspace.correlationID
        })
    }

    func testEditedContentUsesBooleanMarkersAndNeverCopiesUserText() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        var project = try context.project("Marker project")
        let taskID = try context.task(in:project,title:"Old private task title")
        let stage = try store.createProjectStage(
            input:ProjectStageInput(name:"Old private stage",goal:"Old stage goal"),
            to:project.id
        )
        let note = try store.addProjectNote(
            input:ProjectNoteInput(title:"Old private note",body:"Old private body"),
            to:project.id
        )
        let material = try XCTUnwrap(store.addProjectMaterials([
            ProjectMaterialInput(
                display_name:"old-private.pdf",content_type:"application/pdf",byte_size:1,
                bookmark_data:Data([1]),last_known_path:"/private/old-private.pdf",
                file_identity:"old-private-identity"
            )
        ],to:project.id).first)

        var task = try XCTUnwrap(store.task(id:taskID)).input
        task.title = "New private task title"
        task.result = "New private task result"
        try store.updateTask(id:taskID,input:task)

        var projectInput = project.input
        projectInput.goal = "New private project goal"
        projectInput.definition_of_done = "New private project completion rule"
        projectInput.accent = .purple
        project = try store.updateProject(id:project.id,input:projectInput).project

        var stageInput = stage.input
        stageInput.name = "New private stage title"
        stageInput.goal = "New private stage goal"
        let updatedStage = try store.updateProjectStage(id:stage.id,input:stageInput)

        var noteInput = note.input
        noteInput.title = "New private note title"
        noteInput.body = "New private note body"
        noteInput.mitigation = "New private mitigation"
        let updatedNote = try store.updateProjectNote(id:note.id,input:noteInput)

        let updatedMaterial = try store.refreshProjectMaterial(
            id:material.id,input:ProjectMaterialInput(
                display_name:"new-private.pdf",content_type:"application/octet-stream",byte_size:2,
                bookmark_data:Data([2]),last_known_path:"/private/new-private.pdf",
                file_identity:"new-private-identity"
            )
        )

        let events = try store.activityLog(projectID:project.id,limit:200).entries
        let taskEvent = try XCTUnwrap(events.first {
            $0.entityKind == .task && $0.entityID == String(taskID) &&
            $0.changedFields["titleChanged"] != nil
        })
        XCTAssertEqual(taskEvent.changedFields["titleChanged"],marker)
        XCTAssertEqual(taskEvent.changedFields["resultChanged"],marker)

        let projectEvent = try XCTUnwrap(events.first {
            $0.entityKind == .project && $0.entityID == String(project.id) &&
            $0.changedFields["goalChanged"] != nil
        })
        XCTAssertEqual(projectEvent.changedFields["definitionOfDoneChanged"],marker)
        XCTAssertEqual(projectEvent.changedFields["accentChanged"],marker)

        let stageEvent = try XCTUnwrap(events.first {
            $0.entityKind == .stage && $0.entityID == String(updatedStage.id) &&
            $0.changedFields["nameChanged"] != nil
        })
        XCTAssertEqual(stageEvent.changedFields["goalChanged"],marker)

        let noteEvent = try XCTUnwrap(events.first {
            $0.entityKind == .note && $0.entityID == String(updatedNote.id) &&
            $0.changedFields["titleChanged"] != nil
        })
        XCTAssertEqual(noteEvent.changedFields["bodyChanged"],marker)
        XCTAssertEqual(noteEvent.changedFields["mitigationChanged"],marker)

        let materialEvent = try XCTUnwrap(events.first {
            $0.entityKind == .material && $0.entityID == String(updatedMaterial.id) &&
            $0.action == .materialUpdated
        })
        for field in [
            "displayNameChanged","contentTypeChanged","byteSizeChanged",
            "accessReferenceChanged","lastKnownLocationChanged","fileIdentityChanged"
        ] {
            XCTAssertEqual(materialEvent.changedFields[field],marker,field)
        }

        let encoded = String(decoding:try JSONEncoder().encode(events),as:UTF8.self)
        for forbidden in [
            task.title,task.result,project.goal,project.definition_of_done,
            updatedStage.name,updatedStage.goal,updatedNote.title,updatedNote.body,
            updatedNote.mitigation,updatedMaterial.display_name,
            updatedMaterial.last_known_path,updatedMaterial.file_identity
        ] {
            XCTAssertFalse(encoded.contains(forbidden),forbidden)
        }

        let countBeforeNoOps = events.count
        try store.updateTask(id:taskID,input:task)
        _ = try store.updateProject(id:project.id,input:project.input)
        _ = try store.updateProjectStage(id:stage.id,input:updatedStage.input)
        _ = try store.updateProjectNote(id:note.id,input:updatedNote.input)
        _ = try store.refreshProjectMaterial(id:material.id,input:updatedMaterial.input)
        XCTAssertEqual(
            try store.activityLog(projectID:project.id,limit:200).entries.count,
            countBeforeNoOps
        )
    }
}
