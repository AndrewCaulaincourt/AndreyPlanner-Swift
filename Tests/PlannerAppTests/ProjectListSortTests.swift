import XCTest
@testable import PlannerApp
@testable import PlannerCore

final class ProjectListSortTests:XCTestCase {
    func testNearestDeadlineUsesActiveTaskAndIgnoresDoneInvalidAndArchivedFamily() throws {
        let project = PlannerProject(
            id:1,name:"Проект",planned_end_date:"2026-10-30"
        )
        let tasks = [
            task(id:1,due:"2026-09-22"),
            task(id:2,due:"2026-09-01",status:"done"),
            task(id:3,due:"2026-09-02",status:"archived"),
            task(id:4,due:"2026-09-03",parent:3),
            task(id:5,due:"не дата")
        ]

        XCTAssertEqual(
            projectListNearestDeadline(projectName:"Проект",project:project,tasks:tasks),
            try XCTUnwrap(PlannerClock.date("2026-09-22"))
        )
    }

    func testNearestDeadlineFallsBackToProjectEndAndNilSortKeyStaysNil() throws {
        let project = PlannerProject(
            id:1,name:"Проект",planned_end_date:"2026-11-05"
        )
        XCTAssertEqual(
            projectListNearestDeadline(projectName:"Проект",project:project,tasks:[]),
            try XCTUnwrap(PlannerClock.date("2026-11-05"))
        )
        XCTAssertNil(projectListNearestDeadline(projectName:"Без срока",project:nil,tasks:[]))
    }

    func testLatestActivityIncludesTaskAndPlanningTimestamps() throws {
        let project = PlannerProject(
            id:1,name:"Проект",created_at:"2026-09-01T08:00:00Z",
            updated_at:"2026-09-02T08:00:00Z"
        )
        let task = PlannerTask(
            id:1,input:TaskInput(title:"Задача",project:"Проект"),
            created_at:"2026-09-03T08:00:00Z",updated_at:"2026-09-04T08:00:00Z"
        )
        let planning = TaskPlanning(
            task_id:1,project_id:1,created_at:"2026-09-05T08:00:00Z",
            updated_at:"2026-09-06T08:00:00Z"
        )
        let unrelated = TaskPlanning(
            task_id:99,project_id:99,created_at:"2026-12-01T08:00:00Z",
            updated_at:"2026-12-02T08:00:00Z"
        )

        XCTAssertEqual(
            projectListLatestActivity(
                projectName:"Проект",project:project,tasks:[task],planning:[planning,unrelated]
            ),
            try XCTUnwrap(PlannerClock.timestampDate("2026-09-06T08:00:00Z"))
        )
    }

    private func task(id:Int64,due:String,status:String = "todo",parent:Int64? = nil) -> PlannerTask {
        PlannerTask(
            id:id,input:TaskInput(title:"Задача \(id)",project:"Проект",due_date:due),
            status:status,parent_task_id:parent,subtask_position:parent == nil ? nil : 0
        )
    }
}
