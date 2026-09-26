import Foundation
import XCTest
@testable import PlannerCore

final class PlanInvalidationRegressionTests: XCTestCase {
    private var directory: URL!
    private var store: PlannerStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlanInvalidationRegression-\(UUID().uuidString)", isDirectory: true)
        store = try PlannerStore(
            url: directory.appendingPathComponent("planner.sqlite3"),
            backupBeforeNative: false
        )
    }

    override func tearDownWithError() throws {
        store = nil
        if directory != nil {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func task(_ title: String, project: String) -> TaskInput {
        TaskInput(
            title: title,
            project: project,
            result: "Проверяемый результат",
            minutes: 30,
            priority: 2
        )
    }

    private func settings(_ day: String, project: String = "") -> PlanSettings {
        PlanSettings(day: day, start: "10:00", end: "12:00", project: project)
    }

    private func consideredIDs(_ plan: DayPlan) -> Set<Int64> {
        Set(plan.blocks.compactMap(\.task_id)).union(plan.remaining.map(\.task_id))
    }

    func testCompletingPredecessorInvalidatesAffectedAndGlobalPlansOnly() throws {
        let predecessorID = try store.addTask(task("Подготовить API", project: "Платформа"))
        let dependentID = try store.addTask(task("Подключить API", project: "Платформа"))
        let independentID = try store.addTask(task("Подготовить баннер", project: "Маркетинг"))
        _ = try store.updateTaskPlanning(
            taskID: dependentID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [predecessorID]
        )

        let affected = settings("2026-09-27", project: "Платформа")
        let global = settings("2026-09-28")
        let independent = settings("2026-09-29", project: "Маркетинг")
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [predecessorID])
        XCTAssertEqual(
            consideredIDs(try store.savePlan(global)),
            [predecessorID, independentID]
        )
        let independentPlan = try store.savePlan(independent)

        try store.changeTaskState(id: predecessorID, change: .completed)

        XCTAssertNil(
            try store.plan(day: affected.day),
            "The project cache omitted the dependent and must be rebuilt when it becomes eligible."
        )
        XCTAssertNil(try store.plan(day: global.day))
        XCTAssertEqual(try store.plan(day: independent.day), independentPlan)
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [dependentID])
    }

    func testReopeningPredecessorInvalidatesPlanContainingNowBlockedDependent() throws {
        let predecessorID = try store.addTask(task("Подготовить API", project: "Платформа"))
        let dependentID = try store.addTask(task("Подключить API", project: "Платформа"))
        _ = try store.updateTaskPlanning(
            taskID: predecessorID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [],
            details: TaskPlanningDetailsInput(state: .in_progress)
        )
        _ = try store.updateTaskPlanning(
            taskID: dependentID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [predecessorID]
        )
        try store.changeTaskState(id: predecessorID, change: .completed)

        let affected = settings("2026-09-27", project: "Платформа")
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [dependentID])

        // The predecessor already has the in-progress workflow state. Therefore
        // this transition exercises status invalidation rather than relying on a
        // second planning-details write to clear the cache accidentally.
        try store.changeTaskState(id: predecessorID, change: .inProgress)

        XCTAssertNil(try store.plan(day: affected.day))
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [predecessorID])
    }

    func testImplicitParentReopenInvalidatesPlansOfItsDependents() throws {
        let parentID = try store.addTask(task("Завершённый контейнер", project: "Платформа"))
        let originalChildID = try store.addSubtask(
            task("Готовый шаг", project: "Будет унаследован"),
            to: parentID
        )
        let dependentID = try store.addTask(task("Выпустить результат", project: "Платформа"))
        _ = try store.updateTaskPlanning(
            taskID: dependentID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [parentID]
        )
        try store.changeTaskState(id: originalChildID, change: .completed)
        try store.changeTaskState(id: parentID, change: .completed)

        let affected = settings("2026-09-27", project: "Платформа")
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [dependentID])

        _ = try store.addSubtask(
            task("Новый незавершённый шаг", project: "Будет унаследован"),
            to: parentID
        )

        XCTAssertEqual(try store.task(id: parentID)?.status, "todo")
        XCTAssertNil(
            try store.plan(day: affected.day),
            "Reopening a completed parent must also block tasks which depend on that parent."
        )
        XCTAssertFalse(consideredIDs(try store.savePlan(affected)).contains(dependentID))
    }

    func testDeletingArchivedPredecessorInvalidatesAffectedAndGlobalPlansOnly() throws {
        let predecessorID = try store.addTask(task("Устаревший API", project: "Платформа"))
        let dependentID = try store.addTask(task("Подключить API", project: "Платформа"))
        let independentID = try store.addTask(task("Подготовить баннер", project: "Маркетинг"))
        _ = try store.updateTaskPlanning(
            taskID: dependentID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [predecessorID]
        )
        try store.changeTaskState(id: predecessorID, change: .archived)

        let affected = settings("2026-09-27", project: "Платформа")
        let global = settings("2026-09-28")
        let independent = settings("2026-09-29", project: "Маркетинг")
        XCTAssertTrue(consideredIDs(try store.savePlan(affected)).isEmpty)
        XCTAssertEqual(consideredIDs(try store.savePlan(global)), [independentID])
        let independentPlan = try store.savePlan(independent)

        try store.deleteTask(id: predecessorID)

        XCTAssertNil(
            try store.plan(day: affected.day),
            "Deleting an omitted predecessor must expose its dependent through a rebuilt plan."
        )
        XCTAssertNil(try store.plan(day: global.day))
        XCTAssertEqual(try store.plan(day: independent.day), independentPlan)
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [dependentID])
    }

    func testMovingRootToAnotherProjectInvalidatesPlansAfterDependenciesAreCleared() throws {
        let predecessorID = try store.addTask(task("Будущий API", project: "Платформа"))
        let dependentID = try store.addTask(task("Подключить API", project: "Платформа"))
        _ = try store.addTask(task("Подготовить баннер", project: "Маркетинг"))
        _ = try store.updateTaskPlanning(
            taskID: predecessorID,
            stageID: nil,
            startDate: "2026-10-10",
            dueDate: "2026-10-10",
            manualBlockReason: "",
            predecessorIDs: []
        )
        _ = try store.updateTaskPlanning(
            taskID: dependentID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [predecessorID]
        )

        let affected = settings("2026-09-27", project: "Платформа")
        let independent = settings("2026-09-29", project: "Маркетинг")
        XCTAssertTrue(consideredIDs(try store.savePlan(affected)).isEmpty)
        let independentPlan = try store.savePlan(independent)

        var moved = try XCTUnwrap(store.task(id: predecessorID)).input
        moved.project = "Инфраструктура"
        try store.updateTask(id: predecessorID, input: moved)

        XCTAssertNil(try store.plan(day: affected.day))
        XCTAssertEqual(try store.plan(day: independent.day), independentPlan)
        XCTAssertTrue(try store.taskPlanning(taskID: dependentID).predecessor_ids.isEmpty)
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [dependentID])
    }

    func testMovingSubtaskAcrossProjectsInvalidatesPlansAfterDependenciesAreCleared() throws {
        let oldParentID = try store.addTask(task("Старый контейнер", project: "Платформа"))
        let predecessorID = try store.addSubtask(
            task("Будущий API", project: "Будет унаследован"),
            to: oldParentID
        )
        let dependentID = try store.addTask(task("Подключить API", project: "Платформа"))
        let newParentID = try store.addTask(task("Новый контейнер", project: "Инфраструктура"))
        _ = try store.updateTaskPlanning(
            taskID: predecessorID,
            stageID: nil,
            startDate: "2026-10-10",
            dueDate: "2026-10-10",
            manualBlockReason: "",
            predecessorIDs: []
        )
        _ = try store.updateTaskPlanning(
            taskID: dependentID,
            stageID: nil,
            startDate: "",
            dueDate: "",
            manualBlockReason: "",
            predecessorIDs: [predecessorID]
        )

        let affected = settings("2026-09-27", project: "Платформа")
        XCTAssertTrue(consideredIDs(try store.savePlan(affected)).isEmpty)

        try store.moveSubtask(id: predecessorID, to: newParentID)

        XCTAssertNil(try store.plan(day: affected.day))
        XCTAssertTrue(try store.taskPlanning(taskID: dependentID).predecessor_ids.isEmpty)
        XCTAssertEqual(consideredIDs(try store.savePlan(affected)), [oldParentID, dependentID])
    }

    func testPromotingOnlyChildInvalidatesPlanWhichOmittedTheWholeHierarchy() throws {
        let parentID = try store.addTask(task("Контейнер", project: "Платформа"))
        let childID = try store.addSubtask(
            task("Будущий шаг", project: "Будет унаследован"),
            to: parentID
        )
        let independentID = try store.addTask(task("Независимая задача", project: "Платформа"))
        _ = try store.updateTaskPlanning(
            taskID: childID,
            stageID: nil,
            startDate: "2026-10-10",
            dueDate: "2026-10-10",
            manualBlockReason: "",
            predecessorIDs: []
        )

        let affected = settings("2026-09-27", project: "Платформа")
        XCTAssertEqual(
            consideredIDs(try store.savePlan(affected)),
            [independentID],
            "The parent is a container and its only child is not eligible yet."
        )

        try store.moveSubtask(id: childID, to: nil)

        XCTAssertNil(
            try store.plan(day: affected.day),
            "Promoting the only child makes its old parent eligible even though no hierarchy ID was cached."
        )
        XCTAssertEqual(
            consideredIDs(try store.savePlan(affected)),
            [parentID, independentID]
        )
    }

    func testSameParentReorderAndNoOpKeepCachedPlan() throws {
        let parentID = try store.addTask(task("Контейнер", project: "Платформа"))
        let firstID = try store.addSubtask(task("Первый шаг", project: "Платформа"), to: parentID)
        _ = try store.addSubtask(task("Второй шаг", project: "Платформа"), to: parentID)
        let affected = settings("2026-09-27", project: "Платформа")
        let cached = try store.savePlan(affected)

        try store.moveSubtask(id: firstID, to: parentID, at: 1)
        XCTAssertEqual(try store.plan(day: affected.day), cached)

        try store.moveSubtask(id: firstID, to: parentID, at: 1)
        XCTAssertEqual(try store.plan(day: affected.day), cached)
    }
}
