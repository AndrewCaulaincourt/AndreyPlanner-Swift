import Foundation
import XCTest
@testable import PlannerCore

final class ProjectDiscussionsCoreTests:XCTestCase {
    private enum Injected:Error { case rollback }

    private func material(_ identity:String = UUID().uuidString) -> ProjectMaterialInput {
        ProjectMaterialInput(
            display_name:"discussion.pdf",content_type:"application/pdf",byte_size:3,
            bookmark_data:Data([1,2,3]),last_known_path:"/private/discussion.pdf",
            file_identity:identity
        )
    }

    func testRepliesTypedReferencesOwnershipSoftDeleteRestoreSearchAndRollback() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let project = try context.project("Discussion domain")
        let taskID = try context.task(in:project,title:"Linked task")
        let stage = try store.createProjectStage(
            input:ProjectStageInput(name:"Linked stage"),to:project.id
        )
        let projectMaterial = try XCTUnwrap(
            store.addProjectMaterials([material()],to:project.id).first
        )
        let alice = try store.createTeamMember(input:TeamMemberInput(displayName:"Alice"))
        let bob = try store.createTeamMember(input:TeamMemberInput(displayName:"Bob"))
        _ = try store.addProjectMember(projectID:project.id,memberID:alice.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:bob.id,role:.member)

        store.setAuthorizationPrincipal(.member(alice.id))
        let secret = "Private release discussion"
        let root = try store.addProjectComment(projectID:project.id,input:ProjectCommentInput(
            body:secret,mentionedMemberIDs:[bob.id],memberLinkIDs:[bob.id],
            taskLinkIDs:[taskID],stageLinkIDs:[stage.id],materialLinkIDs:[projectMaterial.id]
        ))
        let reply = try store.addProjectComment(projectID:project.id,input:ProjectCommentInput(
            body:"Reply",parentCommentID:root.id
        ))
        XCTAssertEqual(reply.parentCommentID,root.id)
        XCTAssertEqual(try store.commentThread(rootCommentID:root.id).map(\.id),[root.id,reply.id])
        XCTAssertEqual(try store.projectComment(id:reply.id)?.id,reply.id)

        store.setAuthorizationPrincipal(.member(bob.id))
        XCTAssertThrowsError(try store.updateProjectComment(id:root.id,body:"Hijack"))
        XCTAssertThrowsError(try store.deleteProjectComment(id:root.id))

        store.setAuthorizationPrincipal(.member(alice.id))
        let edited = try store.updateProjectComment(
            id:root.id,body:"Updated private release discussion",
            mentionedMemberIDs:[bob.id],memberLinkIDs:[bob.id],taskLinkIDs:[taskID],
            stageLinkIDs:[stage.id],materialLinkIDs:[projectMaterial.id]
        )
        XCTAssertTrue(edited.isEdited)
        XCTAssertNotNil(edited.editedAt)
        let beforeRollback = edited
        store.auditCheckpointForTesting = { _ in throw Injected.rollback }
        XCTAssertThrowsError(try store.updateProjectComment(id:root.id,body:"Rolled back"))
        store.auditCheckpointForTesting = nil
        XCTAssertEqual(try store.projectComment(id:root.id),beforeRollback)

        let deleted = try store.deleteProjectComment(id:root.id)
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertEqual(deleted.body,"")
        XCTAssertNil(try store.projectComment(id:root.id,includeDeleted:false))
        XCTAssertFalse(try store.projectComments(projectID:project.id).contains { $0.id == root.id })
        XCTAssertTrue(try store.projectComments(projectID:project.id,includeDeleted:true).contains {
            $0.id == root.id && $0.body.isEmpty
        })
        XCTAssertTrue(try store.searchProjectComments(
            projectID:project.id,query:"release"
        ).isEmpty)
        XCTAssertThrowsError(try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(
                body:"Cannot reply",parentCommentID:root.id
            )
        ))
        let restored = try store.restoreProjectComment(id:root.id)
        XCTAssertFalse(restored.isDeleted)
        XCTAssertEqual(restored.body,"Updated private release discussion")
        XCTAssertEqual(try store.searchProjectComments(
            projectID:project.id,query:"RELEASE"
        ).map(\.comment.id),[root.id])
        let activity = try store.projectActivity(projectID:project.id,limit:200).entries
        XCTAssertTrue(activity.allSatisfy {
            !$0.changedFieldsJSON.contains(secret) &&
            !$0.changedFieldsJSON.contains("Updated private release discussion")
        })
    }

    func testWatchUnreadAggregateTaskScopeOwnAndDeletedSemantics() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let project = try context.project("Unread")
        let taskID = try context.task(in:project)
        let alice = try store.createTeamMember(input:TeamMemberInput(displayName:"Alice"))
        let bob = try store.createTeamMember(input:TeamMemberInput(displayName:"Bob"))
        _ = try store.addProjectMember(projectID:project.id,memberID:alice.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:bob.id,role:.member)
        let all = ProjectDiscussionScope(projectID:project.id)
        let task = ProjectDiscussionScope(projectID:project.id,taskID:taskID)

        store.setAuthorizationPrincipal(.member(alice.id))
        XCTAssertFalse(try store.setProjectDiscussionWatching(
            scope:all,isWatching:false
        ).isWatching)
        XCTAssertTrue(try store.setProjectDiscussionWatching(
            scope:all,isWatching:true
        ).isWatching)
        _ = try store.markProjectDiscussionRead(scope:all)

        store.setAuthorizationPrincipal(.member(bob.id))
        let projectComment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Project news")
        )
        let taskComment = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Task news",taskID:taskID)
        )
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),0)

        store.setAuthorizationPrincipal(.member(alice.id))
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),2)
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:task),1)
        store.setAuthorizationPrincipal(.member(bob.id))
        _ = try store.deleteProjectComment(id:taskComment.id)
        store.setAuthorizationPrincipal(.member(alice.id))
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),1)
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:task),0)
        _ = try store.markProjectDiscussionRead(scope:all,throughCommentID:projectComment.id)
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),0)
        XCTAssertEqual(
            try store.projectDiscussionState(scope:all).lastReadCommentID,projectComment.id
        )

        store.setAuthorizationPrincipal(.member(bob.id))
        _ = try store.addProjectComment(
            projectID:project.id,input:ProjectCommentInput(body:"Newer news",taskID:taskID)
        )
        store.setAuthorizationPrincipal(.member(alice.id))
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),1)
        _ = try store.markProjectDiscussionRead(scope:all,throughCommentID:projectComment.id)
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),1)
        _ = try store.markProjectDiscussionRead(scope:all)
        XCTAssertEqual(try store.projectDiscussionUnreadCount(scope:all),0)
    }

    func testTaskDiscussionStateAndLinksAreCleanedForDeleteAndEveryCrossProjectMove() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let source = try context.project("Discussion lifecycle source")
        let destination = try context.project("Discussion lifecycle destination")

        let deletedTaskID = try context.task(in:source,title:"Deleted scope")
        _ = try store.setProjectDiscussionWatching(
            scope:ProjectDiscussionScope(projectID:source.id,taskID:deletedTaskID),
            isWatching:true
        )
        try store.deleteTask(id:deletedTaskID)

        let rootID = try context.task(in:source,title:"Moved root")
        let childID = try store.addSubtask(
            TaskInput(title:"Inherited child",project:source.name),to:rootID
        )
        for taskID in [rootID,childID] {
            _ = try store.setProjectDiscussionWatching(
                scope:ProjectDiscussionScope(projectID:source.id,taskID:taskID),
                isWatching:true
            )
        }
        let linked = try store.addProjectComment(
            projectID:source.id,
            input:ProjectCommentInput(body:"Moved links",taskLinkIDs:[rootID,childID])
        )
        let scoped = try store.addProjectComment(
            projectID:source.id,input:ProjectCommentInput(body:"Moved scope",taskID:childID)
        )
        var movedRoot = try XCTUnwrap(store.task(id:rootID)).input
        movedRoot.project = destination.name
        try store.updateTask(id:rootID,input:movedRoot)
        XCTAssertTrue(try XCTUnwrap(store.projectComment(id:linked.id)).taskLinkIDs.isEmpty)
        XCTAssertNil(try store.projectComment(id:scoped.id)?.taskID)

        let sourceParentID = try context.task(in:source,title:"Source parent")
        let leafID = try store.addSubtask(
            TaskInput(title:"Moved leaf",project:source.name),to:sourceParentID
        )
        let destinationParentID = try context.task(in:destination,title:"Destination parent")
        _ = try store.setProjectDiscussionWatching(
            scope:ProjectDiscussionScope(projectID:source.id,taskID:leafID),isWatching:true
        )
        let leafLink = try store.addProjectComment(
            projectID:source.id,input:ProjectCommentInput(body:"Leaf link",taskLinkIDs:[leafID])
        )
        try store.moveSubtask(id:leafID,to:destinationParentID)
        XCTAssertTrue(try XCTUnwrap(store.projectComment(id:leafLink.id)).taskLinkIDs.isEmpty)

        let root = try activityLogJSONRoot(store.exportJSON())
        let staleScopeIDs = Set((root["project_discussion_states"] as? [[String:Any]] ?? [])
            .filter { ($0["scope_kind"] as? String) == "task" }
            .compactMap { ($0["scope_id"] as? NSNumber)?.int64Value })
        XCTAssertTrue(staleScopeIDs.isDisjoint(with:[deletedTaskID,rootID,childID,leafID]))
        XCTAssertNoThrow(try PlannerStore(url:context.databaseURL,backupBeforeNative:false))
    }

    func testBodyEditPreservesHistoricalInactiveReferencesButNewReferencesFailClosed() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let project = try context.project("Historical mentions")
        let alice = try store.createTeamMember(input:TeamMemberInput(displayName:"Alice"))
        let bob = try store.createTeamMember(input:TeamMemberInput(displayName:"Bob"))
        _ = try store.addProjectMember(projectID:project.id,memberID:alice.id,role:.member)
        _ = try store.addProjectMember(projectID:project.id,memberID:bob.id,role:.member)
        store.setAuthorizationPrincipal(.member(alice.id))
        let comment = try store.addProjectComment(projectID:project.id,input:ProjectCommentInput(
            body:"Before deactivation",mentionedMemberIDs:[bob.id],memberLinkIDs:[bob.id]
        ))
        store.setAuthorizationPrincipal(.localAdministrator)
        _ = try store.setTeamMemberActive(id:bob.id,isActive:false)
        store.setAuthorizationPrincipal(.member(alice.id))
        let edited = try store.updateProjectComment(id:comment.id,body:"After deactivation")
        XCTAssertEqual(edited.mentionedMemberIDs,[bob.id])
        XCTAssertEqual(edited.memberLinkIDs,[bob.id])
        XCTAssertThrowsError(try store.addProjectComment(
            projectID:project.id,
            input:ProjectCommentInput(body:"New inactive mention",mentionedMemberIDs:[bob.id])
        ))
        _ = try store.updateProjectComment(
            id:comment.id,body:edited.body,mentionedMemberIDs:[],memberLinkIDs:[],
            taskLinkIDs:[],stageLinkIDs:[],materialLinkIDs:[]
        )
        XCTAssertThrowsError(try store.updateProjectComment(
            id:comment.id,body:"Re-add inactive",mentionedMemberIDs:[bob.id],
            memberLinkIDs:[],taskLinkIDs:[],stageLinkIDs:[],materialLinkIDs:[]
        ))
    }

    func testTaskCleanupVersionOverflowRollsBackDeleteAndCrossProjectMove() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let source = try context.project("Overflow source")
        let destination = try context.project("Overflow destination")

        func nearLimitComment(taskID:Int64,body:String) throws -> ProjectComment {
            let comment = try store.addProjectComment(
                projectID:source.id,
                input:ProjectCommentInput(body:body,taskID:taskID,taskLinkIDs:[taskID])
            )
            try activityLogExecuteSQL(
                at:context.databaseURL,
                sql:"UPDATE project_comments SET version=9223372036854775805 " +
                    "WHERE id='\(comment.id.storageValue)';"
            )
            return try XCTUnwrap(store.projectComment(id:comment.id))
        }

        let deletedTaskID = try context.task(in:source,title:"Overflow delete")
        let deleteComment = try nearLimitComment(taskID:deletedTaskID,body:"Delete rollback")
        XCTAssertThrowsError(try store.deleteTask(id:deletedTaskID))
        XCTAssertNotNil(try store.task(id:deletedTaskID))
        XCTAssertEqual(try store.projectComment(id:deleteComment.id),deleteComment)

        let movedTaskID = try context.task(in:source,title:"Overflow move")
        let moveComment = try nearLimitComment(taskID:movedTaskID,body:"Move rollback")
        var movedInput = try XCTUnwrap(store.task(id:movedTaskID)).input
        movedInput.project = destination.name
        XCTAssertThrowsError(try store.updateTask(id:movedTaskID,input:movedInput))
        XCTAssertEqual(try store.task(id:movedTaskID)?.project,source.name)
        XCTAssertEqual(try store.projectComment(id:moveComment.id),moveComment)
        XCTAssertNoThrow(try PlannerStore(url:context.databaseURL,backupBeforeNative:false))
    }

    func testReadCursorSupportsFutureImportedTimeAndRejectsAnotherTaskCursor() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let project = try context.project("Cursor integrity")
        let firstTaskID = try context.task(in:project,title:"First discussion")
        let secondTaskID = try context.task(in:project,title:"Second discussion")
        let first = try store.addProjectComment(
            projectID:project.id,
            input:ProjectCommentInput(body:"Future cursor",taskID:firstTaskID)
        )
        let second = try store.addProjectComment(
            projectID:project.id,
            input:ProjectCommentInput(body:"Other cursor",taskID:secondTaskID)
        )
        let future = "2099-01-01T00:00:00Z"
        try activityLogExecuteSQL(
            at:context.databaseURL,
            sql:"UPDATE project_comments SET created_at='\(future)',updated_at='\(future)' " +
                "WHERE id='\(first.id.storageValue)';"
        )
        let firstScope = ProjectDiscussionScope(projectID:project.id,taskID:firstTaskID)
        let read = try store.markProjectDiscussionRead(
            scope:firstScope,throughCommentID:first.id
        )
        XCTAssertEqual(read.lastReadAt,future)
        XCTAssertEqual(read.lastReadCommentID,first.id)
        _ = try store.setProjectDiscussionWatching(scope:firstScope,isWatching:true)
        XCTAssertNoThrow(try PlannerStore(url:context.databaseURL,backupBeforeNative:false))

        let invalidURL = context.directory.appendingPathComponent("invalid-cursor.sqlite3")
        var invalid:PlannerStore? = try PlannerStore(url:invalidURL,backupBeforeNative:false)
        let invalidProject = try invalid!.createProject(
            input:ProjectInput(name:"Invalid cursor")
        ).project
        let invalidFirstTask = try invalid!.addTask(
            TaskInput(title:"First",project:invalidProject.name)
        )
        let invalidSecondTask = try invalid!.addTask(
            TaskInput(title:"Second",project:invalidProject.name)
        )
        let invalidFirst = try invalid!.addProjectComment(
            projectID:invalidProject.id,
            input:ProjectCommentInput(body:"First",taskID:invalidFirstTask)
        )
        let invalidSecond = try invalid!.addProjectComment(
            projectID:invalidProject.id,
            input:ProjectCommentInput(body:"Second",taskID:invalidSecondTask)
        )
        _ = try invalid!.markProjectDiscussionRead(
            scope:ProjectDiscussionScope(projectID:invalidProject.id,taskID:invalidFirstTask),
            throughCommentID:invalidFirst.id
        )
        invalid = nil
        try activityLogExecuteSQL(
            at:invalidURL,
            sql:"UPDATE project_discussion_states SET " +
                "last_read_comment_id='\(invalidSecond.id.storageValue)'," +
                "last_read_at='\(invalidSecond.createdAt)' WHERE scope_kind='task' " +
                "AND scope_id=\(invalidFirstTask);"
        )
        XCTAssertThrowsError(try PlannerStore(url:invalidURL,backupBeforeNative:false))
        _ = second
    }

    func testV16ValidationRejectsMalformedMissingAndCrossProjectDiscussionReferences() throws {
        let context = try ActivityLogTestContext(name:#function)
        func makeDatabase(_ name:String) throws -> (URL,Int64,Int64) {
            let url = context.directory.appendingPathComponent("\(name).sqlite3")
            var store:PlannerStore? = try PlannerStore(url:url,backupBeforeNative:false)
            let first = try store!.createProject(input:ProjectInput(name:"\(name) first")).project
            let second = try store!.createProject(input:ProjectInput(name:"\(name) second")).project
            let foreignTask = try store!.addTask(TaskInput(title:"Foreign",project:second.name))
            _ = try store!.addProjectComment(
                projectID:first.id,input:ProjectCommentInput(body:"Validate me")
            )
            store = nil
            return (url,first.id,foreignTask)
        }
        let corruptions:[(String,(URL,Int64,Int64) throws -> Void)] = [
            ("malformed",{ database,_,_ in
                try activityLogExecuteSQL(
                    at:database,sql:"UPDATE project_comments SET mentions_json='{}';"
                )
            }),
            ("missing",{ database,_,_ in
                try activityLogExecuteSQL(
                    at:database,sql:"UPDATE project_comments SET task_links_json='[999999]';"
                )
            }),
            ("cross-project",{ database,_,foreignTask in
                try activityLogExecuteSQL(
                    at:database,
                    sql:"UPDATE project_comments SET task_links_json='[\(foreignTask)]';"
                )
            }),
            ("timestamp",{ database,_,_ in
                try activityLogExecuteSQL(
                    at:database,sql:"UPDATE project_comments SET edited_at='not-a-time';"
                )
            })
        ]
        for (name,corrupt) in corruptions {
            let fixture = try makeDatabase(name)
            try corrupt(fixture.0,fixture.1,fixture.2)
            XCTAssertThrowsError(
                try PlannerStore(url:fixture.0,backupBeforeNative:false),name
            )
        }

        let exportURL = context.directory.appendingPathComponent("portable-corrupt.sqlite3")
        let exportStore = try PlannerStore(url:exportURL,backupBeforeNative:false)
        let exportProject = try exportStore.createProject(
            input:ProjectInput(name:"Portable corruption")
        ).project
        _ = try exportStore.addProjectComment(
            projectID:exportProject.id,input:ProjectCommentInput(body:"Broken export")
        )
        try activityLogExecuteSQL(
            at:exportURL,sql:"UPDATE project_comments SET task_links_json='[999999]';"
        )
        XCTAssertThrowsError(try exportStore.portableProjectRecord(projectID:exportProject.id))
    }

    func testCrossProjectGuardsAndLifecycleRemoveUnavailableLinks() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let first = try context.project("First links")
        let second = try context.project("Second links")
        let taskID = try context.task(in:first)
        let foreignTaskID = try context.task(in:second)
        let stage = try store.createProjectStage(input:ProjectStageInput(name:"Stage"),to:first.id)
        let foreignStage = try store.createProjectStage(
            input:ProjectStageInput(name:"Foreign"),to:second.id
        )
        let linkedMaterial = try XCTUnwrap(store.addProjectMaterials([
            material("lifecycle-material")
        ],to:first.id).first)
        XCTAssertThrowsError(try store.addProjectComment(
            projectID:first.id,input:ProjectCommentInput(body:"Foreign task",taskLinkIDs:[foreignTaskID])
        ))
        XCTAssertThrowsError(try store.addProjectComment(
            projectID:first.id,input:ProjectCommentInput(body:"Foreign stage",stageLinkIDs:[foreignStage.id])
        ))
        let comment = try store.addProjectComment(projectID:first.id,input:ProjectCommentInput(
            body:"Lifecycle",taskLinkIDs:[taskID],stageLinkIDs:[stage.id],
            materialLinkIDs:[linkedMaterial.id]
        ))
        try store.removeProjectMaterial(id:linkedMaterial.id)
        try store.deleteProjectStage(id:stage.id)
        try store.deleteTask(id:taskID)
        let cleaned = try XCTUnwrap(store.projectComment(id:comment.id))
        XCTAssertTrue(cleaned.taskLinkIDs.isEmpty)
        XCTAssertTrue(cleaned.stageLinkIDs.isEmpty)
        XCTAssertTrue(cleaned.materialLinkIDs.isEmpty)
        XCTAssertTrue(cleaned.isEdited)
    }

    func testPortableV5RemapsThreadMentionsReferencesMaterialsAndReadsLegacyV4() throws {
        let sourceContext = try ActivityLogTestContext(name:#function+"-source")
        let source = sourceContext.store,project = try sourceContext.project("Portable discussions")
        let taskID = try sourceContext.task(in:project)
        let stage = try source.createProjectStage(input:ProjectStageInput(name:"Stage"),to:project.id)
        let materialInput = material("portable-discussion-material")
        let linkedMaterial = try XCTUnwrap(source.addProjectMaterials([materialInput],to:project.id).first)
        let member = try source.createTeamMember(input:TeamMemberInput(displayName:"Mentioned"))
        _ = try source.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        let root = try source.addProjectComment(projectID:project.id,input:ProjectCommentInput(
            body:"Root",mentionedMemberIDs:[member.id],memberLinkIDs:[member.id],
            taskLinkIDs:[taskID],stageLinkIDs:[stage.id],materialLinkIDs:[linkedMaterial.id]
        ))
        _ = try source.addProjectComment(projectID:project.id,input:ProjectCommentInput(
            body:"Reply",parentCommentID:root.id
        ))
        let record = try source.portableProjectRecord(projectID:project.id)
        let comments = try XCTUnwrap(record.comments)
        XCTAssertEqual(comments[1].parent_ref,comments[0].ref)
        XCTAssertEqual(comments[0].mentioned_member_refs,[1])
        XCTAssertEqual(comments[0].task_link_refs,[1])
        XCTAssertEqual(comments[0].stage_link_refs,[1])
        XCTAssertEqual(comments[0].material_link_refs,[1])
        let manifest = try PortableProjectArchiveManifest(
            record:record,material_payloads:[PortableProjectMaterialPayload(
                ref:1,byte_size:3,sha256:String(repeating:"a",count:64)
            )]
        ).validated()
        XCTAssertEqual(manifest.format_version,5)
        var deepRecord = record
        let commentStamp = try XCTUnwrap(comments.first?.created_at)
        deepRecord.comments = (1...2_500).map { ref in
            PortableProjectComment(
                ref:ref,parent_ref:ref == 1 ? nil : ref - 1,
                author_display_name:"Deep author",body:"Deep reply",
                created_at:commentStamp,updated_at:commentStamp
            )
        }
        let deepManifest = try PortableProjectArchiveManifest(
            record:deepRecord,material_payloads:manifest.material_payloads
        ).validated()
        XCTAssertEqual(deepManifest.record.comments?.count,2_500)
        deepRecord.comments?[0].parent_ref = 2_500
        XCTAssertThrowsError(try PortableProjectArchiveManifest(
            record:deepRecord,material_payloads:manifest.material_payloads
        ).validated())

        let destinationContext = try ActivityLogTestContext(name:#function+"-destination")
        let destination = destinationContext.store
        let destinationMember = try destination.createTeamMember(
            input:TeamMemberInput(displayName:"Mentioned destination")
        )
        let destinationWorkspaceID = try XCTUnwrap(
            destination.teamDirectory().workspaces.first?.id
        )
        let imported = try destination.importPortableProject(
            record,materialInputs:[1:material("portable-destination-material")],
            teamResolution:PortableProjectTeamImportResolution(
                destination_workspace_id:destinationWorkspaceID,
                member_choices:[1:.existing(destinationMember.id)]
            )
        )
        let importedComments = try destination.projectComments(
            projectID:imported.planning.project.id,includeDeleted:true
        )
        XCTAssertEqual(importedComments[1].parentCommentID,importedComments[0].id)
        XCTAssertEqual(importedComments[0].mentionedMemberIDs,[destinationMember.id])
        XCTAssertEqual(importedComments[0].taskLinkIDs,imported.planning.tasks.map(\.id))
        XCTAssertEqual(importedComments[0].materialLinkIDs,imported.materials.map(\.id))

        let encoder = JSONEncoder(),decoder = JSONDecoder()
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with:try encoder.encode(manifest)) as? [String:Any]
        )
        object["format_version"] = 4
        var legacyRecord = try XCTUnwrap(object["record"] as? [String:Any])
        var legacyComments = try XCTUnwrap(legacyRecord["comments"] as? [[String:Any]])
        for index in legacyComments.indices {
            for key in ["parent_ref","mentioned_member_refs","member_link_refs","task_link_refs",
                        "stage_link_refs","material_link_refs","edited_at","deleted_at"] {
                legacyComments[index].removeValue(forKey:key)
            }
        }
        legacyRecord["comments"] = legacyComments; object["record"] = legacyRecord
        let legacyData = try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys])
        let legacy = try decoder.decode(PortableProjectArchiveManifest.self,from:legacyData).validated()
        XCTAssertEqual(legacy.format_version,4)
        XCTAssertNil(legacy.record.comments?.first?.mentioned_member_refs)
    }

    func testJSONV16RoundTripAndMandatoryV15MigrationWithOldMarker() throws {
        let context = try ActivityLogTestContext(name:#function),store = context.store
        let project = try context.project("JSON discussions")
        let linkedMaterial = try XCTUnwrap(
            store.addProjectMaterials([material("json-linked-material")],to:project.id).first
        )
        _ = try store.addProjectComment(
            projectID:project.id,
            input:ProjectCommentInput(body:"JSON body",materialLinkIDs:[linkedMaterial.id])
        )
        _ = try store.setProjectDiscussionWatching(
            scope:ProjectDiscussionScope(projectID:project.id),isWatching:true
        )
        let root = try activityLogJSONRoot(store.exportJSON())
        XCTAssertEqual(root["schema_version"] as? Int,16)
        XCTAssertEqual((root["project_discussion_states"] as? [[String:Any]])?.count,1)
        let restored = try PlannerStore(
            url:context.directory.appendingPathComponent("restored.sqlite3"),backupBeforeNative:false
        )
        let restoreResult = try restored.replaceAllData(
            withJSON:try JSONSerialization.data(withJSONObject:root,options:[.sortedKeys])
        )
        XCTAssertTrue(restoreResult.warnings.contains { $0.contains("комментариев") })
        let restoredComments = try restored.projectComments(projectID:project.id)
        XCTAssertEqual(restoredComments.map(\.body),["JSON body"])
        XCTAssertTrue(try XCTUnwrap(restoredComments.first).materialLinkIDs.isEmpty)
        XCTAssertTrue(try restored.projectDiscussionState(
            scope:ProjectDiscussionScope(projectID:project.id)
        ).isWatching)

        let migrationDirectory = context.directory.appendingPathComponent("v15",isDirectory:true)
        try FileManager.default.createDirectory(at:migrationDirectory,withIntermediateDirectories:false)
        let migrationURL = migrationDirectory.appendingPathComponent("planner.sqlite3")
        var legacy:PlannerStore? = try PlannerStore(url:migrationURL,backupBeforeNative:false)
        let legacyProject = try legacy!.createProject(
            input:ProjectInput(name:"Legacy v15")
        ).project
        let legacyTaskID = try legacy!.addTask(
            TaskInput(title:"Legacy task",project:legacyProject.name)
        )
        let legacyComment = try legacy!.addProjectComment(
            projectID:legacyProject.id,
            input:ProjectCommentInput(body:"Preserved v15 body",taskID:legacyTaskID)
        )
        legacy = nil
        try activityLogExecuteSQL(at:migrationURL,sql:"""
        DROP TABLE project_discussion_states;
        DROP INDEX idx_project_comments_project_time;
        DROP INDEX idx_project_comments_task_time;
        ALTER TABLE project_comments RENAME TO project_comments_v16;
        CREATE TABLE project_comments(
          id TEXT PRIMARY KEY,project_id INTEGER NOT NULL,task_id INTEGER,
          author_member_id TEXT,author_display_name TEXT NOT NULL CHECK(length(author_display_name) BETWEEN 1 AND 120),
          body TEXT NOT NULL CHECK(length(body) BETWEEN 1 AND 4000),created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
          FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
          FOREIGN KEY(author_member_id) REFERENCES team_members(id) ON DELETE RESTRICT
        );
        INSERT INTO project_comments(id,project_id,task_id,author_member_id,author_display_name,body,created_at,updated_at,version)
        SELECT id,project_id,task_id,author_member_id,author_display_name,body,created_at,updated_at,version
        FROM project_comments_v16;
        DROP TABLE project_comments_v16;
        CREATE INDEX idx_project_comments_project_time ON project_comments(project_id,created_at,id);
        CREATE INDEX idx_project_comments_task_time ON project_comments(task_id,created_at,id);
        PRAGMA user_version=15;
        """)
        try Data("AndreyPlanner native marker v15\ndatabase_id=legacy\n".utf8).write(
            to:migrationDirectory.appendingPathComponent(".native-v15-initialized")
        )
        let migrated = try PlannerStore(url:migrationURL)
        XCTAssertEqual(try activityLogScalar(at:migrationURL,sql:"PRAGMA user_version"),"16")
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try activityLogScalar(at:backupURL,sql:"PRAGMA user_version"),"15")
        XCTAssertEqual(try activityLogScalar(
            at:backupURL,sql:"SELECT body FROM project_comments LIMIT 1"
        ),"Preserved v15 body")
        let preserved = try XCTUnwrap(migrated.projectComment(id:legacyComment.id))
        XCTAssertEqual(preserved.body,"Preserved v15 body")
        XCTAssertEqual(preserved.taskID,legacyTaskID)
        XCTAssertNil(preserved.parentCommentID)
        XCTAssertTrue(preserved.mentionedMemberIDs.isEmpty)
        XCTAssertTrue(preserved.materialLinkIDs.isEmpty)
        XCTAssertEqual(preserved.createdAt,legacyComment.createdAt)
        XCTAssertEqual(preserved.updatedAt,legacyComment.updatedAt)
        XCTAssertEqual(preserved.version,legacyComment.version)
        let marker = migrationDirectory.appendingPathComponent(".native-v16-initialized")
        XCTAssertTrue(String(decoding:try Data(contentsOf:marker),as:UTF8.self)
            .hasPrefix("AndreyPlanner native marker v16\n"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath:migrationDirectory.appendingPathComponent(".native-v15-initialized").path
        ))
    }
}
