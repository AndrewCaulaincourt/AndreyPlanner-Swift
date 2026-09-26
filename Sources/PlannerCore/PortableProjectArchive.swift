import Foundation

/// A database-independent, project-scoped snapshot. References are dense,
/// one-based numbers local to this record; SQLite identifiers never leave the
/// store. Global chat, day plans and events deliberately do not belong here.
public struct PortableProjectRecord: Codable, Equatable, Sendable {
    public var project: PortableProject
    public var stages: [PortableProjectStage]
    public var tasks: [PortableProjectTask]
    public var dependencies: [PortableProjectDependency]
    public var notes: [PortableProjectNote]
    public var materials: [PortableProjectMaterial]

    public init(project: PortableProject, stages: [PortableProjectStage] = [],
                tasks: [PortableProjectTask] = [],
                dependencies: [PortableProjectDependency] = [],
                notes: [PortableProjectNote] = [],
                materials: [PortableProjectMaterial] = []) {
        self.project = project
        self.stages = stages
        self.tasks = tasks
        self.dependencies = dependencies
        self.notes = notes
        self.materials = materials
    }

    @discardableResult
    public func validated() throws -> PortableProjectRecord {
        try PortableProjectArchiveValidation.validate(record: self)
        return self
    }
}

public struct PortableProject: Codable, Equatable, Sendable {
    public var input: ProjectInput
    public var created_at: String
    public var updated_at: String

    public init(input: ProjectInput, created_at: String, updated_at: String) {
        self.input = input
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

public struct PortableProjectStage: Codable, Equatable, Sendable {
    public var ref: Int
    public var input: ProjectStageInput
    public var position: Int
    public var created_at: String
    public var updated_at: String

    public init(ref: Int, input: ProjectStageInput, position: Int,
                created_at: String, updated_at: String) {
        self.ref = ref
        self.input = input
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

public enum PortableProjectTaskStatus: String, Codable, CaseIterable, Sendable {
    case todo
    case done
    case archived
}

public struct PortableTaskPlanning: Codable, Equatable, Sendable {
    public var stage_ref: Int?
    public var start_date: String
    public var manual_block_reason: String
    public var details: TaskPlanningDetailsInput
    public var created_at: String
    public var updated_at: String

    public init(stage_ref: Int? = nil, start_date: String = "",
                manual_block_reason: String = "",
                details: TaskPlanningDetailsInput = TaskPlanningDetailsInput(),
                created_at: String = "", updated_at: String = "") {
        self.stage_ref = stage_ref
        self.start_date = start_date
        self.manual_block_reason = manual_block_reason
        self.details = details
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

public struct PortableProjectTask: Codable, Equatable, Sendable {
    public var ref: Int
    public var parent_ref: Int?
    public var subtask_position: Int?
    public var input: TaskInput
    public var status: PortableProjectTaskStatus
    public var planning: PortableTaskPlanning
    public var created_at: String
    public var updated_at: String
    public var completed_at: String?

    public init(ref: Int, parent_ref: Int? = nil, subtask_position: Int? = nil,
                input: TaskInput, status: PortableProjectTaskStatus,
                planning: PortableTaskPlanning = PortableTaskPlanning(),
                created_at: String, updated_at: String, completed_at: String? = nil) {
        self.ref = ref
        self.parent_ref = parent_ref
        self.subtask_position = subtask_position
        self.input = input
        self.status = status
        self.planning = planning
        self.created_at = created_at
        self.updated_at = updated_at
        self.completed_at = completed_at
    }
}

public struct PortableProjectDependency: Codable, Equatable, Sendable {
    public var task_ref: Int
    public var predecessor_ref: Int
    public var created_at: String

    public init(task_ref: Int, predecessor_ref: Int, created_at: String) {
        self.task_ref = task_ref
        self.predecessor_ref = predecessor_ref
        self.created_at = created_at
    }
}

/// `input.stage_id` is always nil in an archive. `stage_ref` carries the
/// portable relationship and is remapped during import.
public struct PortableProjectNote: Codable, Equatable, Sendable {
    public var ref: Int
    public var stage_ref: Int?
    public var input: ProjectNoteInput
    /// The state restored when an archived note is unarchived. Older v1
    /// manifests may omit it; import then applies the safe legacy fallback.
    public var archive_previous_status: ProjectNoteStatus?
    /// Original archive transition time. It is separate from `updated_at`
    /// because an archived note can subsequently receive metadata edits.
    public var archived_at: String?
    public var position: Int
    public var created_at: String
    public var updated_at: String

    public init(ref: Int, stage_ref: Int? = nil, input: ProjectNoteInput,
                archive_previous_status: ProjectNoteStatus? = nil,
                archived_at: String? = nil,
                position: Int, created_at: String, updated_at: String) {
        self.ref = ref
        self.stage_ref = stage_ref
        self.input = input
        self.archive_previous_status = archive_previous_status
        self.archived_at = archived_at
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

/// Safe metadata only. Machine-local bookmark bytes, absolute paths and file
/// identities are intentionally absent. The matching payload is described by
/// `PortableProjectMaterialPayload` in the package manifest.
public struct PortableProjectMaterial: Codable, Equatable, Sendable {
    public var ref: Int
    public var display_name: String
    public var content_type: String
    public var byte_size: Int64
    public var position: Int
    public var created_at: String
    public var updated_at: String

    public init(ref: Int, display_name: String, content_type: String,
                byte_size: Int64, position: Int,
                created_at: String, updated_at: String) {
        self.ref = ref
        self.display_name = display_name
        self.content_type = content_type
        self.byte_size = byte_size
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

/// The App layer writes payload `ref == N` to the fixed package member
/// `materials/%06d.data`. No user-controlled path is stored in the manifest.
public struct PortableProjectMaterialPayload: Codable, Equatable, Sendable {
    public var ref: Int
    public var byte_size: Int64
    public var sha256: String

    public init(ref: Int, byte_size: Int64, sha256: String) {
        self.ref = ref
        self.byte_size = byte_size
        self.sha256 = sha256
    }

    public var relativePath: String {
        String(format: "materials/%06d.data", ref)
    }
}

public struct PortableProjectArchiveManifest: Codable, Equatable, Sendable {
    public static let currentType = "com.andreyplanner.project"
    public static let currentVersion = 1

    public var archive_type: String
    public var format_version: Int
    public var archive_id: UUID
    public var exported_at: String
    public var record: PortableProjectRecord
    public var material_payloads: [PortableProjectMaterialPayload]

    public init(archive_id: UUID = UUID(), exported_at: String = PlannerClock.now(),
                record: PortableProjectRecord,
                material_payloads: [PortableProjectMaterialPayload]) {
        archive_type = Self.currentType
        format_version = Self.currentVersion
        self.archive_id = archive_id
        self.exported_at = exported_at
        self.record = record
        self.material_payloads = material_payloads
    }

    @discardableResult
    public func validated() throws -> PortableProjectArchiveManifest {
        guard archive_type == Self.currentType else {
            throw PlannerError.invalid("Файл не является архивом проекта AndreyPlanner.")
        }
        guard format_version == Self.currentVersion else {
            throw PlannerError.invalid("Версия архива проекта не поддерживается.")
        }
        try PortableProjectArchiveValidation.timestamp(exported_at, name: "Дата экспорта")
        try record.validated()
        guard material_payloads.map(\.ref) == record.materials.indices.map({ $0 + 1 }) else {
            throw PlannerError.invalid("Список файлов архива проекта имеет неверный порядок.")
        }
        var totalPayloadBytes: Int64 = 0
        for (material, payload) in zip(record.materials, material_payloads) {
            guard material.ref == payload.ref, material.byte_size == payload.byte_size else {
                throw PlannerError.invalid("Размер файла в архиве проекта не совпадает с описанием.")
            }
            guard payload.byte_size >= 0,
                  payload.byte_size <= PortableProjectArchiveValidation.maximumMaterialBytes,
                  payload.sha256.utf8.count == 64,
                  payload.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw PlannerError.invalid("Контрольная сумма файла в архиве проекта некорректна.")
            }
            let (newTotal, overflow) = totalPayloadBytes.addingReportingOverflow(payload.byte_size)
            guard !overflow,
                  newTotal <= PortableProjectArchiveValidation.maximumTotalMaterialBytes else {
                throw PlannerError.invalid("Материалы архива проекта слишком велики.")
            }
            totalPayloadBytes = newTotal
        }
        return self
    }
}

/// The newly created database objects after importing a portable record. An
/// import never merges into an existing project; `planning.project.name` is
/// the actual (possibly suffixed) name selected inside the transaction.
public struct PortableProjectImportResult: Equatable, Sendable {
    public var planning: ProjectPlanning
    public var materials: [ProjectMaterial]

    public init(planning: ProjectPlanning, materials: [ProjectMaterial]) {
        self.planning = planning
        self.materials = materials
    }

    public var importedName: String { planning.project.name }
}

/// A transactionally consistent export handoff. `sourceMaterials` contains
/// machine-local bookmarks only so the App layer can read and package the
/// exact files whose safe metadata appears in `record`.
public struct PortableProjectExport: Equatable, Sendable {
    public var record: PortableProjectRecord
    public var sourceMaterials: [ProjectMaterial]

    public init(record: PortableProjectRecord, sourceMaterials: [ProjectMaterial]) {
        self.record = record
        self.sourceMaterials = sourceMaterials
    }
}

private enum PortableProjectArchiveValidation {
    static let maximumItems = 100_000
    static let maximumMaterialBytes: Int64 = 8 * 1024 * 1024 * 1024
    static let maximumTotalMaterialBytes: Int64 = 32 * 1024 * 1024 * 1024

    static func timestamp(_ value: String, name: String, optional: Bool = false) throws {
        if optional, value.isEmpty { return }
        guard value.utf8.count <= 64, !value.contains("\0"),
              PlannerClock.timestampDate(value) != nil else {
            throw PlannerError.invalid("Поле «\(name)» содержит некорректную дату и время.")
        }
    }

    static func denseRefs<T>(_ values: [T], ref: (T) -> Int, name: String) throws {
        guard values.count <= maximumItems,
              values.map(ref) == (values.isEmpty ? [] : Array(1...values.count)) else {
            throw PlannerError.invalid("\(name) архива проекта имеют неверный порядок.")
        }
    }

    static func canonical<T: Equatable>(_ value: T, _ validated: () throws -> T,
                                        name: String) throws {
        guard try validated() == value else {
            throw PlannerError.invalid("\(name) архива проекта не являются каноническими.")
        }
    }

    static func validate(record: PortableProjectRecord) throws {
        try canonical(record.project.input, { try record.project.input.validated() },
                      name: "Настройки проекта")
        try timestamp(record.project.created_at, name: "Дата создания проекта")
        try timestamp(record.project.updated_at, name: "Дата изменения проекта")

        try denseRefs(record.stages, ref: \.ref, name: "Этапы")
        guard record.stages.map(\.position) ==
                (record.stages.isEmpty ? [] : Array(0..<record.stages.count)) else {
            throw PlannerError.invalid("Порядок этапов архива проекта содержит пропуск.")
        }
        var stageNames: Set<String> = []
        for stage in record.stages {
            try canonical(stage.input, { try stage.input.validated() }, name: "Настройки этапа")
            let key = stage.input.name.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "ru_RU")
            )
            guard stageNames.insert(key).inserted else {
                throw PlannerError.invalid("Названия этапов архива проекта не должны повторяться.")
            }
            try timestamp(stage.created_at, name: "Дата создания этапа")
            try timestamp(stage.updated_at, name: "Дата изменения этапа")
        }

        try denseRefs(record.tasks, ref: \.ref, name: "Задачи")
        let taskByRef = Dictionary(uniqueKeysWithValues: record.tasks.map { ($0.ref, $0) })
        let stageRefs = Set(record.stages.map(\.ref))
        for task in record.tasks {
            try canonical(task.input, { try task.input.validated() }, name: "Поля задачи")
            guard task.input.project == record.project.input.name else {
                throw PlannerError.invalid("Задача архива относится к другому проекту.")
            }
            try timestamp(task.created_at, name: "Дата создания задачи")
            try timestamp(task.updated_at, name: "Дата изменения задачи")
            if let completed = task.completed_at {
                try timestamp(completed, name: "Дата завершения задачи")
            }
            guard (task.status == .done) == (task.completed_at != nil) else {
                throw PlannerError.invalid("Статус задачи не соответствует дате её завершения.")
            }
            if let parent = task.parent_ref {
                guard parent != task.ref, taskByRef[parent] != nil,
                      let position = task.subtask_position, position >= 0 else {
                    throw PlannerError.invalid("Повреждена связь задачи с родительской задачей.")
                }
                guard taskByRef[parent]?.parent_ref == nil else {
                    throw PlannerError.invalid("Архив содержит иерархию задач глубже одного уровня.")
                }
            } else if task.subtask_position != nil {
                throw PlannerError.invalid("Корневая задача не может иметь позицию подзадачи.")
            }
            if let stageRef = task.planning.stage_ref, !stageRefs.contains(stageRef) {
                throw PlannerError.invalid("Задача связана с неизвестным этапом архива.")
            }
            let start = try Validation.day(task.planning.start_date, optional: true)
            let reason = try Validation.text(
                task.planning.manual_block_reason,
                name: "Причина блокировки", limit: 600
            )
            guard start == task.planning.start_date,
                  reason == task.planning.manual_block_reason,
                  start.isEmpty || (!task.input.due_date.isEmpty && start <= task.input.due_date) else {
                throw PlannerError.invalid("Повреждены даты или причина блокировки задачи.")
            }
            try canonical(task.planning.details,
                          { try task.planning.details.validated() },
                          name: "Настройки планирования задачи")
            let details = task.planning.details
            let hasPlanning = task.planning.stage_ref != nil || !task.planning.start_date.isEmpty ||
                !task.planning.manual_block_reason.isEmpty || details.kind != .task ||
                details.state != .automatic || !details.assignee.isEmpty ||
                details.story_points != 0 || !details.labels.isEmpty ||
                !details.description.isEmpty || details.schedule_mode != .automatic
            if hasPlanning {
                try timestamp(task.planning.created_at, name: "Дата создания планирования")
                try timestamp(task.planning.updated_at, name: "Дата изменения планирования")
            } else {
                guard task.planning.created_at.isEmpty,task.planning.updated_at.isEmpty else {
                    throw PlannerError.invalid("Пустое планирование задачи содержит служебные даты.")
                }
            }
        }
        let groupedChildren = Dictionary(grouping: record.tasks.compactMap { task -> (Int, Int)? in
            guard let parent = task.parent_ref, let position = task.subtask_position else { return nil }
            return (parent, position)
        }, by: { $0.0 })
        for (_, children) in groupedChildren {
            guard children.map(\.1).sorted() == Array(0..<children.count) else {
                throw PlannerError.invalid("Порядок подзадач архива проекта содержит пропуск.")
            }
        }
        for parent in record.tasks where parent.status == .done {
            guard !record.tasks.contains(where: {
                $0.parent_ref == parent.ref && $0.status == .todo
            }) else {
                throw PlannerError.invalid("Завершённая задача содержит незавершённую подзадачу.")
            }
        }

        var edges: [Int: [Int]] = [:]
        var dependencyPairs: Set<String> = []
        for dependency in record.dependencies {
            guard taskByRef[dependency.task_ref] != nil,
                  taskByRef[dependency.predecessor_ref] != nil,
                  dependency.task_ref != dependency.predecessor_ref else {
                throw PlannerError.invalid("Повреждена зависимость задач архива проекта.")
            }
            let key = "\(dependency.task_ref):\(dependency.predecessor_ref)"
            guard dependencyPairs.insert(key).inserted else {
                throw PlannerError.invalid("Зависимость задач архива проекта повторяется.")
            }
            let task = taskByRef[dependency.task_ref]
            let predecessor = taskByRef[dependency.predecessor_ref]
            guard task?.parent_ref != dependency.predecessor_ref,
                  predecessor?.parent_ref != dependency.task_ref else {
                throw PlannerError.invalid("Зависимость связывает родительскую задачу с её подзадачей.")
            }
            edges[dependency.task_ref, default: []].append(dependency.predecessor_ref)
            try timestamp(dependency.created_at, name: "Дата создания зависимости")
        }
        var visiting: Set<Int> = []
        var visited: Set<Int> = []
        func visit(_ ref: Int) throws {
            if visited.contains(ref) { return }
            guard visiting.insert(ref).inserted else {
                throw PlannerError.invalid("В зависимостях задач архива обнаружен цикл.")
            }
            for predecessor in edges[ref] ?? [] { try visit(predecessor) }
            visiting.remove(ref)
            visited.insert(ref)
        }
        for ref in taskByRef.keys { try visit(ref) }

        try denseRefs(record.notes, ref: \.ref, name: "Заметки")
        guard record.notes.map(\.position) ==
                (record.notes.isEmpty ? [] : Array(0..<record.notes.count)) else {
            throw PlannerError.invalid("Порядок заметок архива проекта содержит пропуск.")
        }
        for note in record.notes {
            guard note.input.stage_id == nil else {
                throw PlannerError.invalid("Заметка архива содержит локальный идентификатор базы.")
            }
            if let stageRef = note.stage_ref, !stageRefs.contains(stageRef) {
                throw PlannerError.invalid("Заметка связана с неизвестным этапом архива.")
            }
            try canonical(note.input, { try note.input.validated() }, name: "Поля заметки")
            if note.input.status == .archived {
                if let previous = note.archive_previous_status, previous == .archived {
                    throw PlannerError.invalid("Повреждено предыдущее состояние архивной заметки.")
                }
                if let archivedAt = note.archived_at {
                    try timestamp(archivedAt, name: "Дата архивации заметки")
                }
                guard (note.archive_previous_status == nil) == (note.archived_at == nil) else {
                    throw PlannerError.invalid("История архивной заметки заполнена не полностью.")
                }
            } else {
                guard note.archive_previous_status == nil,note.archived_at == nil else {
                    throw PlannerError.invalid("Неархивная заметка содержит историю архива.")
                }
            }
            try timestamp(note.created_at, name: "Дата создания заметки")
            try timestamp(note.updated_at, name: "Дата изменения заметки")
        }

        try denseRefs(record.materials, ref: \.ref, name: "Материалы")
        guard record.materials.map(\.position) ==
                (record.materials.isEmpty ? [] : Array(0..<record.materials.count)) else {
            throw PlannerError.invalid("Порядок материалов архива проекта содержит пропуск.")
        }
        var totalMaterialBytes: Int64 = 0
        for material in record.materials {
            let displayName = try Validation.text(
                material.display_name, name: "Имя файла", limit: 255, required: true
            )
            let contentType = try Validation.text(
                material.content_type, name: "Тип файла", limit: 255
            )
            guard displayName == material.display_name,
                  contentType == material.content_type,
                  material.byte_size >= 0,
                  material.byte_size <= maximumMaterialBytes else {
                throw PlannerError.invalid("Повреждены метаданные материала проекта.")
            }
            let (newTotal, overflow) = totalMaterialBytes.addingReportingOverflow(
                material.byte_size
            )
            guard !overflow, newTotal <= maximumTotalMaterialBytes else {
                throw PlannerError.invalid("Материалы проекта слишком велики для архива.")
            }
            totalMaterialBytes = newTotal
            try timestamp(material.created_at, name: "Дата создания материала")
            try timestamp(material.updated_at, name: "Дата изменения материала")
        }
    }
}
