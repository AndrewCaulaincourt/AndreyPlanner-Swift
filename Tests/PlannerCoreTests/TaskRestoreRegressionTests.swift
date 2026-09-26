import XCTest
import Foundation
@testable import PlannerCore

final class TaskRestoreRegressionTests: XCTestCase {
    private var directory: URL!
    private var databaseURL: URL!
    private var store: PlannerStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TaskRestoreRegression-\(UUID().uuidString)", isDirectory: true)
        databaseURL = directory.appendingPathComponent("planner.sqlite3")
        store = try PlannerStore(url: databaseURL, backupBeforeNative: false)
    }

    override func tearDownWithError() throws {
        store = nil
        if directory != nil {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func taskInput(_ title: String, project: String = "Restore") -> TaskInput {
        TaskInput(
            title: title,
            project: project,
            result: "Проверяемый результат",
            minutes: 30,
            priority: 2
        )
    }

    private func consideredTaskIDs(_ plan: DayPlan) -> Set<Int64> {
        Set(plan.blocks.compactMap(\.task_id)).union(plan.remaining.map(\.task_id))
    }

    func testRestoreWithUnfinishedPredecessorPreservesWorkflowBlockerAndDependency() throws {
        let predecessorID = try store.addTask(taskInput("Подготовить API"))
        let taskID = try store.addTask(taskInput("Проверить интеграцию"))
        _ = try store.updateTaskPlanning(
            taskID: taskID,
            stageID: nil,
            startDate: "2026-09-27",
            dueDate: "2026-09-29",
            manualBlockReason: "Ждём доступ к стенду",
            predecessorIDs: [predecessorID],
            details: TaskPlanningDetailsInput(state: .testing)
        )

        try store.changeTaskState(id: taskID, change: .archived)
        try store.changeTaskState(id: taskID, change: .restored)

        // Reopen the database so the assertions cover persisted state rather
        // than values retained by the first store instance.
        let reopened = try PlannerStore(url: databaseURL, backupBeforeNative: false)
        let task = try XCTUnwrap(reopened.task(id: taskID))
        let planning = try reopened.taskPlanning(taskID: taskID)
        XCTAssertEqual(task.status, "todo")
        XCTAssertEqual(planning.state, .testing)
        XCTAssertEqual(planning.manual_block_reason, "Ждём доступ к стенду")
        XCTAssertEqual(planning.predecessor_ids, [predecessorID])
        XCTAssertEqual(try reopened.task(id: predecessorID)?.status, "todo")
        XCTAssertEqual(
            taskExecutionStatus(
                taskStatus: task.status,
                workflowState: planning.state,
                isBlocked: !planning.manual_block_reason.isEmpty ||
                    planning.predecessor_ids.contains(predecessorID)
            ),
            .blocked,
            "Restoring must expose the task as blocked instead of rejecting it or clearing planning."
        )
    }

    func testRestoreRejectsTaskWhichIsNotArchivedWithoutChangingIt() throws {
        let taskID = try store.addTask(taskInput("Открытая задача"))
        _ = try store.updateTaskPlanning(
            taskID: taskID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "Ждём решение",
            predecessorIDs: [],
            details: TaskPlanningDetailsInput(state: .testing)
        )
        let beforeTask = try XCTUnwrap(store.task(id: taskID))
        let beforePlanning = try store.taskPlanning(taskID: taskID)

        XCTAssertThrowsError(try store.changeTaskState(id: taskID, change: .restored)) { error in
            XCTAssertEqual(
                error as? PlannerError,
                .invalid("Задача не находится в архиве.")
            )
        }

        XCTAssertEqual(try store.task(id: taskID), beforeTask)
        XCTAssertEqual(try store.taskPlanning(taskID: taskID), beforePlanning)
    }

    func testArchivedParentBlocksChildRestoreAtomicallyUntilParentIsRestored() throws {
        let parentID = try store.addTask(taskInput("Родительская задача"))
        let childID = try store.addSubtask(taskInput("Подзадача"), to: parentID)
        _ = try store.updateTaskPlanning(
            taskID: childID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "Сохраняемая причина",
            predecessorIDs: [],
            details: TaskPlanningDetailsInput(state: .testing)
        )
        try store.changeTaskState(id: childID, change: .archived)
        try store.changeTaskState(id: parentID, change: .archived)
        let childPlanning = try store.taskPlanning(taskID: childID)

        XCTAssertThrowsError(try store.changeTaskState(id: childID, change: .restored)) { error in
            XCTAssertEqual(
                error as? PlannerError,
                .invalid("Сначала восстанови родительскую задачу из архива.")
            )
        }
        XCTAssertEqual(try store.task(id: parentID, includeArchived: true)?.status, "archived")
        XCTAssertEqual(try store.task(id: childID, includeArchived: true)?.status, "archived")
        XCTAssertEqual(try store.taskPlanning(taskID: childID), childPlanning)

        try store.changeTaskState(id: parentID, change: .restored)
        XCTAssertEqual(try store.task(id: parentID)?.status, "todo")
        XCTAssertEqual(try store.task(id: childID, includeArchived: true)?.status, "archived")

        try store.changeTaskState(id: childID, change: .restored)
        XCTAssertEqual(try store.task(id: childID)?.status, "todo")
        XCTAssertEqual(try store.taskPlanning(taskID: childID), childPlanning)
    }

    func testRestoredChildReopensCompletedParent() throws {
        let parentID = try store.addTask(taskInput("Завершённый контейнер"))
        let childID = try store.addSubtask(taskInput("Архивная подзадача"), to: parentID)
        try store.changeTaskState(id: childID, change: .archived)
        try store.changeTaskState(id: parentID, change: .completed)
        XCTAssertEqual(try store.task(id: parentID)?.status, "done")
        XCTAssertNotNil(try store.task(id: parentID)?.completed_at)

        try store.changeTaskState(id: childID, change: .restored)

        XCTAssertEqual(try store.task(id: childID)?.status, "todo")
        XCTAssertEqual(try store.task(id: parentID)?.status, "todo")
        XCTAssertNil(try store.task(id: parentID)?.completed_at)
    }

    func testRestoringParentInvalidatesCachedPlanWhichOmittedItsChildren() throws {
        let parentID = try store.addTask(taskInput("Контейнер"))
        let childID = try store.addSubtask(taskInput("Исполнимый шаг"), to: parentID)
        let settings = PlanSettings(
            day: "2026-09-27",
            start: "10:00",
            end: "12:00",
            project: "Restore"
        )
        XCTAssertEqual(consideredTaskIDs(try store.savePlan(settings)), [childID])

        try store.changeTaskState(id: parentID, change: .archived)
        XCTAssertNil(try store.plan(day: settings.day))
        XCTAssertTrue(consideredTaskIDs(try store.savePlan(settings)).isEmpty)

        try store.changeTaskState(id: parentID, change: .restored)
        XCTAssertNil(
            try store.plan(day: settings.day),
            "A cached empty plan must be rebuilt after restoring a container whose child became visible."
        )
        XCTAssertEqual(consideredTaskIDs(try store.savePlan(settings)), [childID])
    }
}
