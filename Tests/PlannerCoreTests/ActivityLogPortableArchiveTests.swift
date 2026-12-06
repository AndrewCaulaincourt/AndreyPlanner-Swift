import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogPortableArchiveTests:XCTestCase {
    func testPortableHistoryKeepsDeletedDependencyTargetAndDenseCorrelations() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let source = sourceContext.store
        let project = try sourceContext.project("Deleted dependency history")
        let predecessorID = try sourceContext.task(in:project,title:"Temporary predecessor")
        let taskID = try sourceContext.task(in:project,title:"Surviving task")
        _ = try source.updateTaskPlanning(
            taskID:taskID,stageID:nil,startDate:"",dueDate:"",
            manualBlockReason:"",predecessorIDs:[predecessorID],
            details:TaskPlanningDetailsInput(state:.in_progress)
        )
        try source.deleteTask(id:predecessorID)

        let record = try source.portableProjectRecord(projectID:project.id)
        let activity = try XCTUnwrap(record.activity)
        let dependency = try XCTUnwrap(activity.first(where:{
            $0.entity_kind == .taskDependency && $0.action == .dependencyAdded
        }))
        XCTAssertNotNil(dependency.entity_ref)
        XCTAssertNil(dependency.related_entity_ref)
        XCTAssertEqual(
            dependency.entity_key,
            PortableActivityDependencyTombstone.relatedDeleted.rawValue
        )
        let correlationRefs = Set(activity.compactMap(\.correlation_ref))
        XCTAssertEqual(
            correlationRefs.sorted(),
            correlationRefs.isEmpty ? [] : Array(1...correlationRefs.count),
            "Correlation refs must be rebuilt from the final portable event set."
        )
        XCTAssertNoThrow(try record.validated())

        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let imported = try destinationContext.store.importPortableProject(
            record,materialInputs:[:]
        )
        let importedTaskID = try XCTUnwrap(
            imported.planning.tasks.first(where:{ $0.title == "Surviving task" })?.id
        )
        let importedDependency = try XCTUnwrap(
            destinationContext.store.activityLog(
                projectID:imported.planning.project.id,limit:200
            ).entries.first(where:{
                $0.entityKind == .taskDependency && $0.action == .dependencyAdded
            })
        )
        XCTAssertEqual(importedDependency.entityID,"\(importedTaskID):deleted-task")

        let roundTrip = try destinationContext.store.portableProjectRecord(
            projectID:imported.planning.project.id
        )
        XCTAssertTrue((roundTrip.activity ?? []).contains {
            $0.entity_kind == .taskDependency &&
                $0.entity_key == PortableActivityDependencyTombstone.relatedDeleted.rawValue
        })
    }

    func testPortableV4CarriesSafeProjectHistoryAndRemapsEntityReferences() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let source = sourceContext.store
        let padding = try sourceContext.project("Padding")
        for index in 0..<5 {
            _ = try sourceContext.task(in:padding,title:"Padding \(index)")
        }
        let project = try sourceContext.project("Portable activity")
        let predecessorID = try sourceContext.task(in:project,title:"Portable predecessor")
        let taskID = try sourceContext.task(in:project,title:"Portable target")
        var moved = try XCTUnwrap(source.task(id:taskID)).input
        moved.project = padding.name
        try source.updateTask(id:taskID,input:moved)
        moved.project = project.name
        try source.updateTask(id:taskID,input:moved)
        _ = try source.addSubtask(
            TaskInput(title:"Portable child",project:project.name),to:predecessorID
        )
        let member = try source.createTeamMember(
            input:TeamMemberInput(displayName:"Portable member")
        )
        _ = try source.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        _ = try source.setTaskTeamAssignment(
            projectID:project.id,taskID:taskID,
            assignment:TaskTeamAssignment(primaryAssigneeID:member.id)
        )
        try source.setStatus(id:taskID,status:"done")
        _ = try source.addTaskDependency(taskID:taskID,predecessorID:predecessorID)
        let sourceHistory = try source.activityLog(projectID:project.id,limit:200).entries

        let record = try source.portableProjectRecord(projectID:project.id)
        XCTAssertEqual(PortableProjectArchiveManifest.currentVersion,5)
        let portableHistory = try XCTUnwrap(record.activity)
        XCTAssertFalse(portableHistory.isEmpty)
        XCTAssertEqual(portableHistory.map(\.ref),Array(1...portableHistory.count))
        XCTAssertTrue(portableHistory.contains {
            $0.entity_kind == .taskDependency && $0.action == .dependencyAdded &&
                $0.entity_ref != nil && $0.related_entity_ref != nil
        })
        XCTAssertTrue(portableHistory.allSatisfy {
            (try? JSONDecoder().decode(
                [String:ActivityFieldChange].self,from:Data($0.changed_fields_json.utf8)
            )) != nil
        })
        let portableChanges = try portableHistory.map {
            try JSONDecoder().decode(
                [String:ActivityFieldChange].self,from:Data($0.changed_fields_json.utf8)
            )
        }
        let allChanges = portableChanges.flatMap { $0.map { ($0.key,$0.value) } }
        func values(for key:String) -> [String] {
            allChanges.filter { $0.0 == key }.flatMap {
                [$0.1.oldValue,$0.1.newValue].compactMap { $0 }
            }
        }
        XCTAssertFalse(values(for:"sourceProjectID").isEmpty)
        XCTAssertTrue(values(for:"sourceProjectID").allSatisfy {
            $0 == "this-project" || $0 == "[external-project]"
        })
        XCTAssertFalse(values(for:"destinationProjectID").isEmpty)
        XCTAssertTrue(values(for:"destinationProjectID").allSatisfy {
            $0 == "this-project" || $0 == "[external-project]"
        })
        XCTAssertTrue(values(for:"parentID").contains { $0.hasPrefix("task-ref:") })
        XCTAssertTrue(values(for:"primaryAssigneeID").contains { $0.hasPrefix("member-ref:") })
        let identifierKeys:Set<String> = [
            "projectID","sourceProjectID","destinationProjectID","stageID","releaseID",
            "sprintID","parentID","predecessorIDs","primaryAssigneeID","assigneeID",
            "destination","survivor","memberIDs","collaboratorIDs","watcherIDs"
        ]
        let identifierTokens = allChanges.filter { identifierKeys.contains($0.0) }.flatMap { change in
            [change.1.oldValue,change.1.newValue].compactMap { $0 }
                .flatMap { $0.split(separator:",").map(String.init) }
        }
        let forbiddenIdentifiers = Set([
            String(project.id),String(padding.id),String(predecessorID),String(taskID),
            member.id.storageValue
        ])
        XCTAssertTrue(
            forbiddenIdentifiers.isDisjoint(with:Set(identifierTokens)),
            "Portable changed fields must not retain source SQLite IDs or member UUIDs."
        )
        let portableBytes = try JSONEncoder().encode(record)
        let portableText = String(decoding:portableBytes,as:UTF8.self)
        XCTAssertFalse(portableText.contains("project_audit_events"))
        XCTAssertFalse(portableText.contains("activity_log"))
        XCTAssertFalse(portableText.contains("/Users/"))

        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let destination = destinationContext.store
        let destinationWorkspaceID = try XCTUnwrap(
            destination.teamDirectory().workspaces.first?.id
        )
        let teamChoices = Dictionary(uniqueKeysWithValues:
            (record.team?.members ?? []).map {
                ($0.ref,PortableProjectTeamMemberImportChoice.createNew)
            }
        )
        let imported = try destination.importPortableProject(
            record,materialInputs:[:],teamResolution:PortableProjectTeamImportResolution(
                destination_workspace_id:destinationWorkspaceID,
                member_choices:teamChoices
            )
        )
        let importedProject = imported.planning.project
        let importedByTitle = Dictionary(uniqueKeysWithValues:
            imported.planning.tasks.map { ($0.title,$0.id) }
        )
        let newPredecessorID = try XCTUnwrap(importedByTitle["Portable predecessor"])
        let newTaskID = try XCTUnwrap(importedByTitle["Portable target"])
        XCTAssertNotEqual(newPredecessorID,predecessorID)
        XCTAssertNotEqual(newTaskID,taskID)

        let importedHistory = try destination.activityLog(
            projectID:importedProject.id,limit:200
        ).entries
        let importedTaskIDs = Set(imported.planning.tasks.map { String($0.id) })
        XCTAssertTrue(importedHistory.filter { $0.entityKind == .task }.allSatisfy {
            guard let entityID = $0.entityID else { return false }
            return entityID == "deleted" || importedTaskIDs.contains(entityID)
        })
        XCTAssertTrue(importedHistory.contains {
            $0.entityKind == .task && $0.entityID == String(newTaskID) &&
                $0.action == .statusChanged
        })
        XCTAssertTrue(importedHistory.contains {
            $0.entityKind == .taskDependency &&
                $0.entityID == "\(newTaskID):\(newPredecessorID)" &&
                $0.action == .dependencyAdded
        })
        XCTAssertFalse(importedHistory.contains {
            $0.entityKind == .task && $0.entityID == String(taskID)
        })
        XCTAssertFalse(importedHistory.contains {
            $0.entityKind == .taskDependency &&
                $0.entityID == "\(taskID):\(predecessorID)"
        })
        XCTAssertTrue(importedHistory.contains {
            $0.entityKind == .project && $0.action == .imported && $0.source == .importProcess
        })
        XCTAssertTrue(Set(importedHistory.map(\.id)).isDisjoint(with:Set(sourceHistory.map(\.id))))
    }

    func testPortableV1AndV2WithoutActivityRemainReadable() throws {
        let context = try ActivityLogTestContext(name:#function)
        let project = try context.project("Legacy portable activity")
        _ = try context.task(in:project)
        let current = try context.store.portableProjectRecord(projectID:project.id)

        var legacy = current
        legacy.activity = nil
        legacy.comments = nil
        legacy.sprints = nil
        legacy.sprint_assignments = nil
        XCTAssertNoThrow(try legacy.validated())
        let manifest = PortableProjectArchiveManifest(record:legacy,material_payloads:[])
        var root = try XCTUnwrap(
            JSONSerialization.jsonObject(with:JSONEncoder().encode(manifest)) as? [String:Any]
        )
        root["format_version"] = 2
        var record = try XCTUnwrap(root["record"] as? [String:Any])
        record.removeValue(forKey:"activity")
        record.removeValue(forKey:"comments")
        record.removeValue(forKey:"sprints")
        record.removeValue(forKey:"sprint_assignments")
        root["record"] = record
        let encoded = try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])
        let decoded = try JSONDecoder().decode(PortableProjectArchiveManifest.self,from:encoded)
        XCTAssertNil(decoded.record.activity)
        XCTAssertNoThrow(try decoded.validated())

        legacy.team = nil
        let v1Manifest = PortableProjectArchiveManifest(record:legacy,material_payloads:[])
        var v1Root = try XCTUnwrap(
            JSONSerialization.jsonObject(with:JSONEncoder().encode(v1Manifest)) as? [String:Any]
        )
        v1Root["format_version"] = 1
        var v1Record = try XCTUnwrap(v1Root["record"] as? [String:Any])
        v1Record.removeValue(forKey:"team")
        v1Record.removeValue(forKey:"activity")
        v1Record.removeValue(forKey:"comments")
        v1Record.removeValue(forKey:"sprints")
        v1Record.removeValue(forKey:"sprint_assignments")
        v1Root["record"] = v1Record
        let v1Data = try JSONSerialization.data(withJSONObject:v1Root,options:[.sortedKeys])
        XCTAssertNoThrow(try JSONDecoder().decode(
            PortableProjectArchiveManifest.self,from:v1Data
        ).validated())
    }

    func testPortableV4RejectsWorkspaceAuthorizationAndUnsafeActivityBeforeMutation() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let project = try sourceContext.project("Crafted activity")
        _ = try sourceContext.task(in:project,title:"History subject")
        let original = try sourceContext.store.portableProjectRecord(projectID:project.id)
        XCTAssertFalse(try XCTUnwrap(original.activity).isEmpty)

        var workspaceScoped = original
        workspaceScoped.activity?[0].authorization_action = .manageWorkspaceData
        XCTAssertThrowsError(try workspaceScoped.validated())

        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let beforeProjects = try destinationContext.store.projects().count
        XCTAssertThrowsError(try destinationContext.store.importPortableProject(
            workspaceScoped,materialInputs:[:]
        ))
        XCTAssertEqual(try destinationContext.store.projects().count,beforeProjects)
        XCTAssertNoThrow(try PlannerStore(
            url:destinationContext.databaseURL,backupBeforeNative:false
        ),"A rejected archive must not poison the destination database.")

        var unsafeChanges = original
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        unsafeChanges.activity?[0].changed_fields_json = String(
            decoding:try encoder.encode([
                "assignee":ActivityFieldChange(
                    oldValue:nil,newValue:"password token /Users/private/key"
                )
            ]),as:UTF8.self
        )
        XCTAssertThrowsError(try unsafeChanges.validated())
        XCTAssertThrowsError(try destinationContext.store.importPortableProject(
            unsafeChanges,materialInputs:[:]
        ))
        XCTAssertEqual(try destinationContext.store.projects().count,beforeProjects)

        var noncanonicalTimestamp = original
        noncanonicalTimestamp.activity?[0].occurred_at = "2026-09-27T04:02:03+03:00"
        XCTAssertThrowsError(try noncanonicalTimestamp.validated())
        XCTAssertThrowsError(try destinationContext.store.importPortableProject(
            noncanonicalTimestamp,materialInputs:[:]
        ))
        XCTAssertEqual(try destinationContext.store.projects().count,beforeProjects)
    }
}
