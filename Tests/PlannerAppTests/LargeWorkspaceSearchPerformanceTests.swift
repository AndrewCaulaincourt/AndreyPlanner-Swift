import XCTest
@testable import PlannerApp
@testable import PlannerCore

/// Guards the workspace-wide search against accidental quadratic work as the
/// number of persisted entities grows. The data is deterministic so the same
/// queries and ranking are exercised locally and in CI.
final class LargeWorkspaceSearchPerformanceTests:XCTestCase {
    func testGlobalSearchIndexHandlesTenThousandTasks() {
        let projectCount = 80
        let taskCount = 10_000
        let projects = (1...projectCount).map { number in
            PlannerProject(
                id:Int64(number),name:String(format:"Нагрузочный проект %03d",number),
                goal:"Выпустить стабильную версию платформы \(number)",
                definition_of_done:"Критические сценарии проверены",
                owner:"Команда \(number%8)"
            )
        }
        let tasks = (1...taskCount).map { number in
            let projectNumber = ((number-1)%projectCount)+1
            return PlannerTask(
                id:Int64(number),
                input:TaskInput(
                    title:String(format:"Синтетическая задача %05d",number),
                    project:String(format:"Нагрузочный проект %03d",projectNumber),
                    result:"Проверяемый результат для API модуля \(number)",
                    minutes:30,priority:(number%3)+1,
                    due_date:number%4 == 0 ? "2026-10-15" : ""
                ),
                status:number%7 == 0 ? "done" : "todo"
            )
        }

        let indexStart = ProcessInfo.processInfo.systemUptime
        let index = GlobalSearchIndex(projects:projects,tasks:tasks,planning:[],materials:[])
        let indexElapsed = ProcessInfo.processInfo.systemUptime-indexStart

        XCTAssertEqual(index.items.count,projectCount+taskCount)
        XCTAssertLessThan(indexElapsed,5,"Индекс 10 000 задач строился \(indexElapsed) с")

        let searchStart = ProcessInfo.processInfo.systemUptime
        var hitCount = 0
        for number in stride(from:137,through:9_863,by:421) {
            let query = String(format:"задача %05d",number)
            let hits = index.search(query,scope:.tasks,limit:20)
            XCTAssertEqual(hits.first?.item.title,String(format:"Синтетическая задача %05d",number))
            hitCount += hits.count
        }
        let searchElapsed = ProcessInfo.processInfo.systemUptime-searchStart

        XCTAssertGreaterThan(hitCount,0)
        XCTAssertLessThan(searchElapsed,3,"Серия запросов по 10 000 задач заняла \(searchElapsed) с")
        print("PERFORMANCE global-search: \(taskCount) tasks, index=\(String(format:"%.3f",indexElapsed))s, queries=\(String(format:"%.3f",searchElapsed))s")
    }
}
