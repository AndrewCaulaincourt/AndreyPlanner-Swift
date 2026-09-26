import Foundation
import XCTest
@testable import PlannerApp
@testable import PlannerCore

final class GlobalSearchTests:XCTestCase {
    func testNormalizerIsCaseWidthDiacriticAndPunctuationInsensitive() {
        XCTAssertEqual(GlobalSearchNormalizer.normalize("  ЁКРАН—API / Авторизация!  "),"екран api авторизация")
        XCTAssertEqual(GlobalSearchNormalizer.normalize("ＡＰＩ\n  План"),"api план")
        XCTAssertEqual(GlobalSearchNormalizer.normalize("---"),"")
    }

    func testIndexContainsProjectsRootTasksSubtasksNotesAndMaterialsWithStableActions() throws {
        let active = project(id:1,name:"Планировщик")
        let archived = project(id:2,name:"Старый сайт",archived:true)
        let root = task(id:10,title:"Собрать API",project:"Планировщик")
        let child = task(id:11,title:"Дочерняя проверка",project:"Планировщик",parent:10)
        let archivedTask = task(id:12,title:"Сверить наследие",project:"Старый сайт")
        let note = ProjectNote(
            id:20,project_id:1,
            input:ProjectNoteInput(
                title:"Решение по архитектуре",body:"Используем локальную базу SQLite",
                kind:.decision,tags:["backend"]
            ),position:0
        )
        let material = ProjectMaterial(
            id:30,project_id:1,
            input:try ProjectMaterialInput(
                display_name:"README API.pdf",content_type:"com.adobe.pdf",byte_size:42,
                bookmark_data:Data([1]),last_known_path:"/private/secret/README API.pdf",
                file_identity:"fixture"
            ).validated(),position:0
        )
        let snapshot = ProjectPlanning(
            project:active,stages:[],tasks:[root,child],task_planning:[],dependencies:[],notes:[note]
        )
        let index = GlobalSearchIndex(
            projects:[active,archived],tasks:[root,child,archivedTask],planning:[snapshot],materials:[material]
        )

        XCTAssertEqual(index.items.count,7)
        XCTAssertEqual(index.count(for:.project),2)
        XCTAssertEqual(index.count(for:.task),3)
        XCTAssertEqual(index.count(for:.note),1)
        XCTAssertEqual(index.count(for:.material),1)

        let childHit = try XCTUnwrap(index.search("дочерняя").first)
        XCTAssertEqual(childHit.item.action,.task(taskID:11,projectID:1,projectName:"Планировщик"))
        XCTAssertTrue(childHit.item.subtitle.contains("Подзадача"))

        let noteHit = try XCTUnwrap(index.search("sqlite архитектуре").first)
        XCTAssertEqual(noteHit.item.action,.note(noteID:20,projectID:1,projectName:"Планировщик"))

        let materialHit = try XCTUnwrap(index.search("readme").first)
        XCTAssertEqual(materialHit.item.action,.material(materialID:30,projectID:1,projectName:"Планировщик"))
        XCTAssertFalse(materialHit.item.subtitle.contains("private"))
        XCTAssertTrue(index.search("private").isEmpty)
        XCTAssertTrue(index.search("secret").isEmpty)
        XCTAssertTrue(index.search("fixture").isEmpty)

        let archivedHit = try XCTUnwrap(index.search("наследие").first)
        XCTAssertTrue(archivedHit.item.isProjectArchived)
        XCTAssertEqual(archivedHit.item.action,.task(taskID:12,projectID:2,projectName:"Старый сайт"))
    }

    func testTaskPlanningMetadataAndEffectiveStatusAreSearchable() throws {
        let project = project(id:1,name:"Планировщик")
        let task = task(id:10,title:"Подготовить релиз",project:"Планировщик")
        let stage = ProjectStage(id:21,project_id:1,name:"Стабилизация",position:0)
        let taskPlanning = TaskPlanning(
            task_id:task.id,project_id:project.id,stage_id:stage.id,
            start_date:"2026-09-20",due_date:"2026-09-24",
            manual_block_reason:"Ждём окно публикации",kind:.technical_debt,state:.testing,
            assignee:"Мария",story_points:8,labels:["backend","release"],
            description:"Проверить миграцию токенов",schedule_mode:.milestone
        )
        let snapshot = ProjectPlanning(
            project:project,stages:[stage],tasks:[task],task_planning:[taskPlanning],dependencies:[]
        )
        let index = GlobalSearchIndex(
            projects:[project],tasks:[task],planning:[snapshot],materials:[]
        )

        for query in [
            "мария","backend","миграцию токенов","стабилизация","техдолг",
            "тестирование","окно публикации","контрольная точка","8 story points"
        ] {
            XCTAssertEqual(index.search(query,scope:.tasks).map(\.item.id),["task:10"],query)
        }
        let blocked = try XCTUnwrap(index.search("заблокировано",scope:.tasks).first)
        XCTAssertEqual(blocked.item.id,"task:10")
        XCTAssertTrue(blocked.item.subtitle.contains("Заблокировано"))
    }

    func testExactTitleRanksBeforePrefixBodyAndProjectMatches() {
        let project = project(id:1,name:"Релиз")
        let exact = task(id:1,title:"Авторизация",project:"Релиз")
        let prefix = task(id:2,title:"Авторизация API",project:"Релиз")
        let body = task(id:3,title:"Документация",project:"Релиз",result:"Авторизация описана")
        let index = GlobalSearchIndex(projects:[project],tasks:[body,prefix,exact],planning:[],materials:[])

        XCTAssertEqual(index.search("авторизация").map(\.item.id),["task:1","task:2","task:3"])
    }

    func testEveryTokenMustMatchScopeAndLimitAreAppliedAfterRanking() {
        let plannerProject = project(id:1,name:"Планировщик",goal:"Локальная база")
        let matching = task(id:1,title:"Проверить базу",project:"Планировщик")
        let missingProjectToken = task(id:2,title:"Проверить базу",project:"Другое")
        let otherProject = project(id:2,name:"Другое")
        let index = GlobalSearchIndex(
            projects:[plannerProject,otherProject],tasks:[matching,missingProjectToken],planning:[],materials:[]
        )

        XCTAssertEqual(index.search("планировщик баз").map(\.item.id),["project:1","task:1"])
        XCTAssertEqual(index.search("баз",scope:.projects).map(\.item.id),["project:1"])
        XCTAssertEqual(index.search("баз",scope:.tasks,limit:1).map(\.item.id),["task:1"])
        XCTAssertTrue(index.search("   ").isEmpty)
        XCTAssertTrue(index.search("баз",limit:0).isEmpty)
    }

    func testPlanningAndTopLevelTaskCollectionsAreDeduplicated() {
        let project = project(id:1,name:"Проект")
        let stale = task(id:1,title:"Старое название",project:"Проект")
        let current = task(id:1,title:"Новое название",project:"Проект")
        let planning = ProjectPlanning(
            project:project,stages:[],tasks:[stale],task_planning:[],dependencies:[],notes:[]
        )
        let index = GlobalSearchIndex(
            projects:[project],tasks:[current],planning:[planning],materials:[]
        )

        XCTAssertEqual(index.count(for:.task),1)
        XCTAssertTrue(index.search("старое").isEmpty)
        XCTAssertEqual(index.search("новое").first?.item.id,"task:1")
    }

    private func project(id:Int64,name:String,goal:String = "",archived:Bool = false) -> PlannerProject {
        PlannerProject(
            id:id,name:name,goal:goal,archived_at:archived ? "2026-09-19T12:00:00Z" : nil
        )
    }

    private func task(id:Int64,title:String,project:String,result:String = "",parent:Int64? = nil) -> PlannerTask {
        PlannerTask(
            id:id,input:TaskInput(title:title,project:project,result:result),
            parent_task_id:parent,subtask_position:parent == nil ? nil : 0
        )
    }
}
