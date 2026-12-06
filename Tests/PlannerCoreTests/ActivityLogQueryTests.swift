import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogQueryTests:XCTestCase {
    func testKeysetPaginationIsStableCompleteAndHasNoOverlap() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Pagination")
        for index in 0..<7 {
            _ = try context.task(in:project,title:"Task \(index)")
        }

        let expected = try store.activityLog(projectID:project.id,limit:200).entries
        XCTAssertGreaterThanOrEqual(expected.count,8)
        XCTAssertEqual(Set(expected.map(\.id)).count,expected.count)

        var cursor:ActivityLogCursor?
        var received:[ActivityLogEntry] = []
        var seenCursors:Set<ActivityLogCursor> = []
        repeat {
            let page = try store.activityLog(
                projectID:project.id,after:cursor,limit:2
            )
            XCTAssertLessThanOrEqual(page.entries.count,2)
            received.append(contentsOf:page.entries)
            if let next = page.nextCursor {
                XCTAssertNotNil(
                    next.sequence,
                    "The store-generated cursor must carry the insertion sequence for equal timestamps."
                )
                XCTAssertTrue(seenCursors.insert(next).inserted,"Cursor must always advance.")
            }
            cursor = page.nextCursor
        } while cursor != nil

        XCTAssertEqual(received,expected)
        XCTAssertEqual(Set(received.map(\.id)).count,received.count)
        for pair in zip(received,received.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.0.occurredAt,pair.1.occurredAt)
        }
    }

    func testLegacyCursorResolvesRowSequenceAndRejectsAnotherFilteredScope() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Legacy cursor")
        for index in 0..<6 {
            _ = try context.task(in:project,title:"Legacy cursor \(index)")
        }

        let first = try store.activityLog(projectID:project.id,limit:2)
        let modernCursor = try XCTUnwrap(first.nextCursor)
        let legacyCursor = ActivityLogCursor(
            occurredAt:modernCursor.occurredAt,id:modernCursor.id
        )
        let modernSecond = try store.activityLog(
            projectID:project.id,after:modernCursor,limit:2
        )
        let legacySecond = try store.activityLog(
            projectID:project.id,after:legacyCursor,limit:2
        )
        XCTAssertEqual(legacySecond,modernSecond)

        let other = try context.project("Foreign cursor")
        _ = try context.task(in:other,title:"Foreign event")
        let foreignEntry = try XCTUnwrap(
            store.activityLog(projectID:other.id,limit:1).entries.first
        )
        XCTAssertThrowsError(try store.activityLog(
            projectID:project.id,
            after:ActivityLogCursor(occurredAt:foreignEntry.occurredAt,id:foreignEntry.id),
            limit:2
        ))
    }

    func testActorActionEntitySourceAndDateFiltersCompose() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Filters")
        let member = try store.createTeamMember(input:TeamMemberInput(displayName:"Фильтруемый актёр"))
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        store.setAuthorizationPrincipal(.member(member.id))
        let taskID = try context.task(in:project,title:"Filter task")
        try store.setStatus(id:taskID,status:"done")
        _ = try store.setTaskSchedule(
            taskID:taskID,startDate:"2026-11-01",dueDate:"2026-11-02"
        )

        store.setAuthorizationPrincipal(.localAdministrator)
        let memberEvents = try store.activityLog(
            projectID:project.id,
            filter:ActivityLogFilter(
                actorMemberID:member.id,
                actions:[.statusChanged,.deadlineChanged],
                entityKinds:[.task],sources:[.localUser]
            ),limit:100
        ).entries
        XCTAssertEqual(Set(memberEvents.map(\.action)),[.statusChanged,.deadlineChanged])
        XCTAssertTrue(memberEvents.allSatisfy { $0.actorMemberID == member.id })
        XCTAssertTrue(memberEvents.allSatisfy { $0.entityKind == .task })
        XCTAssertTrue(memberEvents.allSatisfy { $0.source == .localUser })

        let lower = try XCTUnwrap(memberEvents.map(\.occurredAt).min())
        let upper = try XCTUnwrap(memberEvents.map(\.occurredAt).max())
        let bounded = try store.activityLog(
            projectID:project.id,
            filter:ActivityLogFilter(
                actorMemberID:member.id,
                actions:[.statusChanged,.deadlineChanged],
                entityKinds:[.task],sources:[.localUser],
                fromOccurredAt:lower,throughOccurredAt:upper
            ),limit:100
        ).entries
        XCTAssertEqual(bounded,memberEvents)
    }

    func testTaskHistoryIncludesOnlyRequestedTaskAndItsDependencyEvents() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Task history")
        let predecessorID = try context.task(in:project,title:"Dependency")
        let requestedID = try context.task(in:project,title:"Requested")
        let unrelatedID = try context.task(in:project,title:"Unrelated")
        try store.setStatus(id:requestedID,status:"done")
        try store.setStatus(id:unrelatedID,status:"done")
        _ = try store.addTaskDependency(taskID:requestedID,predecessorID:predecessorID)

        let history = try store.activityLog(
            projectID:project.id,taskID:requestedID,limit:200
        ).entries
        XCTAssertTrue(history.contains {
            $0.entityKind == .task && $0.entityID == String(requestedID) && $0.action == .created
        })
        XCTAssertTrue(history.contains {
            $0.entityKind == .task && $0.entityID == String(requestedID) &&
                $0.action == .statusChanged
        })
        XCTAssertTrue(history.contains {
            $0.entityKind == .taskDependency && $0.action == .dependencyAdded
        })
        XCTAssertFalse(history.contains {
            $0.entityKind == .task && $0.entityID == String(unrelatedID)
        })
        XCTAssertTrue(history.allSatisfy { $0.projectID == project.id })
    }

    func testInvalidLimitCursorAndDateRangeAreRejected() throws {
        let context = try ActivityLogTestContext(name:#function)
        let project = try context.project("Invalid query")
        let otherProject = try context.project("Other query scope")
        let otherTask = try context.task(in:otherProject)
        XCTAssertThrowsError(try context.store.activityLog(projectID:project.id,limit:0))
        XCTAssertThrowsError(try context.store.activityLog(projectID:project.id,limit:201))
        XCTAssertThrowsError(try context.store.activityLog(
            projectID:project.id,
            filter:ActivityLogFilter(fromOccurredAt:"not-a-date"),limit:10
        ))
        XCTAssertThrowsError(try context.store.activityLog(
            projectID:project.id,
            filter:ActivityLogFilter(fromOccurredAt:"2026-12-01T03:00:00+03:00"),limit:10
        ),"Lexical range queries must accept only the canonical UTC spelling.")
        XCTAssertThrowsError(try context.store.activityLog(
            projectID:project.id,
            filter:ActivityLogFilter(
                fromOccurredAt:"2026-12-02T00:00:00Z",
                throughOccurredAt:"2026-12-01T00:00:00Z"
            ),limit:10
        ))
        XCTAssertThrowsError(try context.store.activityLog(
            projectID:project.id,
            after:ActivityLogCursor(occurredAt:"invalid",id:TeamEntityID()),limit:10
        ))
        XCTAssertThrowsError(try context.store.activityLog(
            projectID:project.id,
            after:ActivityLogCursor(
                occurredAt:"2026-12-01T03:00:00+03:00",id:TeamEntityID()
            ),limit:10
        ))
        XCTAssertThrowsError(try context.store.activityLog(
            projectID:project.id,taskID:otherTask,limit:10
        ))
    }
}
