import Foundation

/// Safe, database-independent identity for a historical dependency whose one
/// or both task rows no longer exist in the exported project snapshot.
/// The surviving endpoint remains a dense task ref; deleted SQLite IDs never
/// leave the source database.
enum PortableActivityDependencyTombstone:String,Sendable {
    case entityDeleted = "dependency-entity-deleted"
    case relatedDeleted = "dependency-related-deleted"
    case bothDeleted = "dependency-both-deleted"
}

/// A database-independent, project-scoped snapshot. References are dense,
/// one-based numbers local to this record; SQLite identifiers never leave the
/// store. Safe project-scoped activity is included; global chat, day plans and
/// raw legacy events deliberately do not belong here.
public struct PortableProjectRecord: Codable, Equatable, Sendable {
    public var project: PortableProject
    public var stages: [PortableProjectStage]
    public var tasks: [PortableProjectTask]
    public var dependencies: [PortableProjectDependency]
    public var notes: [PortableProjectNote]
    public var materials: [PortableProjectMaterial]
    /// First-class discussions and sprint planning introduced by archive v4.
    /// Nil is reserved for v1-v3 input; empty arrays are authoritative in v4.
    public var comments: [PortableProjectComment]?
    public var sprints: [PortableProjectSprint]?
    public var sprint_assignments: [PortableTaskSprintAssignment]?
    /// Project-scoped roster and responsibilities only. Authoritative access
    /// records and private directory fields deliberately stay outside the
    /// package; a source role is carried only for an explicit import preview.
    /// A missing value is the exact representation decoded from a v1 archive.
    public var team: PortableProjectTeam?
    /// Project-scoped activity history introduced by archive format v3. Nil is
    /// reserved for v1/v2 input; an empty array is an authoritative v3 history.
    public var activity: [PortableProjectActivityEvent]?

    public init(project: PortableProject, stages: [PortableProjectStage] = [],
                tasks: [PortableProjectTask] = [],
                dependencies: [PortableProjectDependency] = [],
                notes: [PortableProjectNote] = [],
                materials: [PortableProjectMaterial] = [],
                comments: [PortableProjectComment]? = nil,
                sprints: [PortableProjectSprint]? = nil,
                sprint_assignments: [PortableTaskSprintAssignment]? = nil,
                team: PortableProjectTeam? = nil,
                activity: [PortableProjectActivityEvent]? = nil) {
        self.project = project
        self.stages = stages
        self.tasks = tasks
        self.dependencies = dependencies
        self.notes = notes
        self.materials = materials
        self.comments = comments
        self.sprints = sprints
        self.sprint_assignments = sprint_assignments
        self.team = team
        self.activity = activity
    }

    @discardableResult
    public func validated() throws -> PortableProjectRecord {
        try PortableProjectArchiveValidation.validate(record: self)
        return self
    }
}

/// Safe project-history representation. Database identifiers are replaced by
/// dense refs for live project entities. `entity_key` is limited to portable
/// non-database keys such as a day string or a tombstone label.
public struct PortableProjectActivityEvent: Codable, Equatable, Sendable {
    public var ref: Int
    public var actor_member_ref: Int?
    public var actor_display_name: String
    public var actor_kind: ProjectAuditActorKind
    public var authorization_action: ProjectAuthorizationAction
    public var entity_kind: ActivityLogEntityKind
    public var entity_ref: Int?
    public var related_entity_ref: Int?
    public var entity_key: String?
    public var action: ActivityLogAction
    public var source: ActivityLogSource
    public var occurred_at: String
    public var changed_fields_json: String
    public var correlation_ref: Int?

    public init(ref:Int,actor_member_ref:Int? = nil,actor_display_name:String,
                actor_kind:ProjectAuditActorKind,
                authorization_action:ProjectAuthorizationAction,
                entity_kind:ActivityLogEntityKind,entity_ref:Int? = nil,
                related_entity_ref:Int? = nil,entity_key:String? = nil,
                action:ActivityLogAction,source:ActivityLogSource,
                occurred_at:String,changed_fields_json:String = "{}",
                correlation_ref:Int? = nil) {
        self.ref = ref
        self.actor_member_ref = actor_member_ref
        self.actor_display_name = actor_display_name
        self.actor_kind = actor_kind
        self.authorization_action = authorization_action
        self.entity_kind = entity_kind
        self.entity_ref = entity_ref
        self.related_entity_ref = related_entity_ref
        self.entity_key = entity_key
        self.action = action
        self.source = source
        self.occurred_at = occurred_at
        self.changed_fields_json = changed_fields_json
        self.correlation_ref = correlation_ref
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

public struct PortableProjectSprint: Codable, Equatable, Sendable {
    public var ref: Int
    public var input: ProjectSprintInput
    public var archived_previous_state: ProjectSprintState?
    public var position: Int
    public var created_at: String
    public var updated_at: String
    public var version: Int64
    public init(ref:Int,input:ProjectSprintInput,
                archived_previous_state:ProjectSprintState? = nil,position:Int,created_at:String,
                updated_at:String,version:Int64 = 1) {
        self.ref = ref
        self.input = input
        self.archived_previous_state = archived_previous_state
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
        self.version = version
    }
}

public struct PortableTaskSprintAssignment: Codable, Equatable, Sendable {
    public var task_ref: Int
    public var sprint_ref: Int
    public var created_at: String
    public var updated_at: String
    public init(task_ref:Int,sprint_ref:Int,created_at:String,updated_at:String) {
        self.task_ref = task_ref
        self.sprint_ref = sprint_ref
        self.created_at = created_at
        self.updated_at = updated_at
    }
}

public struct PortableProjectComment: Codable, Equatable, Sendable {
    public var ref: Int
    public var task_ref: Int?
    public var parent_ref: Int?
    public var author_member_ref: Int?
    public var author_display_name: String
    public var body: String
    /// Nil is the legacy v4 representation. Current v5 archives always write
    /// authoritative (possibly empty) portable references.
    public var mentioned_member_refs: [Int]?
    public var member_link_refs: [Int]?
    public var task_link_refs: [Int]?
    public var stage_link_refs: [Int]?
    public var material_link_refs: [Int]?
    public var created_at: String
    public var updated_at: String
    public var edited_at: String?
    public var deleted_at: String?
    public var version: Int64
    public init(ref:Int,task_ref:Int? = nil,parent_ref:Int? = nil,
                author_member_ref:Int? = nil,author_display_name:String,body:String,
                mentioned_member_refs:[Int]? = [],member_link_refs:[Int]? = [],
                task_link_refs:[Int]? = [],stage_link_refs:[Int]? = [],
                material_link_refs:[Int]? = [],created_at:String,updated_at:String,
                edited_at:String? = nil,deleted_at:String? = nil,version:Int64 = 1) {
        self.ref = ref
        self.task_ref = task_ref
        self.parent_ref = parent_ref
        self.author_member_ref = author_member_ref
        self.author_display_name = author_display_name
        self.body = body
        self.mentioned_member_refs = mentioned_member_refs
        self.member_link_refs = member_link_refs
        self.task_link_refs = task_link_refs
        self.stage_link_refs = stage_link_refs
        self.material_link_refs = material_link_refs
        self.created_at = created_at
        self.updated_at = updated_at
        self.edited_at = edited_at
        self.deleted_at = deleted_at
        self.version = version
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

/// Safe, project-local view of one directory member. `source_member_id` is
/// the only portable identity hint; `display_name` is presentation data and
/// must never be used to merge people during import. Email, phone, contact
/// notes and avatar bytes intentionally have no representation here.
public struct PortableProjectTeamMember: Codable, Equatable, Sendable {
    public var ref: Int
    public var source_member_id: TeamEntityID?
    public var display_name: String
    public var accent: ProjectAccent
    /// Informational source role for an import preview. A destination must
    /// explicitly confirm it before creating a membership/access grant.
    public var source_role: ProjectMembershipRole
    /// True for an historical author whose project membership is archived.
    /// The importer retains the identity for audit/comment authorship without
    /// granting this person access to the imported project.
    public var is_former_member: Bool?

    public init(ref: Int, source_member_id: TeamEntityID? = nil,
                display_name: String, accent: ProjectAccent = .automatic,
                source_role: ProjectMembershipRole = .member,
                is_former_member: Bool = false) {
        self.ref = ref
        self.source_member_id = source_member_id
        self.display_name = display_name
        self.accent = accent
        self.source_role = source_role
        self.is_former_member = is_former_member ? true : nil
    }
}

/// One active responsibility in the exported project. The project itself is
/// represented by `target_kind == .project` and a nil `target_ref`; all other
/// targets use the matching dense local reference from the portable record.
/// Assignment UUIDs and version metadata are intentionally regenerated by a
/// future importer because `.andreyproject` is not a synchronization protocol.
public struct PortableProjectTeamAssignment: Codable, Equatable, Sendable {
    public var target_kind: TeamAssignmentTargetKind
    public var target_ref: Int?
    public var member_ref: Int
    public var responsibility: TeamResponsibilityKind

    public init(target_kind: TeamAssignmentTargetKind, target_ref: Int? = nil,
                member_ref: Int, responsibility: TeamResponsibilityKind) {
        self.target_kind = target_kind
        self.target_ref = target_ref
        self.member_ref = member_ref
        self.responsibility = responsibility
    }
}

/// Team context transported by format v2. `source_workspace_id` permits a
/// caller to recognise stable member UUIDs only after it has explicitly
/// confirmed that workspace context. Otherwise it must map/create/clear each
/// local member reference; matching by `display_name` is never valid.
public struct PortableProjectTeam: Codable, Equatable, Sendable {
    public var source_workspace_id: TeamEntityID?
    public var members: [PortableProjectTeamMember]
    public var assignments: [PortableProjectTeamAssignment]

    public init(source_workspace_id: TeamEntityID? = nil,
                members: [PortableProjectTeamMember] = [],
                assignments: [PortableProjectTeamAssignment] = []) {
        self.source_workspace_id = source_workspace_id
        self.members = members
        self.assignments = assignments
    }
}

/// An explicit destination decision for one portable member reference.
/// `.existing` is identity-based and `.createNew` deliberately creates a new
/// UUID; neither path is allowed to search the directory by display name.
public enum PortableProjectTeamMemberImportChoice: Equatable, Sendable {
    case existing(TeamEntityID)
    case createNew
}

/// Resolution required when a v2 team cannot be proven to belong to the same
/// local workspace and member UUIDs. Keys are dense `PortableProjectTeamMember.ref`
/// values, not names. Supplying this value is also the caller's explicit
/// confirmation that the source project roles may be recreated locally.
public struct PortableProjectTeamImportResolution: Equatable, Sendable {
    public var destination_workspace_id: TeamEntityID
    public var member_choices: [Int: PortableProjectTeamMemberImportChoice]

    public init(destination_workspace_id: TeamEntityID,
                member_choices: [Int: PortableProjectTeamMemberImportChoice]) {
        self.destination_workspace_id = destination_workspace_id
        self.member_choices = member_choices
    }
}

public struct PortableProjectArchiveManifest: Codable, Equatable, Sendable {
    public static let currentType = "com.andreyplanner.project"
    public static let minimumSupportedVersion = 1
    public static let currentVersion = 5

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
        // A manifest constructed by current source code is authoritative v5,
        // so omitted new collections mean "empty". Codable decoding bypasses
        // this initializer and deliberately preserves nil, allowing validation
        // to reject a mislabeled/malformed v4 archive from disk.
        var normalizedRecord = record
        if normalizedRecord.team == nil { normalizedRecord.team = PortableProjectTeam() }
        if normalizedRecord.activity == nil { normalizedRecord.activity = [] }
        if normalizedRecord.comments == nil { normalizedRecord.comments = [] }
        if normalizedRecord.sprints == nil { normalizedRecord.sprints = [] }
        if normalizedRecord.sprint_assignments == nil {
            normalizedRecord.sprint_assignments = []
        }
        self.record = normalizedRecord
        self.material_payloads = material_payloads
    }

    @discardableResult
    public func validated() throws -> PortableProjectArchiveManifest {
        guard archive_type == Self.currentType else {
            throw PlannerError.invalid("Файл не является архивом проекта Планировщика.")
        }
        guard (Self.minimumSupportedVersion...Self.currentVersion).contains(format_version) else {
            throw PlannerError.invalid("Версия архива проекта не поддерживается.")
        }
        guard format_version >= 2 || record.team == nil else {
            throw PlannerError.invalid("Командные связи требуют второй версии архива проекта.")
        }
        guard format_version < 2 || record.team != nil else {
            throw PlannerError.invalid("Архив v2+ должен явно содержать командный контекст.")
        }
        guard format_version >= 3 || record.activity == nil else {
            throw PlannerError.invalid("Журнал активности требует третьей версии архива проекта.")
        }
        guard format_version < 3 || record.activity != nil else {
            throw PlannerError.invalid("Архив v3+ должен явно содержать журнал активности.")
        }
        let hasV4Data = record.comments != nil || record.sprints != nil ||
            record.sprint_assignments != nil
        guard format_version >= 4 || !hasV4Data else {
            throw PlannerError.invalid("Комментарии и спринты требуют четвёртой версии архива проекта.")
        }
        guard format_version < 4 || (record.comments != nil && record.sprints != nil &&
            record.sprint_assignments != nil) else {
            throw PlannerError.invalid("Архив v4 содержит неполный контур комментариев и спринтов.")
        }
        let hasV5CommentData = (record.comments ?? []).contains {
            $0.mentioned_member_refs != nil || $0.member_link_refs != nil ||
            $0.task_link_refs != nil || $0.stage_link_refs != nil ||
            $0.material_link_refs != nil || $0.parent_ref != nil ||
            $0.edited_at != nil || $0.deleted_at != nil
        }
        guard format_version >= 5 || !hasV5CommentData else {
            throw PlannerError.invalid("Расширенные обсуждения требуют пятой версии архива проекта.")
        }
        guard format_version < 5 || (record.comments ?? []).allSatisfy({
            $0.mentioned_member_refs != nil && $0.member_link_refs != nil &&
            $0.task_link_refs != nil && $0.stage_link_refs != nil &&
            $0.material_link_refs != nil
        }) else {
            throw PlannerError.invalid("Архив v5 содержит неполные ссылки обсуждений.")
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
    /// Destination UUIDs keyed by the portable member refs. Empty for v1 and
    /// projects without team context.
    public var team_member_ids_by_ref: [Int: TeamEntityID]

    public init(planning: ProjectPlanning, materials: [ProjectMaterial],
                team_member_ids_by_ref: [Int: TeamEntityID] = [:]) {
        self.planning = planning
        self.materials = materials
        self.team_member_ids_by_ref = team_member_ids_by_ref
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

        let v4Presence = [
            record.comments != nil,record.sprints != nil,record.sprint_assignments != nil
        ]
        guard v4Presence.allSatisfy({ $0 }) || v4Presence.allSatisfy({ !$0 }) else {
            throw PlannerError.invalid("Переносимый контур комментариев и спринтов заполнен не полностью.")
        }
        let portableSprints = record.sprints ?? []
        let portableComments = record.comments ?? []
        let portableSprintAssignments = record.sprint_assignments ?? []
        let portableTaskRefs = Set(taskByRef.keys)
        if record.sprints != nil {
            try denseRefs(portableSprints,ref:\.ref,name:"Спринты")
            guard portableSprints.map(\.position) ==
                    (portableSprints.isEmpty ? [] : Array(0..<portableSprints.count)) else {
                throw PlannerError.invalid("Порядок спринтов архива проекта содержит пропуск.")
            }
            var names:Set<String> = []
            for sprint in portableSprints {
                try canonical(sprint.input,{ try sprint.input.validated() },name:"Поля спринта")
                guard (1..<Int64.max).contains(sprint.version),
                      names.insert(sprint.input.name.folding(
                    options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                    locale:Locale(identifier:"ru_RU")
                )).inserted,
                      (sprint.input.state == .archived) ==
                        (sprint.archived_previous_state != nil),
                      sprint.archived_previous_state != .archived else {
                    throw PlannerError.invalid("Спринты архива проекта повторяются или повреждены.")
                }
                try timestamp(sprint.created_at,name:"Дата создания спринта")
                try timestamp(sprint.updated_at,name:"Дата изменения спринта")
                guard PlannerClock.canonicalTimestamp(sprint.created_at) == sprint.created_at,
                      PlannerClock.canonicalTimestamp(sprint.updated_at) == sprint.updated_at,
                      sprint.updated_at >= sprint.created_at else {
                    throw PlannerError.invalid("Спринт изменён раньше своего создания.")
                }
            }
            try denseRefs(portableComments,ref:\.ref,name:"Комментарии")
            let memberRefs = Set(record.team?.members.map(\.ref) ?? [])
            let commentRefs = Set(portableComments.map(\.ref))
            let commentTaskByRef = Dictionary(uniqueKeysWithValues:
                portableComments.map { ($0.ref,$0.task_ref ?? 0) }
            )
            let materialRefs = Set(record.materials.map(\.ref))
            for comment in portableComments {
                if let taskRef = comment.task_ref,!portableTaskRefs.contains(taskRef) {
                    throw PlannerError.invalid("Комментарий связан с неизвестной задачей архива.")
                }
                if let memberRef = comment.author_member_ref,!memberRefs.contains(memberRef) {
                    throw PlannerError.invalid("Автор комментария отсутствует в переносимой команде.")
                }
                if let parentRef = comment.parent_ref,
                   (parentRef == comment.ref || !commentRefs.contains(parentRef) ||
                    commentTaskByRef[parentRef] != (comment.task_ref ?? 0)) {
                    throw PlannerError.invalid("Ответ связан с неизвестным комментарием архива.")
                }
                func validRefs(_ values:[Int]?,allowed:Set<Int>) -> Bool {
                    guard let values else { return true }
                    return values.count <= 100 && Set(values).count == values.count &&
                        values.allSatisfy(allowed.contains)
                }
                guard validRefs(comment.mentioned_member_refs,allowed:memberRefs),
                      validRefs(comment.member_link_refs,allowed:memberRefs),
                      validRefs(comment.task_link_refs,allowed:portableTaskRefs),
                      validRefs(comment.stage_link_refs,allowed:stageRefs),
                      validRefs(comment.material_link_refs,allowed:materialRefs) else {
                    throw PlannerError.invalid("Комментарий содержит неизвестную переносимую ссылку.")
                }
                let author = try Validation.text(
                    comment.author_display_name,name:"Автор комментария",limit:120,required:true
                )
                let body = try ProjectCommentInput(body:comment.body).validated().body
                guard author == comment.author_display_name,body == comment.body,
                      (1..<Int64.max).contains(comment.version) else {
                    throw PlannerError.invalid("Комментарий архива проекта неканоничен.")
                }
                try timestamp(comment.created_at,name:"Дата создания комментария")
                try timestamp(comment.updated_at,name:"Дата изменения комментария")
                guard PlannerClock.canonicalTimestamp(comment.created_at) == comment.created_at,
                      PlannerClock.canonicalTimestamp(comment.updated_at) == comment.updated_at,
                      comment.updated_at >= comment.created_at else {
                    throw PlannerError.invalid("Комментарий изменён раньше своего создания.")
                }
                for (stamp,name) in [
                    (comment.edited_at,"Дата редактирования комментария"),
                    (comment.deleted_at,"Дата удаления комментария")
                ] {
                    if let stamp {
                        try timestamp(stamp,name:name)
                        guard PlannerClock.canonicalTimestamp(stamp) == stamp,
                              stamp >= comment.created_at,stamp <= comment.updated_at else {
                            throw PlannerError.invalid("История комментария содержит повреждённое время.")
                        }
                    }
                }
            }
            let commentByRef = Dictionary(uniqueKeysWithValues:portableComments.map { ($0.ref,$0) })
            let parentByRef = Dictionary(uniqueKeysWithValues:portableComments.compactMap {
                comment in comment.parent_ref.map { (comment.ref,$0) }
            })
            var completedCommentRefs:Set<Int> = []
            for start in commentByRef.keys where !completedCommentRefs.contains(start) {
                var path:[Int] = [],pathSet:Set<Int> = [],cursor:Int? = start
                while let ref = cursor,!completedCommentRefs.contains(ref) {
                    guard pathSet.insert(ref).inserted,commentByRef[ref] != nil else {
                        throw PlannerError.invalid("В ответах на комментарии обнаружен цикл.")
                    }
                    path.append(ref)
                    cursor = parentByRef[ref]
                }
                completedCommentRefs.formUnion(path)
            }
            let sprintRefs = Set(portableSprints.map(\.ref))
            var assignedTasks:Set<Int> = []
            for assignment in portableSprintAssignments {
                guard portableTaskRefs.contains(assignment.task_ref),
                      sprintRefs.contains(assignment.sprint_ref),
                      assignedTasks.insert(assignment.task_ref).inserted else {
                    throw PlannerError.invalid("Назначение задачи в спринт архива повреждено.")
                }
                try timestamp(assignment.created_at,name:"Дата назначения спринта")
                try timestamp(assignment.updated_at,name:"Дата изменения назначения спринта")
                guard PlannerClock.canonicalTimestamp(assignment.created_at) == assignment.created_at,
                      PlannerClock.canonicalTimestamp(assignment.updated_at) == assignment.updated_at,
                      assignment.updated_at >= assignment.created_at else {
                    throw PlannerError.invalid("Назначение спринта изменено раньше создания.")
                }
            }
        }

        if let team = record.team {
            try validate(team: team, record: record)
        }

        if let activity = record.activity {
            try denseRefs(activity,ref:\.ref,name:"События активности")
            let taskRefs = Set(record.tasks.map(\.ref))
            let noteRefs = Set(record.notes.map(\.ref))
            let materialRefs = Set(record.materials.map(\.ref))
            let memberRefs = Set(record.team?.members.map(\.ref) ?? [])
            let sprintRefs = Set(portableSprints.map(\.ref))
            let commentRefs = Set(portableComments.map(\.ref))
            let decoder = JSONDecoder(),encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
            for event in activity {
                let actor = try Validation.text(
                    event.actor_display_name,name:"Автор события",limit:120,required:true
                )
                guard actor == event.actor_display_name else {
                    throw PlannerError.invalid("Автор события активности неканоничен.")
                }
                if let actorRef = event.actor_member_ref,!memberRefs.contains(actorRef) {
                    throw PlannerError.invalid("Автор события не найден в переносимой команде.")
                }
                guard event.actor_kind == .member
                        ? event.actor_member_ref != nil
                        : event.actor_member_ref == nil else {
                    throw PlannerError.invalid("Тип автора события не совпадает с его ссылкой.")
                }
                guard ![
                    ProjectAuthorizationAction.manageWorkspaceMembers,.manageWorkspaceData
                ].contains(event.authorization_action) else {
                    throw PlannerError.invalid(
                        "Событие проекта содержит действие рабочего пространства."
                    )
                }
                guard event.actor_kind != .system else {
                    throw PlannerError.invalid(
                        "Системный автор недопустим для переносимого события проекта."
                    )
                }
                guard event.occurred_at.utf8.count <= 64,
                      PlannerClock.isCanonicalTimestamp(event.occurred_at) else {
                    throw PlannerError.invalid(
                        "Дата события активности должна быть каноническим временем UTC."
                    )
                }
                if let key = event.entity_key {
                    let lowered = key.lowercased()
                    guard (try? Validation.text(
                        key,name:"Ключ события",limit:120,required:true
                    )) == key,!key.contains("/"),!key.contains("\\"),
                          !lowered.contains("token"),!lowered.contains("secret"),
                          !lowered.contains("password"),!lowered.contains("bookmark") else {
                        throw PlannerError.invalid("Ключ события активности небезопасен.")
                    }
                }
                switch event.entity_kind {
                case .project,.stageCollection,.noteCollection,.materialCollection:
                    guard event.entity_ref == nil,event.related_entity_ref == nil,
                          event.entity_key == nil else {
                        throw PlannerError.invalid("Событие коллекции содержит локальную ссылку.")
                    }
                case .stage:
                    let live = event.entity_ref.map(stageRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "deleted") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестный этап.")
                    }
                case .task:
                    let live = event.entity_ref.map(taskRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "deleted") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестную задачу.")
                    }
                case .taskDependency:
                    let marker = event.entity_key.flatMap(
                        PortableActivityDependencyTombstone.init(rawValue:)
                    )
                    let firstIsTask = event.entity_ref.map(taskRefs.contains) ?? false
                    let secondIsTask = event.related_entity_ref.map(taskRefs.contains) ?? false
                    let validLivePair = event.entity_key == nil && firstIsTask && secondIsTask &&
                        event.entity_ref != event.related_entity_ref
                    let validTombstone:Bool
                    switch marker {
                    case .entityDeleted:
                        validTombstone = event.entity_ref == nil && secondIsTask
                    case .relatedDeleted:
                        validTombstone = firstIsTask && event.related_entity_ref == nil
                    case .bothDeleted:
                        validTombstone = event.entity_ref == nil &&
                            event.related_entity_ref == nil
                    case nil:
                        validTombstone = false
                    }
                    guard validLivePair || validTombstone else {
                        throw PlannerError.invalid("Событие зависимости задач повреждено.")
                    }
                case .note:
                    let live = event.entity_ref.map(noteRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "deleted") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестную заметку.")
                    }
                case .material:
                    let live = event.entity_ref.map(materialRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "deleted") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестный материал.")
                    }
                case .projectMember:
                    let live = event.entity_ref.map(memberRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "former-member") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестного участника проекта.")
                    }
                case .sprint:
                    let live = event.entity_ref.map(sprintRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "deleted") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестный спринт.")
                    }
                case .comment:
                    let live = event.entity_ref.map(commentRefs.contains) ?? false
                    guard event.related_entity_ref == nil,
                          (live && event.entity_key == nil) ||
                            (event.entity_ref == nil && event.entity_key == "deleted") else {
                        throw PlannerError.invalid("Событие ссылается на неизвестный комментарий.")
                    }
                case .dayPlan:
                    guard event.entity_ref == nil,event.related_entity_ref == nil,
                          event.entity_key.flatMap(PlannerClock.date) != nil else {
                        throw PlannerError.invalid("Событие плана дня повреждено.")
                    }
                case .workspace,.teamMember,.release,.message,.draft:
                    guard event.entity_ref == nil,event.related_entity_ref == nil,
                          event.entity_key == "historical" else {
                        throw PlannerError.invalid("Событие содержит неподдерживаемую переносимую ссылку.")
                    }
                }
                guard event.changed_fields_json.utf8.count <= 32_768,
                      let changes = try? decoder.decode(
                        [String:ActivityFieldChange].self,
                        from:Data(event.changed_fields_json.utf8)
                      ),String(decoding:try encoder.encode(changes),as:UTF8.self) ==
                        event.changed_fields_json,
                      activityChangesAreSanitized(changes) else {
                    throw PlannerError.invalid("Изменения события активности повреждены.")
                }
                for (key,change) in changes {
                    let lowered = key.lowercased()
                    guard !key.isEmpty,key.utf8.count <= 80,!key.contains("/"),
                          !lowered.contains("path"),!lowered.contains("bookmark"),
                          !lowered.contains("token"),!lowered.contains("secret"),
                          !lowered.contains("password") else {
                        throw PlannerError.invalid("Изменения события содержат небезопасное поле.")
                    }
                    for value in [change.oldValue,change.newValue].compactMap({ $0 }) {
                        guard value.utf8.count <= 240,!value.contains("\0"),
                              !value.contains("/"),!value.contains("\\") else {
                            throw PlannerError.invalid("Изменения события содержат небезопасное значение.")
                        }
                    }
                    func hasRef(_ raw:String,_ prefix:String,_ refs:Set<Int>) -> Bool {
                        guard raw.hasPrefix(prefix),
                              let ref = Int(raw.dropFirst(prefix.count)) else { return false }
                        return refs.contains(ref)
                    }
                    func valuesAre(_ predicate:(String) -> Bool) -> Bool {
                        [change.oldValue,change.newValue].compactMap { $0 }.allSatisfy {
                            $0 == activityRedactedValue || predicate($0)
                        }
                    }
                    let validIdentifierEncoding:Bool
                    switch key {
                    case "projectID","sourceProjectID","destinationProjectID":
                        validIdentifierEncoding = valuesAre {
                            $0 == "this-project" || $0 == "[external-project]"
                        }
                    case "stageID","releaseID":
                        validIdentifierEncoding = valuesAre {
                            hasRef($0,"stage-ref:",stageRefs) ||
                                $0 == "[external-or-deleted-stage]"
                        }
                    case "sprintID":
                        validIdentifierEncoding = valuesAre {
                            hasRef($0,"sprint-ref:",sprintRefs) || $0 == "[former-sprint]"
                        }
                    case "taskID":
                        validIdentifierEncoding = valuesAre {
                            hasRef($0,"task-ref:",taskRefs) ||
                                $0 == "[external-or-deleted-task]"
                        }
                    case "parentID":
                        validIdentifierEncoding = valuesAre {
                            hasRef($0,"task-ref:",taskRefs) ||
                                $0 == "[external-or-deleted-task]"
                        }
                    case "predecessorIDs":
                        validIdentifierEncoding = valuesAre { raw in
                            raw.isEmpty || raw.split(separator:",").allSatisfy {
                                hasRef(String($0),"task-ref:",taskRefs) ||
                                    $0 == "[external-or-deleted-task]"
                            }
                        }
                    case "primaryAssigneeID","assigneeID","destination","survivor":
                        validIdentifierEncoding = valuesAre {
                            hasRef($0,"member-ref:",memberRefs) || $0 == "[former-member]"
                        }
                    case "memberIDs","collaboratorIDs","watcherIDs":
                        validIdentifierEncoding = valuesAre { raw in
                            raw.isEmpty || raw.split(separator:",").allSatisfy {
                                hasRef(String($0),"member-ref:",memberRefs) ||
                                    $0 == "[former-member]"
                            }
                        }
                    default:
                        if activityFieldKeyLooksLikeIdentifier(key) {
                            validIdentifierEncoding = valuesAre {
                                $0 == "[non-portable-identifier]"
                            }
                        } else {
                            validIdentifierEncoding = valuesAre {
                                TeamEntityID(storageValue:$0) == nil
                            }
                        }
                    }
                    guard validIdentifierEncoding else {
                        throw PlannerError.invalid(
                            "Изменения события содержат локальный идентификатор."
                        )
                    }
                }
            }
            let correlations = Set(activity.compactMap(\.correlation_ref))
            guard correlations.allSatisfy({ $0 > 0 }),
                  correlations.sorted() == (correlations.isEmpty
                    ? [] : Array(1...correlations.count)) else {
                throw PlannerError.invalid("Корреляции событий активности повреждены.")
            }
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

    static func validate(team: PortableProjectTeam, record: PortableProjectRecord) throws {
        try denseRefs(team.members, ref: \.ref, name: "Участники команды")
        guard team.assignments.count <= maximumItems else {
            throw PlannerError.invalid("Архив проекта содержит слишком много назначений команды.")
        }

        var sourceMemberIDs: Set<TeamEntityID> = []
        for member in team.members {
            let name = try Validation.text(
                member.display_name, name: "Участник", limit: 120, required: true
            )
            guard name == member.display_name else {
                throw PlannerError.invalid("Участники команды архива проекта не являются каноническими.")
            }
            if let sourceID = member.source_member_id,
               !sourceMemberIDs.insert(sourceID).inserted {
                throw PlannerError.invalid("Участники команды архива проекта не являются уникальными.")
            }
            guard member.is_former_member == nil || member.is_former_member == true else {
                throw PlannerError.invalid("Признак бывшего участника неканоничен.")
            }
            guard member.is_former_member != true || member.source_role == .viewer else {
                throw PlannerError.invalid("Бывший участник должен иметь безопасную роль наблюдателя.")
            }
        }
        guard sourceMemberIDs.isEmpty || team.source_workspace_id != nil else {
            throw PlannerError.invalid(
                "Идентификаторы участников требуют контекста исходного рабочего пространства."
            )
        }

        let ownerRefs = team.members.filter { $0.source_role == .owner }.map(\.ref)
        if team.members.isEmpty {
            guard team.assignments.isEmpty else {
                throw PlannerError.invalid("Назначения команды требуют участников проекта.")
            }
        } else if ownerRefs.count > 1 {
            throw PlannerError.invalid("Команда архива проекта не может иметь нескольких руководителей.")
        }

        let memberRefs = Set(team.members.map(\.ref))
        let memberByRef = Dictionary(uniqueKeysWithValues: team.members.map { ($0.ref, $0) })
        let stageRefs = Set(record.stages.map(\.ref))
        let taskRefs = Set(record.tasks.map(\.ref))
        let noteByRef = Dictionary(uniqueKeysWithValues: record.notes.map { ($0.ref, $0) })
        var assignmentKeys: Set<String> = []
        var accountableTargets: Set<String> = []
        var projectOwnerRefs: [Int] = []
        var primaryByTask: [Int: Int] = [:]
        var collaboratorsByTask: [Int: Set<Int>] = [:]
        var participantCounts: [String: Int] = [:]

        for assignment in team.assignments {
            guard memberRefs.contains(assignment.member_ref) else {
                throw PlannerError.invalid("Назначение команды ссылается на неизвестного участника.")
            }
            guard memberByRef[assignment.member_ref]?.is_former_member != true else {
                throw PlannerError.invalid("Бывшему участнику нельзя переносить назначение.")
            }

            let targetRef: Int
            let targetIsValid: Bool
            switch assignment.target_kind {
            case .project:
                targetRef = 0
                targetIsValid = assignment.target_ref == nil &&
                    assignment.responsibility == .projectOwner
            case .stage:
                targetRef = assignment.target_ref ?? 0
                targetIsValid = stageRefs.contains(targetRef) &&
                    assignment.responsibility == .stageOwner
            case .task:
                targetRef = assignment.target_ref ?? 0
                targetIsValid = taskRefs.contains(targetRef) && [
                    TeamResponsibilityKind.primaryAssignee, .collaborator, .watcher
                ].contains(assignment.responsibility)
            case .note:
                targetRef = assignment.target_ref ?? 0
                let note = noteByRef[targetRef]
                targetIsValid = note != nil && (
                    assignment.responsibility == .noteOwner ||
                    (assignment.responsibility == .meetingParticipant &&
                     note?.input.kind == .meeting)
                )
            }
            guard targetIsValid else {
                throw PlannerError.invalid("Роль команды не соответствует объекту архива проекта.")
            }
            if memberByRef[assignment.member_ref]?.source_role == .viewer,
               ![TeamResponsibilityKind.watcher, .meetingParticipant].contains(
                assignment.responsibility
               ) {
                throw PlannerError.invalid(
                    "Наблюдателю нельзя переносить исполнительскую ответственность."
                )
            }

            let targetKey = "\(assignment.target_kind.rawValue):\(targetRef)"
            let assignmentKey = "\(targetKey):\(assignment.responsibility.rawValue):\(assignment.member_ref)"
            guard assignmentKeys.insert(assignmentKey).inserted else {
                throw PlannerError.invalid("Назначение команды в архиве проекта повторяется.")
            }
            if assignment.responsibility.isAccountable {
                let accountableKey = "\(targetKey):\(assignment.responsibility.rawValue)"
                guard accountableTargets.insert(accountableKey).inserted else {
                    throw PlannerError.invalid("Объект архива проекта содержит несколько ответственных.")
                }
            }
            if assignment.target_kind == .task {
                if assignment.responsibility == .primaryAssignee {
                    primaryByTask[targetRef] = assignment.member_ref
                } else if assignment.responsibility == .collaborator {
                    collaboratorsByTask[targetRef, default: []].insert(assignment.member_ref)
                }
            }
            if assignment.responsibility == .projectOwner {
                projectOwnerRefs.append(assignment.member_ref)
            }
            if !assignment.responsibility.isAccountable {
                let participantKey = "\(targetKey):\(assignment.responsibility.rawValue)"
                participantCounts[participantKey, default: 0] += 1
                guard participantCounts[participantKey, default: 0] <= 100 else {
                    throw PlannerError.invalid(
                        "Один объект архива проекта содержит слишком много участников."
                    )
                }
            }
        }

        for (taskRef, primaryRef) in primaryByTask {
            guard !(collaboratorsByTask[taskRef]?.contains(primaryRef) ?? false) else {
                throw PlannerError.invalid(
                    "Основной исполнитель задачи повторяется среди соисполнителей."
                )
            }
        }
        guard projectOwnerRefs == ownerRefs else {
            throw PlannerError.invalid(
                "Роль руководителя проекта не совпадает с ответственностью команды."
            )
        }

        func targetRank(_ value: TeamAssignmentTargetKind) -> Int {
            switch value {
            case .project: return 0
            case .stage: return 1
            case .task: return 2
            case .note: return 3
            }
        }
        func responsibilityRank(_ value: TeamResponsibilityKind) -> Int {
            switch value {
            case .projectOwner: return 0
            case .stageOwner: return 1
            case .primaryAssignee: return 2
            case .collaborator: return 3
            case .watcher: return 4
            case .noteOwner: return 5
            case .meetingParticipant: return 6
            }
        }
        let canonicalAssignments = team.assignments.sorted { lhs, rhs in
            let left = [
                targetRank(lhs.target_kind), lhs.target_ref ?? 0,
                responsibilityRank(lhs.responsibility), lhs.member_ref
            ]
            let right = [
                targetRank(rhs.target_kind), rhs.target_ref ?? 0,
                responsibilityRank(rhs.responsibility), rhs.member_ref
            ]
            return left.lexicographicallyPrecedes(right)
        }
        guard canonicalAssignments == team.assignments else {
            throw PlannerError.invalid("Назначения команды архива проекта имеют неверный порядок.")
        }
    }
}
