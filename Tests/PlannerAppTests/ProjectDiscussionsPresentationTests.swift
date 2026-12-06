import XCTest
#if SWIFT_PACKAGE
@testable import PlannerApp
import PlannerCore
#else
@testable import AndreyPlanner
#endif

final class ProjectDiscussionsPresentationTests:XCTestCase {
    func testThreadTopologyAndOrderAreDeterministic() {
        let root = comment(id:1,created:"2026-09-27T08:00:00Z",taskID:10)
        let laterRoot = comment(id:4,created:"2026-09-27T10:00:00Z")
        let firstReply = comment(
            id:2,created:"2026-09-27T08:30:00Z",taskID:10,parentID:root.id
        )
        let secondReply = comment(
            id:3,created:"2026-09-27T09:00:00Z",taskID:10,parentID:root.id
        )
        let shuffled = [secondReply,laterRoot,firstReply,root]

        XCTAssertEqual(ProjectDiscussionPresentation.roots(in:shuffled).map(\.id),[root.id,laterRoot.id])
        XCTAssertEqual(
            ProjectDiscussionPresentation.replies(to:root,in:shuffled).map(\.id),
            [firstReply.id,secondReply.id]
        )
    }

    func testProjectAndTaskScopesDoNotMixContexts() {
        let projectComment = comment(id:1,created:"2026-09-27T08:00:00Z")
        let firstTask = comment(id:2,created:"2026-09-27T09:00:00Z",taskID:10)
        let secondTask = comment(id:3,created:"2026-09-27T10:00:00Z",taskID:20)
        let values = [firstTask,secondTask,projectComment]

        XCTAssertEqual(
            ProjectDiscussionPresentation.comments(values,matching:nil,projectOnly:true).map(\.id),
            [projectComment.id]
        )
        XCTAssertEqual(
            ProjectDiscussionPresentation.comments(values,matching:10,projectOnly:false).map(\.id),
            [firstTask.id]
        )
        XCTAssertEqual(
            ProjectDiscussionPresentation.comments(values,matching:nil,projectOnly:false).count,3
        )
    }

    func testReplySearchHitRevealsStableRootThread() {
        let root = comment(id:1,created:"2026-09-27T08:00:00Z")
        let reply = comment(id:2,created:"2026-09-27T09:00:00Z",parentID:root.id)
        let result = ProjectCommentSearchResult(comment:reply,snippet:"совпадение")

        XCTAssertEqual(
            ProjectDiscussionPresentation.searchThreadIDs(results:[result],all:[reply,root]),
            [root.id]
        )
    }

    func testDeepReplyChainResolvesToItsActualRoot() {
        let root = comment(id:1,created:"2026-09-27T08:00:00Z")
        let level1 = comment(id:2,created:"2026-09-27T08:10:00Z",parentID:root.id)
        let level2 = comment(id:3,created:"2026-09-27T08:20:00Z",parentID:level1.id)
        let level3 = comment(id:4,created:"2026-09-27T08:30:00Z",parentID:level2.id)
        let values = [level3,level1,root,level2]

        XCTAssertEqual(ProjectDiscussionPresentation.rootID(for:level3,in:values),root.id)
        XCTAssertEqual(
            ProjectDiscussionPresentation.replies(to:root,in:values).map(\.id),
            [level1.id,level2.id,level3.id]
        )
        XCTAssertEqual(
            ProjectDiscussionPresentation.searchThreadIDs(
                results:[ProjectCommentSearchResult(comment:level3,snippet:"глубокий ответ")],
                all:values
            ),
            [root.id]
        )
    }

    func testArchivedTasksAreHistoricalContextsButNeverNewSelections() {
        let active = task(id:1,title:"Активная",project:"Проект")
        let archivedWithComment = task(
            id:2,title:"Архив с обсуждением",project:"Проект",status:"archived"
        )
        let archivedWithoutComment = task(
            id:3,title:"Архив без обсуждения",project:"Проект",status:"archived"
        )
        let foreign = task(id:4,title:"Чужая",project:"Другой")
        let historicalComment = comment(
            id:10,created:"2026-09-27T08:00:00Z",taskID:archivedWithComment.id
        )
        let tasks = [archivedWithoutComment,foreign,archivedWithComment,active]

        XCTAssertEqual(
            ProjectDiscussionPresentation.orderedProjectTasks(tasks,project:"Проект").map(\.id),
            [active.id,archivedWithoutComment.id,archivedWithComment.id]
        )
        XCTAssertEqual(
            ProjectDiscussionPresentation.selectableProjectTasks(tasks,project:"Проект").map(\.id),
            [active.id]
        )
        XCTAssertEqual(
            ProjectDiscussionPresentation.historicalDiscussionTasks(
                tasks,project:"Проект",comments:[historicalComment]
            ).map(\.id),
            [archivedWithComment.id]
        )
    }

    private func comment(id:Int,created:String,taskID:Int64? = nil,
                         parentID:TeamEntityID? = nil) -> ProjectComment {
        let uuid = UUID(uuidString:String(format:"00000000-0000-0000-0000-%012d",id))!
        return ProjectComment(
            id:TeamEntityID(rawValue:uuid),projectID:1,taskID:taskID,
            parentCommentID:parentID,authorDisplayName:"Автор \(id)",body:"Текст \(id)",
            createdAt:created,updatedAt:created
        )
    }

    private func task(id:Int64,title:String,project:String,status:String = "todo") -> PlannerTask {
        PlannerTask(id:id,input:TaskInput(title:title,project:project),status:status)
    }
}
