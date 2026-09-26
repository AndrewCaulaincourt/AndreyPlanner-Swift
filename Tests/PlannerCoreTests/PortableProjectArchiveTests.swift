import XCTest
import Foundation
@testable import PlannerCore

final class PortableProjectArchiveTests: XCTestCase {
    private var directory: URL!
    private var store: PlannerStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "portable-project-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        store = try PlannerStore(
            url: directory.appendingPathComponent("planner.sqlite3"),
            backupBeforeNative: false
        )
    }

    override func tearDownWithError() throws {
        store = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func simpleRecord() -> PortableProjectRecord {
        let stamp = "2026-09-19T10:00:00Z"
        return PortableProjectRecord(
            project: PortableProject(
                input: ProjectInput(name: "Платформа"),
                created_at: stamp, updated_at: stamp
            ),
            tasks: [
                PortableProjectTask(
                    ref: 1,
                    input: TaskInput(title: "Собрать API", project: "Платформа"),
                    status: .todo, created_at: stamp, updated_at: stamp
                )
            ]
        )
    }

    func testPortableProjectRecordUsesLocalReferencesAndOmitsPrivateMaterialData() throws {
        let created = try store.createProject(
            input: ProjectInput(
                name: "Платформа", goal: "Надёжный релиз",
                definition_of_done: "MVP принят", state: .active,
                planned_start_date: "2026-09-19", planned_end_date: "2026-10-20",
                accent: .indigo, owner: "Андрей"
            ),
            initialStages: [
                ProjectStageInput(name: "Разработка", state: .active, wip_limit: 3),
                ProjectStageInput(name: "Тестирование", state: .planned)
            ]
        )
        let projectID = created.project.id
        let stages = try store.projectStages(projectID: projectID)
        let parent = try store.addTask(TaskInput(
            title: "API", project: "Платформа", result: "Рабочий контракт",
            minutes: 90, priority: 1, due_date: "2026-09-25"
        ))
        let child = try store.addSubtask(TaskInput(
            title: "Тесты", project: "Другое", result: "Green",
            minutes: 30, priority: 2, due_date: "2026-09-24"
        ), to: parent)
        _ = try store.updateTaskPlanning(
            taskID: parent, stageID: stages[0].id, startDate: "2026-09-20",
            dueDate: "2026-09-25", manualBlockReason: "", predecessorIDs: [],
            details: TaskPlanningDetailsInput(
                kind: .feature, state: .in_progress, assignee: "Андрей",
                story_points: 5, labels: ["api"], description: "Новый endpoint",
                schedule_mode: .task
            )
        )
        _ = try store.addProjectNote(
            input: ProjectNoteInput(
                title: "ADR", body: "Используем REST", kind: .decision,
                stage_id: stages[0].id, is_pinned: true, status: .resolved
            ), to: projectID
        )
        let secretPath = "/Users/private/secret-spec.pdf"
        let secretBookmark = Data("opaque-secret-bookmark".utf8)
        _ = try store.addProjectMaterials([
            try ProjectMaterialInput(
                display_name: "spec.pdf", content_type: "com.adobe.pdf", byte_size: 42,
                bookmark_data: secretBookmark, last_known_path: secretPath,
                file_identity: "1:2:3:4"
            ).validated()
        ], to: projectID)

        let export = try store.portableProjectExport(projectID: projectID)
        let record = export.record

        XCTAssertEqual(record.project.input, created.project.input)
        XCTAssertEqual(record.stages.map(\.ref), [1, 2])
        XCTAssertEqual(record.tasks.map(\.ref), [1, 2])
        XCTAssertEqual(record.tasks.first(where: { $0.ref == 2 })?.parent_ref, 1)
        XCTAssertEqual(record.tasks.first(where: { $0.ref == 2 })?.subtask_position, 0)
        XCTAssertEqual(record.tasks.first(where: { $0.ref == 1 })?.planning.stage_ref, 1)
        XCTAssertEqual(record.notes.first?.stage_ref, 1)
        XCTAssertNil(record.notes.first?.input.stage_id)
        XCTAssertEqual(record.materials.first?.ref, 1)
        XCTAssertEqual(export.sourceMaterials.first?.bookmark_data, secretBookmark)
        XCTAssertEqual(export.sourceMaterials.first?.last_known_path, secretPath)

        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(json.contains(secretPath))
        XCTAssertFalse(json.contains("opaque-secret-bookmark"))
        XCTAssertFalse(json.contains("1:2:3:4"))
        XCTAssertNoThrow(try record.validated())
        _ = child
    }

    func testManifestRequiresOneVerifiedPayloadPerMaterial() throws {
        var record = simpleRecord()
        record.materials = [
            PortableProjectMaterial(
                ref: 1, display_name: "spec.pdf", content_type: "com.adobe.pdf",
                byte_size: 42, position: 0,
                created_at: "2026-09-19T10:00:00Z",
                updated_at: "2026-09-19T10:00:00Z"
            )
        ]
        let digest = String(repeating: "a", count: 64)
        let manifest = PortableProjectArchiveManifest(
            archive_id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            exported_at: "2026-09-19T10:00:00Z", record: record,
            material_payloads: [
                PortableProjectMaterialPayload(ref: 1, byte_size: 42, sha256: digest)
            ]
        )
        XCTAssertNoThrow(try manifest.validated())
        XCTAssertEqual(manifest.material_payloads[0].relativePath, "materials/000001.data")

        var missing = manifest
        missing.material_payloads = []
        XCTAssertThrowsError(try missing.validated())

        var wrongSize = manifest
        wrongSize.material_payloads[0].byte_size = 41
        XCTAssertThrowsError(try wrongSize.validated())

        var badDigest = manifest
        badDigest.material_payloads[0].sha256 = String(repeating: "A", count: 64)
        XCTAssertThrowsError(try badDigest.validated())

        var future = manifest
        future.format_version = 2
        XCTAssertThrowsError(try future.validated())
    }

    func testArchiveValidationRejectsInt64MaximumMaterialSizeWithoutOverflow() throws {
        let stamp = "2026-09-19T10:00:00Z"
        var record = simpleRecord()
        record.materials = [
            PortableProjectMaterial(
                ref:1,display_name:"small.bin",content_type:"public.data",
                byte_size:1,position:0,created_at:stamp,updated_at:stamp
            ),
            PortableProjectMaterial(
                ref:2,display_name:"oversized.bin",content_type:"public.data",
                byte_size:Int64.max,position:1,created_at:stamp,updated_at:stamp
            )
        ]
        XCTAssertThrowsError(try record.validated())

        let digest = String(repeating:"a",count:64)
        let manifest = PortableProjectArchiveManifest(
            exported_at:stamp,record:record,material_payloads:[
                PortableProjectMaterialPayload(ref:1,byte_size:1,sha256:digest),
                PortableProjectMaterialPayload(ref:2,byte_size:Int64.max,sha256:digest)
            ]
        )
        XCTAssertThrowsError(try manifest.validated())
    }

    func testRecordValidationRejectsInvalidGraphAndDatabaseIdentifiers() throws {
        let stamp = "2026-09-19T10:00:00Z"
        var record = simpleRecord()
        record.tasks.append(PortableProjectTask(
            ref: 2, parent_ref: 1, subtask_position: 0,
            input: TaskInput(title: "Подзадача", project: "Платформа"),
            status: .todo, created_at: stamp, updated_at: stamp
        ))
        record.dependencies = [
            PortableProjectDependency(task_ref: 1, predecessor_ref: 2, created_at: stamp)
        ]
        XCTAssertThrowsError(try record.validated(),
                             "A parent-child dependency must never enter an archive.")

        record.dependencies = []
        record.tasks[1].parent_ref = 999
        XCTAssertThrowsError(try record.validated())

        record.tasks[1].parent_ref = 1
        record.tasks[1].input.project = "Другой проект"
        XCTAssertThrowsError(try record.validated())

        record.tasks[1].input.project = "Платформа"
        record.notes = [
            PortableProjectNote(
                ref: 1,
                input: ProjectNoteInput(
                    title: "Решение", body: "Принято", stage_id: 123
                ),
                position: 0, created_at: stamp, updated_at: stamp
            )
        ]
        XCTAssertThrowsError(try record.validated(),
                             "SQLite stage IDs must not leak into a portable record.")

        var invalidCompletion = simpleRecord()
        invalidCompletion.tasks[0].status = .done
        XCTAssertThrowsError(try invalidCompletion.validated())
        invalidCompletion.tasks[0].completed_at = stamp
        XCTAssertNoThrow(try invalidCompletion.validated())
        invalidCompletion.tasks[0].status = .archived
        XCTAssertThrowsError(try invalidCompletion.validated())
    }

    func testRecordValidationRejectsDependencyCycleAndPositionGaps() throws {
        let stamp = "2026-09-19T10:00:00Z"
        var record = simpleRecord()
        record.tasks.append(PortableProjectTask(
            ref: 2,
            input: TaskInput(title: "Клиент", project: "Платформа"),
            status: .todo, created_at: stamp, updated_at: stamp
        ))
        record.dependencies = [
            PortableProjectDependency(task_ref: 1, predecessor_ref: 2, created_at: stamp),
            PortableProjectDependency(task_ref: 2, predecessor_ref: 1, created_at: stamp)
        ]
        XCTAssertThrowsError(try record.validated())

        record.dependencies = []
        record.stages = [
            PortableProjectStage(
                ref: 1, input: ProjectStageInput(name: "MVP"), position: 2,
                created_at: stamp, updated_at: stamp
            )
        ]
        XCTAssertThrowsError(try record.validated())
    }

    func testPortableImportRoundTripPreservesPlanningAndArchivedNoteState() throws {
        let created = try store.createProject(
            input: ProjectInput(
                name: "Платформа", goal: "Выпустить API",
                definition_of_done: "Контракт принят", state: .active,
                planned_start_date: "2026-09-19", planned_end_date: "2026-10-20",
                accent: .purple, owner: "Мария"
            ),
            initialStages: [
                ProjectStageInput(
                    name: "Разработка", goal: "Готовый backend", state: .active,
                    planned_start_date: "2026-09-19", planned_end_date: "2026-10-01",
                    accent: .blue, wip_limit: 2, owner: "Андрей"
                ),
                ProjectStageInput(name: "Тестирование", state: .planned)
            ]
        )
        let stages = created.stages
        let specification = try store.addTask(TaskInput(
            title: "Спецификация", project: "Платформа", result: "OpenAPI",
            minutes: 30, priority: 1, due_date: "2026-09-20"
        ))
        try store.setStatus(id: specification, status: "done")
        let implementation = try store.addTask(TaskInput(
            title: "Реализовать API", project: "Платформа", result: "Рабочий endpoint",
            minutes: 120, priority: 1, due_date: "2026-09-27"
        ))
        _ = try store.addSubtask(TaskInput(
            title: "Интеграционные тесты", project: "Не сохранять", result: "Green",
            minutes: 45, priority: 2, due_date: "2026-09-26"
        ), to: implementation)
        _ = try store.updateTaskPlanning(
            taskID: implementation, stageID: stages[0].id,
            startDate: "2026-09-21", dueDate: "2026-09-27",
            manualBlockReason: "", predecessorIDs: [specification],
            details: TaskPlanningDetailsInput(
                kind: .feature, state: .in_progress, assignee: "Андрей",
                story_points: 8, labels: ["backend"], description: "REST endpoint",
                schedule_mode: .task
            )
        )
        let note = try store.addProjectNote(
            input: ProjectNoteInput(
                title: "ADR", body: "REST вместо GraphQL", kind: .decision,
                stage_id: stages[0].id, is_pinned: true, status: .resolved,
                owner: "Мария", tags: ["architecture"],
                decision_rationale: "Проще поддержка", decision_date: "2026-09-19"
            ), to: created.project.id
        )
        _ = try store.setProjectNoteArchived(id: note.id, isArchived: true)
        let sourceMaterial = try ProjectMaterialInput(
            display_name: "spec.pdf", content_type: "com.adobe.pdf", byte_size: 42,
            bookmark_data: Data("source-bookmark".utf8),
            last_known_path: "/source/spec.pdf", file_identity: "source-file"
        ).validated()
        _ = try store.addProjectMaterials([sourceMaterial], to: created.project.id)
        _ = try store.addMessage(role: "user", content: "Не экспортировать")

        let sourceExport = try store.portableProjectExport(projectID: created.project.id)
        XCTAssertEqual(sourceExport.record.notes.first?.archive_previous_status, .resolved)
        XCTAssertNotNil(sourceExport.record.notes.first?.archived_at)

        let destination = try PlannerStore(
            url: directory.appendingPathComponent("destination.sqlite3"),
            backupBeforeNative: false
        )
        let importedMaterial = try ProjectMaterialInput(
            display_name: "spec.pdf", content_type: "com.adobe.pdf", byte_size: 42,
            bookmark_data: Data("destination-bookmark".utf8),
            last_known_path: "/destination/spec.pdf", file_identity: "destination-file"
        ).validated()
        let imported = try destination.importPortableProject(
            sourceExport.record, materialInputs: [1: importedMaterial]
        )

        XCTAssertEqual(imported.importedName, "Платформа")
        XCTAssertEqual(imported.materials.first?.bookmark_data, importedMaterial.bookmark_data)
        XCTAssertEqual(try destination.messages(), [])
        let roundTrip = try destination.portableProjectExport(
            projectID: imported.planning.project.id
        )
        XCTAssertEqual(roundTrip.record, sourceExport.record)
        XCTAssertEqual(roundTrip.sourceMaterials.first?.last_known_path,
                       importedMaterial.last_known_path)

        let archivedNote = try XCTUnwrap(imported.planning.notes.first)
        XCTAssertEqual(archivedNote.status, .archived)
        let restored = try destination.setProjectNoteArchived(
            id: archivedNote.id, isArchived: false
        )
        XCTAssertEqual(restored.status, .resolved)
    }

    func testPortableImportCreatesUniqueProjectNameForEveryCollision() throws {
        let existing = try store.createProject(input: ProjectInput(name: "Платформа"))

        let second = try store.importPortableProject(simpleRecord(), materialInputs: [:])
        let third = try store.importPortableProject(simpleRecord(), materialInputs: [:])

        XCTAssertEqual(existing.project.name, "Платформа")
        XCTAssertEqual(second.importedName, "Платформа (2)")
        XCTAssertEqual(third.importedName, "Платформа (3)")
        XCTAssertEqual(second.planning.tasks.map(\.project), ["Платформа (2)"])
        XCTAssertEqual(third.planning.tasks.map(\.project), ["Платформа (3)"])
        XCTAssertEqual(Set(try store.projects().map(\.id)).count, 3)
    }

    func testDuplicateProjectRemapsOwnedGraphAndLeavesArchivedSourceUntouched() throws {
        let source = try store.createProject(
            input:ProjectInput(
                name:"Платформа",goal:"Надёжный релиз",
                definition_of_done:"Проверки зелёные",state:.paused,
                planned_start_date:"2026-09-19",planned_end_date:"2026-10-01",
                accent:.indigo,owner:"Андрей"
            ),
            initialStages:[ProjectStageInput(
                name:"Разработка",goal:"Готовый backend",state:.active,
                planned_start_date:"2026-09-19",planned_end_date:"2026-09-27",
                accent:.blue,wip_limit:2,owner:"Мария"
            )]
        )
        let stageID = try XCTUnwrap(source.stages.first?.id)
        let predecessorID = try store.addTask(TaskInput(
            title:"Спецификация",project:"Платформа",result:"OpenAPI",
            minutes:30,priority:1,due_date:"2026-09-20"
        ))
        let implementationID = try store.addTask(TaskInput(
            title:"Реализация",project:"Платформа",result:"Рабочий endpoint",
            minutes:120,priority:1,due_date:"2026-09-27"
        ))
        _ = try store.addSubtask(TaskInput(
            title:"Интеграционные тесты",project:"Платформа",result:"Green",
            minutes:45,priority:2,due_date:"2026-09-26"
        ),to:implementationID)
        _ = try store.updateTaskPlanning(
            taskID:implementationID,stageID:stageID,startDate:"2026-09-21",
            dueDate:"2026-09-27",manualBlockReason:"",predecessorIDs:[predecessorID],
            details:TaskPlanningDetailsInput(
                kind:.feature,state:.in_progress,assignee:"Андрей",story_points:8,
                labels:["backend"],description:"REST endpoint",schedule_mode:.task
            )
        )
        _ = try store.addProjectNote(
            input:ProjectNoteInput(
                title:"ADR",body:"REST вместо GraphQL",kind:.decision,
                stage_id:stageID,is_pinned:true,status:.resolved
            ),to:source.project.id
        )
        let materialInput = try ProjectMaterialInput(
            display_name:"spec.pdf",content_type:"com.adobe.pdf",byte_size:42,
            bookmark_data:Data("bookmark".utf8),last_known_path:"/source/spec.pdf",
            file_identity:"shared-source-file"
        ).validated()
        let sourceMaterial = try XCTUnwrap(
            store.addProjectMaterials([materialInput],to:source.project.id).first
        )
        _ = try store.setProjectArchived(id:source.project.id,isArchived:true)

        let copied = try store.duplicateProject(projectID:source.project.id)

        XCTAssertEqual(copied.importedName,"Платформа — копия")
        XCTAssertNotEqual(copied.planning.project.id,source.project.id)
        XCTAssertFalse(copied.planning.project.isArchived)
        XCTAssertEqual(copied.planning.project.goal,source.project.goal)
        XCTAssertEqual(copied.planning.project.definition_of_done,source.project.definition_of_done)
        XCTAssertEqual(copied.planning.project.state,source.project.state)
        XCTAssertEqual(copied.planning.project.owner,source.project.owner)
        XCTAssertEqual(copied.planning.stages.map(\.input),source.stages.map(\.input))
        XCTAssertTrue(Set(copied.planning.stages.map(\.id)).isDisjoint(with:Set(source.stages.map(\.id))))

        let sourcePlanning = try store.projectPlanning(projectID:source.project.id)
        XCTAssertTrue(sourcePlanning.project.isArchived)
        XCTAssertEqual(sourcePlanning.tasks.count,3)
        XCTAssertEqual(copied.planning.tasks.count,3)
        XCTAssertEqual(Set(copied.planning.tasks.map(\.project)),[copied.importedName])
        XCTAssertTrue(Set(copied.planning.tasks.map(\.id)).isDisjoint(
            with:Set(sourcePlanning.tasks.map(\.id))
        ))
        let copiedImplementation = try XCTUnwrap(
            copied.planning.tasks.first(where:{ $0.title == "Реализация" })
        )
        let copiedChild = try XCTUnwrap(
            copied.planning.tasks.first(where:{ $0.title == "Интеграционные тесты" })
        )
        XCTAssertEqual(copiedChild.parent_task_id,copiedImplementation.id)
        let copiedDependency = try XCTUnwrap(copied.planning.dependencies.first)
        XCTAssertEqual(copiedDependency.task_id,copiedImplementation.id)
        XCTAssertEqual(
            copied.planning.tasks.first(where:{ $0.id == copiedDependency.predecessor_task_id })?.title,
            "Спецификация"
        )
        XCTAssertEqual(copied.planning.notes.map(\.title),["ADR"])
        XCTAssertNotEqual(copied.planning.notes.first?.id,sourcePlanning.notes.first?.id)
        let copiedMaterial = try XCTUnwrap(copied.materials.first)
        XCTAssertNotEqual(copiedMaterial.id,sourceMaterial.id)
        XCTAssertEqual(copiedMaterial.project_id,copied.planning.project.id)
        XCTAssertEqual(copiedMaterial.input,sourceMaterial.input)

        let secondCopy = try store.duplicateProject(projectID:source.project.id)
        XCTAssertEqual(secondCopy.importedName,"Платформа — копия (2)")
    }

    func testPortableImportRollsBackEveryTableOnLateFailure() throws {
        let stamp = "2026-09-19T10:00:00Z"
        var record = simpleRecord()
        record.stages = [
            PortableProjectStage(
                ref: 1, input: ProjectStageInput(name: "Разработка"), position: 0,
                created_at: stamp, updated_at: stamp
            )
        ]
        record.tasks[0].planning.stage_ref = 1
        record.tasks[0].planning.created_at = stamp
        record.tasks[0].planning.updated_at = stamp
        record.notes = [
            PortableProjectNote(
                ref: 1, stage_ref: 1,
                input: ProjectNoteInput(title: "Риск", body: "Срок", kind: .risk),
                position: 0, created_at: stamp, updated_at: stamp
            )
        ]
        record.materials = [
            PortableProjectMaterial(
                ref: 1, display_name: "risk.txt", content_type: "public.text",
                byte_size: 4, position: 0, created_at: stamp, updated_at: stamp
            )
        ]
        let material = try ProjectMaterialInput(
            display_name: "risk.txt", content_type: "public.text", byte_size: 4,
            bookmark_data: Data("bookmark".utf8), last_known_path: "/tmp/risk.txt",
            file_identity: "late-failure-file"
        ).validated()
        let beforeProjects = try store.projects()
        let beforeTasks = try store.tasks(includeArchived: true)
        store.recoveryCheckpointForTesting = { checkpoint in
            if checkpoint == "portableImport.beforeCommit" {
                throw PlannerError.storage("Принудительная ошибка импорта.")
            }
        }
        XCTAssertThrowsError(try store.importPortableProject(
            record, materialInputs: [1: material], proposedName: "Атомарный"
        ))
        store.recoveryCheckpointForTesting = nil

        XCTAssertEqual(try store.projects(), beforeProjects)
        XCTAssertEqual(try store.tasks(includeArchived: true), beforeTasks)
        XCTAssertNil(try store.project(named: "Атомарный"))
        XCTAssertEqual(try store.allProjectMaterials(), [])
    }

    func testPortableImportRejectsMissingOrMismatchedMaterialBeforeMutation() throws {
        let stamp = "2026-09-19T10:00:00Z"
        var record = simpleRecord()
        record.materials = [
            PortableProjectMaterial(
                ref: 1, display_name: "spec.pdf", content_type: "com.adobe.pdf",
                byte_size: 42, position: 0, created_at: stamp, updated_at: stamp
            )
        ]
        XCTAssertThrowsError(try store.importPortableProject(record, materialInputs: [:]))

        let wrong = try ProjectMaterialInput(
            display_name: "other.pdf", content_type: "com.adobe.pdf", byte_size: 42,
            bookmark_data: Data("bookmark".utf8), last_known_path: "/tmp/other.pdf",
            file_identity: "other-file"
        ).validated()
        XCTAssertThrowsError(try store.importPortableProject(
            record, materialInputs: [1: wrong]
        ))
        XCTAssertTrue(try store.projects().isEmpty)
        XCTAssertTrue(try store.tasks(includeArchived: true).isEmpty)
    }

    func testLegacyV1ArchivedNoteWithoutHistoryUsesSafeDraftFallback() throws {
        let stamp = "2026-09-19T10:00:00Z"
        var record = simpleRecord()
        record.notes = [
            PortableProjectNote(
                ref: 1,
                input: ProjectNoteInput(
                    title: "Черновик", body: "", status: .archived
                ),
                position: 0, created_at: stamp, updated_at: stamp
            )
        ]
        let imported = try store.importPortableProject(record, materialInputs: [:])
        let archived = try XCTUnwrap(imported.planning.notes.first)
        let restored = try store.setProjectNoteArchived(id: archived.id, isArchived: false)
        XCTAssertEqual(restored.status, .draft)
    }
}
