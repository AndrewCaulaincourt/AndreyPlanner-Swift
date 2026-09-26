import Foundation

public enum PlannerError: Error, LocalizedError, Equatable {
    case invalid(String)
    case storage(String)
    case model(String)
    public var errorDescription: String? {
        switch self { case .invalid(let s), .storage(let s), .model(let s): return s }
    }
}

// Keep snake_case on disk: the Python 0.1/0.2 database remains compatible.
public struct TaskInput: Codable, Equatable, Sendable {
    public var title: String
    public var project: String
    public var result: String
    public var minutes: Int
    public var priority: Int
    public var due_date: String
    public init(title: String = "", project: String = "Личное", result: String = "",
                minutes: Int = 30, priority: Int = 2, due_date: String = "") {
        self.title = title; self.project = project; self.result = result
        self.minutes = minutes; self.priority = priority; self.due_date = due_date
    }
    public func validated() throws -> TaskInput {
        var t = self
        t.title = try Validation.text(title, name: "Задача", limit: 180, required: true)
        t.project = try Validation.text(project, name: "Проект", limit: 60)
        if t.project.isEmpty { t.project = "Личное" }
        t.result = try Validation.text(result, name: "Результат", limit: 1600)
        try Validation.integer(minutes, name: "Длительность", range: 5...480)
        try Validation.integer(priority, name: "Приоритет", range: 1...3)
        t.due_date = try Validation.day(due_date, optional: true)
        return t
    }
}

public struct PlannerTask: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var title: String
    public var project: String
    public var result: String
    public var minutes: Int
    public var priority: Int
    public var due_date: String
    public var status: String
    public var created_at: String
    public var updated_at: String
    public var completed_at: String?
    /// Hierarchy metadata is stored separately from the task row. A missing
    /// parent means that the task is a root task. Positions are zero-based and
    /// meaningful only for tasks that have a parent.
    public var parent_task_id: Int64?
    public var subtask_position: Int64?
    public init(id: Int64, input: TaskInput, status: String = "todo", created_at: String = "",
                updated_at: String = "", completed_at: String? = nil,
                parent_task_id: Int64? = nil, subtask_position: Int64? = nil) {
        self.id = id; title = input.title; project = input.project; result = input.result
        minutes = input.minutes; priority = input.priority; due_date = input.due_date
        self.status = status; self.created_at = created_at; self.updated_at = updated_at
        self.completed_at = completed_at
        self.parent_task_id = parent_task_id; self.subtask_position = subtask_position
    }
    public var input: TaskInput {
        TaskInput(title: title, project: project, result: result, minutes: minutes,
                  priority: priority, due_date: due_date)
    }
}

public struct TaskProgress: Codable, Equatable, Sendable {
    public var completed: Int
    public var total: Int
    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
    public var fraction: Double { total == 0 ? 0 : Double(completed) / Double(total) }
}

public enum ProjectState: String, Codable, CaseIterable, Identifiable, Sendable {
    case planned
    case active
    case paused
    case completed
    public var id: String { rawValue }
}

public enum ProjectAccent: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case blue
    case purple
    case teal
    case green
    case orange
    case indigo
    case red
    public var id: String { rawValue }
}

/// User-editable project metadata. Task defaults deliberately remain task
/// settings: every value here describes the project itself and is surfaced by
/// project views even when the project has no tasks yet.
public struct ProjectInput: Codable, Equatable, Sendable {
    public var name: String
    public var goal: String
    public var definition_of_done: String
    public var state: ProjectState
    public var planned_start_date: String
    public var planned_end_date: String
    public var accent: ProjectAccent
    public var owner: String
    public init(name: String = "", goal: String = "", definition_of_done: String = "",
                state: ProjectState = .active, planned_start_date: String = "",
                planned_end_date: String = "", accent: ProjectAccent = .automatic,
                owner: String = "") {
        self.name = name
        self.goal = goal
        self.definition_of_done = definition_of_done
        self.state = state
        self.planned_start_date = planned_start_date
        self.planned_end_date = planned_end_date
        self.accent = accent
        self.owner = owner
    }
    public func validated() throws -> ProjectInput {
        var value = self
        value.name = try Validation.text(name,name:"Проект",limit:60,required:true)
        value.goal = try Validation.text(goal,name:"Цель проекта",limit:1600)
        value.definition_of_done = try Validation.text(
            definition_of_done,name:"Критерий завершения проекта",limit:2000
        )
        value.planned_start_date = try Validation.day(planned_start_date,optional:true)
        value.planned_end_date = try Validation.day(planned_end_date,optional:true)
        if !value.planned_start_date.isEmpty,!value.planned_end_date.isEmpty,
           value.planned_start_date > value.planned_end_date {
            throw PlannerError.invalid("Начало проекта не может быть позже окончания.")
        }
        value.owner = try Validation.text(owner,name:"Ответственный за проект",limit:120)
        return value
    }
}

/// A project has a stable database identity even though tasks keep the
/// historical project-name column for compatibility with the legacy store.
public struct PlannerProject: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var name: String
    public var goal: String
    public var definition_of_done: String
    public var state: ProjectState
    public var planned_start_date: String
    public var planned_end_date: String
    public var accent: ProjectAccent
    public var owner: String
    /// The lifecycle archive transition is independent from the editable
    /// project state so restoring a project returns it to exactly the state it
    /// had before archival.
    public var archived_at: String?
    public var created_at: String
    public var updated_at: String
    public init(id: Int64, name: String, goal: String = "", definition_of_done: String = "",
                state: ProjectState = .active, planned_start_date: String = "",
                planned_end_date: String = "", accent: ProjectAccent = .automatic,
                owner: String = "", archived_at: String? = nil,
                created_at: String = "", updated_at: String = "") {
        self.id = id
        self.name = name
        self.goal = goal
        self.definition_of_done = definition_of_done
        self.state = state
        self.planned_start_date = planned_start_date
        self.planned_end_date = planned_end_date
        self.accent = accent
        self.owner = owner
        self.archived_at = archived_at
        self.created_at = created_at
        self.updated_at = updated_at
    }
    public var isArchived: Bool { archived_at != nil }
    public var input: ProjectInput {
        ProjectInput(
            name:name,goal:goal,definition_of_done:definition_of_done,state:state,
            planned_start_date:planned_start_date,planned_end_date:planned_end_date,
            accent:accent,owner:owner
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id,name,goal,definition_of_done,state,planned_start_date,planned_end_date
        case accent,owner,archived_at,created_at,updated_at
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        id = try values.decode(Int64.self,forKey:.id)
        name = try values.decode(String.self,forKey:.name)
        goal = try values.decodeIfPresent(String.self,forKey:.goal) ?? ""
        definition_of_done = try values.decodeIfPresent(String.self,forKey:.definition_of_done) ?? ""
        state = try values.decodeIfPresent(ProjectState.self,forKey:.state) ?? .active
        planned_start_date = try values.decodeIfPresent(String.self,forKey:.planned_start_date) ?? ""
        planned_end_date = try values.decodeIfPresent(String.self,forKey:.planned_end_date) ?? ""
        accent = try values.decodeIfPresent(ProjectAccent.self,forKey:.accent) ?? .automatic
        owner = try values.decodeIfPresent(String.self,forKey:.owner) ?? ""
        archived_at = try values.decodeIfPresent(String.self,forKey:.archived_at)
        created_at = try values.decodeIfPresent(String.self,forKey:.created_at) ?? ""
        updated_at = try values.decodeIfPresent(String.self,forKey:.updated_at) ?? ""
    }
}

public enum ProjectStageState: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case planned
    case active
    case paused
    case completed
    case skipped
    public var id: String { rawValue }
}

public enum ProjectStageAccent: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case blue
    case purple
    case teal
    case green
    case orange
    case indigo
    case red
    public var id: String { rawValue }
}

public struct ProjectStageInput: Codable, Equatable, Sendable {
    public var name: String
    public var goal: String
    public var definition_of_done: String
    public var state: ProjectStageState
    public var planned_start_date: String
    public var planned_end_date: String
    public var accent: ProjectStageAccent
    public var wip_limit: Int
    public var owner: String
    public init(name: String = "", goal: String = "", definition_of_done: String = "",
                state: ProjectStageState = .planned, planned_start_date: String = "",
                planned_end_date: String = "", accent: ProjectStageAccent = .automatic,
                wip_limit: Int = 0, owner: String = "") {
        self.name = name
        self.goal = goal
        self.definition_of_done = definition_of_done
        self.state = state
        self.planned_start_date = planned_start_date
        self.planned_end_date = planned_end_date
        self.accent = accent
        self.wip_limit = wip_limit
        self.owner = owner
    }
    public func validated() throws -> ProjectStageInput {
        var value = self
        value.name = try Validation.text(name,name:"Этап",limit:60,required:true)
        value.goal = try Validation.text(goal,name:"Цель этапа",limit:1200)
        value.definition_of_done = try Validation.text(
            definition_of_done,name:"Критерий завершения этапа",limit:2000
        )
        value.planned_start_date = try Validation.day(planned_start_date,optional:true)
        value.planned_end_date = try Validation.day(planned_end_date,optional:true)
        if !value.planned_start_date.isEmpty,!value.planned_end_date.isEmpty,
           value.planned_start_date > value.planned_end_date {
            throw PlannerError.invalid("Начало этапа не может быть позже окончания.")
        }
        try Validation.integer(wip_limit,name:"Лимит задач в работе",range:0...99)
        value.owner = try Validation.text(owner,name:"Ответственный за этап",limit:120)
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case name,goal,definition_of_done,state,planned_start_date,planned_end_date,accent,wip_limit,owner
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        name = try values.decodeIfPresent(String.self,forKey:.name) ?? ""
        goal = try values.decodeIfPresent(String.self,forKey:.goal) ?? ""
        definition_of_done = try values.decodeIfPresent(String.self,forKey:.definition_of_done) ?? ""
        state = try values.decodeIfPresent(ProjectStageState.self,forKey:.state) ?? .automatic
        planned_start_date = try values.decodeIfPresent(String.self,forKey:.planned_start_date) ?? ""
        planned_end_date = try values.decodeIfPresent(String.self,forKey:.planned_end_date) ?? ""
        accent = try values.decodeIfPresent(ProjectStageAccent.self,forKey:.accent) ?? .automatic
        wip_limit = try values.decodeIfPresent(Int.self,forKey:.wip_limit) ?? 0
        owner = try values.decodeIfPresent(String.self,forKey:.owner) ?? ""
    }
}

/// A stable, user-defined phase in a project's delivery plan. Positions are
/// zero-based and dense within a project. Optional descriptive fields live in
/// a companion table so legacy stage identities and references remain stable.
public struct ProjectStage: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var project_id: Int64
    public var name: String
    public var goal: String
    public var definition_of_done: String
    public var state: ProjectStageState
    public var planned_start_date: String
    public var planned_end_date: String
    public var accent: ProjectStageAccent
    public var wip_limit: Int
    public var owner: String
    public var position: Int64
    public var created_at: String
    public var updated_at: String
    public init(id: Int64, project_id: Int64, name: String, position: Int64,
                goal: String = "", definition_of_done: String = "",
                state: ProjectStageState = .automatic, planned_start_date: String = "",
                planned_end_date: String = "", accent: ProjectStageAccent = .automatic,
                wip_limit: Int = 0, owner: String = "",
                created_at: String = "", updated_at: String = "") {
        self.id = id
        self.project_id = project_id
        self.name = name
        self.goal = goal
        self.definition_of_done = definition_of_done
        self.state = state
        self.planned_start_date = planned_start_date
        self.planned_end_date = planned_end_date
        self.accent = accent
        self.wip_limit = wip_limit
        self.owner = owner
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
    }
    public var input: ProjectStageInput {
        ProjectStageInput(
            name:name,goal:goal,definition_of_done:definition_of_done,state:state,
            planned_start_date:planned_start_date,planned_end_date:planned_end_date,
            accent:accent,wip_limit:wip_limit,owner:owner
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id,project_id,name,goal,definition_of_done,state,planned_start_date,planned_end_date
        case accent,wip_limit,owner,position,created_at,updated_at
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        id = try values.decode(Int64.self,forKey:.id)
        project_id = try values.decode(Int64.self,forKey:.project_id)
        name = try values.decode(String.self,forKey:.name)
        goal = try values.decodeIfPresent(String.self,forKey:.goal) ?? ""
        definition_of_done = try values.decodeIfPresent(String.self,forKey:.definition_of_done) ?? ""
        state = try values.decodeIfPresent(ProjectStageState.self,forKey:.state) ?? .automatic
        planned_start_date = try values.decodeIfPresent(String.self,forKey:.planned_start_date) ?? ""
        planned_end_date = try values.decodeIfPresent(String.self,forKey:.planned_end_date) ?? ""
        accent = try values.decodeIfPresent(ProjectStageAccent.self,forKey:.accent) ?? .automatic
        wip_limit = try values.decodeIfPresent(Int.self,forKey:.wip_limit) ?? 0
        owner = try values.decodeIfPresent(String.self,forKey:.owner) ?? ""
        position = try values.decode(Int64.self,forKey:.position)
        created_at = try values.decodeIfPresent(String.self,forKey:.created_at) ?? ""
        updated_at = try values.decodeIfPresent(String.self,forKey:.updated_at) ?? ""
    }
}

public enum ProjectNoteKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case general
    case requirement
    case decision
    case risk
    case meeting
    public var id: String { rawValue }
}

public enum ProjectNoteStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case draft
    case active
    case resolved
    case archived
    public var id: String { rawValue }
}

public enum ProjectRiskLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case unspecified
    case low
    case medium
    case high
    case critical
    public var id: String { rawValue }
}

public struct ProjectNoteInput: Codable, Equatable, Sendable {
    public var title: String
    public var body: String
    public var kind: ProjectNoteKind
    public var stage_id: Int64?
    public var is_pinned: Bool
    public var status: ProjectNoteStatus
    public var owner: String
    public var tags: [String]
    public var target_date: String
    public var risk_impact: ProjectRiskLevel
    public var risk_probability: ProjectRiskLevel
    public var mitigation: String
    public var decision_rationale: String
    public var decision_date: String
    public var occurred_date: String
    public var participants: [String]
    public var action_items: [String]
    public init(title: String = "", body: String = "", kind: ProjectNoteKind = .general,
                stage_id: Int64? = nil, is_pinned: Bool = false,
                status: ProjectNoteStatus = .active, owner: String = "", tags: [String] = [],
                target_date: String = "", risk_impact: ProjectRiskLevel = .unspecified,
                risk_probability: ProjectRiskLevel = .unspecified, mitigation: String = "",
                decision_rationale: String = "", decision_date: String = "",
                occurred_date: String = "", participants: [String] = [],
                action_items: [String] = []) {
        self.title = title
        self.body = body
        self.kind = kind
        self.stage_id = stage_id
        self.is_pinned = is_pinned
        self.status = status
        self.owner = owner
        self.tags = tags
        self.target_date = target_date
        self.risk_impact = risk_impact
        self.risk_probability = risk_probability
        self.mitigation = mitigation
        self.decision_rationale = decision_rationale
        self.decision_date = decision_date
        self.occurred_date = occurred_date
        self.participants = participants
        self.action_items = action_items
    }
    public func validated() throws -> ProjectNoteInput {
        var value = self
        value.title = try Validation.text(title,name:"Название заметки",limit:160,required:true)
        value.body = try Validation.text(
            body,name:"Текст заметки",limit:20_000,
            required:status == .active || status == .resolved
        )
        if let stageID = stage_id, stageID <= 0 {
            throw PlannerError.invalid("Неверный идентификатор этапа заметки.")
        }
        value.owner = try Validation.text(owner,name:"Ответственный",limit:120)
        value.target_date = try Validation.day(target_date,optional:true)
        value.mitigation = try Validation.text(mitigation,name:"План снижения риска",limit:4000)
        value.decision_rationale = try Validation.text(
            decision_rationale,name:"Обоснование решения",limit:4000
        )
        value.decision_date = try Validation.day(decision_date,optional:true)
        value.occurred_date = try Validation.day(occurred_date,optional:true)
        value.tags = try Self.canonicalList(
            tags,name:"Метка",maximumCount:12,itemLimit:32,duplicateMessage:"Метки заметки не должны повторяться."
        )
        value.participants = try Self.canonicalList(
            participants,name:"Участник",maximumCount:30,itemLimit:120,
            duplicateMessage:"Участники встречи не должны повторяться."
        )
        value.action_items = try Self.canonicalList(
            action_items,name:"Пункт действия",maximumCount:30,itemLimit:300,
            duplicateMessage:"Пункты действий не должны повторяться."
        )
        return value
    }

    private static func canonicalList(_ values:[String],name:String,maximumCount:Int,
                                      itemLimit:Int,duplicateMessage:String) throws -> [String] {
        guard values.count <= maximumCount else {
            throw PlannerError.invalid("Для поля «\(name)» можно указать не более \(maximumCount) значений.")
        }
        let checked = try values.map {
            try Validation.text($0,name:name,limit:itemLimit,required:true)
        }
        var canonical:Set<String> = []
        for item in checked {
            let key = item.folding(
                options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"ru_RU")
            )
            guard canonical.insert(key).inserted else { throw PlannerError.invalid(duplicateMessage) }
        }
        return checked
    }

    private enum CodingKeys:String,CodingKey {
        case title,body,kind,stage_id,is_pinned,status,owner,tags,target_date
        case risk_impact,risk_probability,mitigation,decision_rationale,decision_date
        case occurred_date,participants,action_items
    }
    public init(from decoder:Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        title = try values.decodeIfPresent(String.self,forKey:.title) ?? ""
        body = try values.decodeIfPresent(String.self,forKey:.body) ?? ""
        kind = try values.decodeIfPresent(ProjectNoteKind.self,forKey:.kind) ?? .general
        stage_id = try values.decodeIfPresent(Int64.self,forKey:.stage_id)
        is_pinned = try values.decodeIfPresent(Bool.self,forKey:.is_pinned) ?? false
        status = try values.decodeIfPresent(ProjectNoteStatus.self,forKey:.status) ?? .active
        owner = try values.decodeIfPresent(String.self,forKey:.owner) ?? ""
        tags = try values.decodeIfPresent([String].self,forKey:.tags) ?? []
        target_date = try values.decodeIfPresent(String.self,forKey:.target_date) ?? ""
        risk_impact = try values.decodeIfPresent(ProjectRiskLevel.self,forKey:.risk_impact) ?? .unspecified
        risk_probability = try values.decodeIfPresent(ProjectRiskLevel.self,forKey:.risk_probability) ?? .unspecified
        mitigation = try values.decodeIfPresent(String.self,forKey:.mitigation) ?? ""
        decision_rationale = try values.decodeIfPresent(String.self,forKey:.decision_rationale) ?? ""
        decision_date = try values.decodeIfPresent(String.self,forKey:.decision_date) ?? ""
        occurred_date = try values.decodeIfPresent(String.self,forKey:.occurred_date) ?? ""
        participants = try values.decodeIfPresent([String].self,forKey:.participants) ?? []
        action_items = try values.decodeIfPresent([String].self,forKey:.action_items) ?? []
    }
}

public struct ProjectNote: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var project_id: Int64
    public var title: String
    public var body: String
    public var kind: ProjectNoteKind
    public var stage_id: Int64?
    public var is_pinned: Bool
    public var status: ProjectNoteStatus
    public var owner: String
    public var tags: [String]
    public var target_date: String
    public var risk_impact: ProjectRiskLevel
    public var risk_probability: ProjectRiskLevel
    public var mitigation: String
    public var decision_rationale: String
    public var decision_date: String
    public var occurred_date: String
    public var participants: [String]
    public var action_items: [String]
    public var position: Int64
    public var created_at: String
    public var updated_at: String
    public init(id: Int64, project_id: Int64, input: ProjectNoteInput, position: Int64,
                created_at: String = "", updated_at: String = "") {
        self.id = id
        self.project_id = project_id
        title = input.title
        body = input.body
        kind = input.kind
        stage_id = input.stage_id
        is_pinned = input.is_pinned
        status = input.status
        owner = input.owner
        tags = input.tags
        target_date = input.target_date
        risk_impact = input.risk_impact
        risk_probability = input.risk_probability
        mitigation = input.mitigation
        decision_rationale = input.decision_rationale
        decision_date = input.decision_date
        occurred_date = input.occurred_date
        participants = input.participants
        action_items = input.action_items
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
    }
    public var input: ProjectNoteInput {
        ProjectNoteInput(
            title:title,body:body,kind:kind,stage_id:stage_id,is_pinned:is_pinned,status:status,
            owner:owner,tags:tags,target_date:target_date,risk_impact:risk_impact,
            risk_probability:risk_probability,mitigation:mitigation,
            decision_rationale:decision_rationale,decision_date:decision_date,
            occurred_date:occurred_date,participants:participants,action_items:action_items
        )
    }

    private enum CodingKeys:String,CodingKey {
        case id,project_id,title,body,kind,stage_id,is_pinned,position,created_at,updated_at
        case status,owner,tags,target_date,risk_impact,risk_probability,mitigation
        case decision_rationale,decision_date,occurred_date,participants,action_items
    }
    public init(from decoder:Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        id = try values.decode(Int64.self,forKey:.id)
        project_id = try values.decode(Int64.self,forKey:.project_id)
        title = try values.decode(String.self,forKey:.title)
        body = try values.decode(String.self,forKey:.body)
        kind = try values.decodeIfPresent(ProjectNoteKind.self,forKey:.kind) ?? .general
        stage_id = try values.decodeIfPresent(Int64.self,forKey:.stage_id)
        is_pinned = try values.decodeIfPresent(Bool.self,forKey:.is_pinned) ?? false
        position = try values.decode(Int64.self,forKey:.position)
        created_at = try values.decodeIfPresent(String.self,forKey:.created_at) ?? ""
        updated_at = try values.decodeIfPresent(String.self,forKey:.updated_at) ?? ""
        status = try values.decodeIfPresent(ProjectNoteStatus.self,forKey:.status) ?? .active
        owner = try values.decodeIfPresent(String.self,forKey:.owner) ?? ""
        tags = try values.decodeIfPresent([String].self,forKey:.tags) ?? []
        target_date = try values.decodeIfPresent(String.self,forKey:.target_date) ?? ""
        risk_impact = try values.decodeIfPresent(ProjectRiskLevel.self,forKey:.risk_impact) ?? .unspecified
        risk_probability = try values.decodeIfPresent(ProjectRiskLevel.self,forKey:.risk_probability) ?? .unspecified
        mitigation = try values.decodeIfPresent(String.self,forKey:.mitigation) ?? ""
        decision_rationale = try values.decodeIfPresent(String.self,forKey:.decision_rationale) ?? ""
        decision_date = try values.decodeIfPresent(String.self,forKey:.decision_date) ?? ""
        occurred_date = try values.decodeIfPresent(String.self,forKey:.occurred_date) ?? ""
        participants = try values.decodeIfPresent([String].self,forKey:.participants) ?? []
        action_items = try values.decodeIfPresent([String].self,forKey:.action_items) ?? []
    }
}

public enum ProjectWorkItemKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case task
    case feature
    case bug
    case research
    case technical_debt
    case documentation
    case testing
    public var id: String { rawValue }
}

public enum ProjectWorkflowState: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case backlog
    case ready
    case in_progress
    case review
    case testing
    case paused
    public var id: String { rawValue }
}

/// A concise task state shown in task editors and on the project timeline.
/// It is derived from the persisted task status, workflow state and blockers;
/// the database deliberately keeps those richer sources separate.
public enum TaskExecutionStatus: String, CaseIterable, Identifiable, Sendable {
    case inProgress
    case testing
    case blocked
    case completed
    case archived
    public var id: String { rawValue }
}

/// A typed command for changing the concise task state without exposing the
/// underlying combination of task status, workflow and manual block fields.
public enum TaskStateChange: Equatable, Sendable {
    case inProgress
    case testing
    case blocked(reason: String)
    case completed
    case archived
    /// Returns an archived task to the active set without rewriting its
    /// persisted workflow state or blocker. Those planning values are kept
    /// while a task is archived and determine whether the restored task is
    /// shown as in progress, testing or blocked.
    case restored
}

public func taskExecutionStatus(taskStatus: String, workflowState: ProjectWorkflowState,
                                isBlocked: Bool) -> TaskExecutionStatus {
    if taskStatus == "archived" { return .archived }
    if taskStatus == "done" { return .completed }
    if isBlocked { return .blocked }
    if workflowState == .testing { return .testing }
    return .inProgress
}

public enum ProjectScheduleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case task
    case milestone
    public var id: String { rawValue }
}

public struct TaskPlanningDetailsInput: Codable, Equatable, Sendable {
    public var kind: ProjectWorkItemKind
    public var state: ProjectWorkflowState
    public var assignee: String
    public var story_points: Int
    public var labels: [String]
    public var description: String
    public var schedule_mode: ProjectScheduleMode
    public init(kind: ProjectWorkItemKind = .task, state: ProjectWorkflowState = .automatic,
                assignee: String = "", story_points: Int = 0, labels: [String] = [],
                description: String = "", schedule_mode: ProjectScheduleMode = .automatic) {
        self.kind = kind
        self.state = state
        self.assignee = assignee
        self.story_points = story_points
        self.labels = labels
        self.description = description
        self.schedule_mode = schedule_mode
    }
    public func validated() throws -> TaskPlanningDetailsInput {
        var value = self
        value.assignee = try Validation.text(assignee,name:"Ответственный",limit:120)
        try Validation.integer(story_points,name:"Story points",range:0...100)
        value.description = try Validation.text(description,name:"Описание работы",limit:5000)
        guard labels.count <= 8 else {
            throw PlannerError.invalid("Можно указать не более 8 меток.")
        }
        value.labels = try labels.map {
            try Validation.text($0,name:"Метка",limit:32,required:true)
        }
        var canonical:Set<String> = []
        for label in value.labels {
            let key = label.folding(options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"ru_RU"))
            guard canonical.insert(key).inserted else {
                throw PlannerError.invalid("Метки задачи не должны повторяться.")
            }
        }
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case kind,state,assignee,story_points,labels,description,schedule_mode
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        kind = try values.decodeIfPresent(ProjectWorkItemKind.self,forKey:.kind) ?? .task
        state = try values.decodeIfPresent(ProjectWorkflowState.self,forKey:.state) ?? .automatic
        assignee = try values.decodeIfPresent(String.self,forKey:.assignee) ?? ""
        story_points = try values.decodeIfPresent(Int.self,forKey:.story_points) ?? 0
        labels = try values.decodeIfPresent([String].self,forKey:.labels) ?? []
        description = try values.decodeIfPresent(String.self,forKey:.description) ?? ""
        schedule_mode = try values.decodeIfPresent(ProjectScheduleMode.self,forKey:.schedule_mode) ?? .automatic
    }
}

/// Project-planning metadata that is not already part of the legacy task row.
/// `due_date` is read from and written to `tasks.due_date`; it is deliberately
/// not duplicated by the planning table.
public struct TaskPlanning: Codable, Equatable, Sendable {
    public var task_id: Int64
    public var project_id: Int64
    public var stage_id: Int64?
    public var start_date: String
    public var due_date: String
    public var manual_block_reason: String
    public var predecessor_ids: [Int64]
    public var kind: ProjectWorkItemKind
    public var state: ProjectWorkflowState
    public var assignee: String
    public var story_points: Int
    public var labels: [String]
    public var description: String
    public var schedule_mode: ProjectScheduleMode
    public var created_at: String
    public var updated_at: String
    public init(task_id: Int64, project_id: Int64, stage_id: Int64? = nil,
                start_date: String = "", due_date: String = "",
                manual_block_reason: String = "", predecessor_ids: [Int64] = [],
                kind: ProjectWorkItemKind = .task, state: ProjectWorkflowState = .automatic,
                assignee: String = "", story_points: Int = 0, labels: [String] = [],
                description: String = "", schedule_mode: ProjectScheduleMode = .automatic,
                created_at: String = "", updated_at: String = "") {
        self.task_id = task_id
        self.project_id = project_id
        self.stage_id = stage_id
        self.start_date = start_date
        self.due_date = due_date
        self.manual_block_reason = manual_block_reason
        self.predecessor_ids = predecessor_ids
        self.kind = kind
        self.state = state
        self.assignee = assignee
        self.story_points = story_points
        self.labels = labels
        self.description = description
        self.schedule_mode = schedule_mode
        self.created_at = created_at
        self.updated_at = updated_at
    }
    public var detailsInput: TaskPlanningDetailsInput {
        TaskPlanningDetailsInput(
            kind:kind,state:state,assignee:assignee,story_points:story_points,labels:labels,
            description:description,schedule_mode:schedule_mode
        )
    }

    private enum CodingKeys: String, CodingKey {
        case task_id,project_id,stage_id,start_date,due_date,manual_block_reason,predecessor_ids
        case kind,state,assignee,story_points,labels,description,schedule_mode,created_at,updated_at
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        task_id = try values.decode(Int64.self,forKey:.task_id)
        project_id = try values.decode(Int64.self,forKey:.project_id)
        stage_id = try values.decodeIfPresent(Int64.self,forKey:.stage_id)
        start_date = try values.decodeIfPresent(String.self,forKey:.start_date) ?? ""
        due_date = try values.decodeIfPresent(String.self,forKey:.due_date) ?? ""
        manual_block_reason = try values.decodeIfPresent(String.self,forKey:.manual_block_reason) ?? ""
        predecessor_ids = try values.decodeIfPresent([Int64].self,forKey:.predecessor_ids) ?? []
        kind = try values.decodeIfPresent(ProjectWorkItemKind.self,forKey:.kind) ?? .task
        state = try values.decodeIfPresent(ProjectWorkflowState.self,forKey:.state) ?? .automatic
        assignee = try values.decodeIfPresent(String.self,forKey:.assignee) ?? ""
        story_points = try values.decodeIfPresent(Int.self,forKey:.story_points) ?? 0
        labels = try values.decodeIfPresent([String].self,forKey:.labels) ?? []
        description = try values.decodeIfPresent(String.self,forKey:.description) ?? ""
        schedule_mode = try values.decodeIfPresent(ProjectScheduleMode.self,forKey:.schedule_mode) ?? .automatic
        created_at = try values.decodeIfPresent(String.self,forKey:.created_at) ?? ""
        updated_at = try values.decodeIfPresent(String.self,forKey:.updated_at) ?? ""
    }
}

/// A directed edge: `task_id` cannot start until `predecessor_task_id` is done.
public struct TaskDependency: Codable, Equatable, Sendable {
    public var task_id: Int64
    public var predecessor_task_id: Int64
    public var created_at: String
    public init(task_id: Int64, predecessor_task_id: Int64, created_at: String = "") {
        self.task_id = task_id
        self.predecessor_task_id = predecessor_task_id
        self.created_at = created_at
    }
}

/// One transactionally consistent view of all persisted planning data for a
/// project. Tasks include archived rows so dependencies are never hidden.
public struct ProjectPlanning: Codable, Equatable, Sendable {
    public var project: PlannerProject
    public var stages: [ProjectStage]
    public var tasks: [PlannerTask]
    public var task_planning: [TaskPlanning]
    public var dependencies: [TaskDependency]
    public var notes: [ProjectNote]
    public init(project: PlannerProject, stages: [ProjectStage], tasks: [PlannerTask],
                task_planning: [TaskPlanning], dependencies: [TaskDependency],
                notes: [ProjectNote] = []) {
        self.project = project
        self.stages = stages
        self.tasks = tasks
        self.task_planning = task_planning
        self.dependencies = dependencies
        self.notes = notes
    }
}

/// A transactionally consistent read used to initialize or refresh the app.
public struct PlannerStoreSnapshot: Codable, Equatable, Sendable {
    public var projects: [PlannerProject]
    public var project_materials: [ProjectMaterial]
    public var project_planning: [ProjectPlanning]
    public var tasks: [PlannerTask]
    public var messages: [ChatMessage]
    public var day_plan: DayPlan?
    public init(projects: [PlannerProject], project_materials: [ProjectMaterial],
                project_planning: [ProjectPlanning], tasks: [PlannerTask],
                messages: [ChatMessage], day_plan: DayPlan?) {
        self.projects = projects
        self.project_materials = project_materials
        self.project_planning = project_planning
        self.tasks = tasks
        self.messages = messages
        self.day_plan = day_plan
    }
}

/// Persisted metadata for a user-selected file. The file itself remains in
/// its original location; `bookmark_data` is an opaque macOS access token.
public struct ProjectMaterialInput: Codable, Equatable, Sendable {
    public var display_name: String
    public var content_type: String
    public var byte_size: Int64
    public var bookmark_data: Data
    public var last_known_path: String
    public var file_identity: String
    public init(display_name: String, content_type: String = "", byte_size: Int64,
                bookmark_data: Data, last_known_path: String, file_identity: String) {
        self.display_name = display_name
        self.content_type = content_type
        self.byte_size = byte_size
        self.bookmark_data = bookmark_data
        self.last_known_path = last_known_path
        self.file_identity = file_identity
    }
    public func validated() throws -> ProjectMaterialInput {
        var value = self
        value.display_name = try Validation.text(display_name,name:"Имя файла",limit:255,required:true)
        value.content_type = try Validation.text(content_type,name:"Тип файла",limit:255)
        value.file_identity = try Validation.text(file_identity,name:"Идентификатор файла",limit:1024,required:true)
        guard byte_size >= 0 else { throw PlannerError.invalid("Размер файла не может быть отрицательным.") }
        guard !bookmark_data.isEmpty,bookmark_data.count <= 4 * 1024 * 1024 else {
            throw PlannerError.invalid("Закладка файла должна занимать от 1 байта до 4 МБ.")
        }
        guard !last_known_path.isEmpty,last_known_path.unicodeScalars.count <= 4096,
              !last_known_path.contains("\0") else {
            throw PlannerError.invalid("Путь к файлу должен занимать от 1 до 4096 символов и не содержать нулевой символ.")
        }
        value.last_known_path = last_known_path
        return value
    }
}

public struct ProjectMaterial: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var project_id: Int64
    public var display_name: String
    public var content_type: String
    public var byte_size: Int64
    public var bookmark_data: Data
    public var last_known_path: String
    public var file_identity: String
    public var position: Int64
    public var created_at: String
    public var updated_at: String
    public init(id: Int64, project_id: Int64, input: ProjectMaterialInput, position: Int64,
                created_at: String = "", updated_at: String = "") {
        self.id = id
        self.project_id = project_id
        display_name = input.display_name
        content_type = input.content_type
        byte_size = input.byte_size
        bookmark_data = input.bookmark_data
        last_known_path = input.last_known_path
        file_identity = input.file_identity
        self.position = position
        self.created_at = created_at
        self.updated_at = updated_at
    }
    public var input: ProjectMaterialInput {
        ProjectMaterialInput(display_name:display_name,content_type:content_type,byte_size:byte_size,
                             bookmark_data:bookmark_data,last_known_path:last_known_path,
                             file_identity:file_identity)
    }
}

public struct Draft: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var status: String
    public var task_id: Int64?
    public var task: TaskInput
}
public struct ChatMessage: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64
    public var role: String
    public var content: String
    public var created_at: String
    public var drafts: [Draft]
    public init(id: Int64, role: String, content: String, created_at: String = "", drafts: [Draft] = []) {
        self.id = id; self.role = role; self.content = content
        self.created_at = created_at; self.drafts = drafts
    }
}
public struct PlanSettings: Codable, Equatable, Sendable {
    public var day: String
    public var start: String
    public var end: String
    public var focus: Int
    public var pause: Int
    public var project: String
    public var busy: String
    public init(day: String, start: String = "10:00", end: String = "12:00", focus: Int = 50,
                pause: Int = 10, project: String = "", busy: String = "") {
        self.day = day; self.start = start; self.end = end; self.focus = focus
        self.pause = pause; self.project = project; self.busy = busy
    }
}
public struct PlanBlock: Codable, Equatable, Sendable {
    public var kind: String
    public var start: String
    public var end: String
    public var minutes: Int
    public var title: String
    public var task_id: Int64?
    public var project: String?
}
public struct RemainingWork: Codable, Equatable, Sendable {
    public var task_id: Int64
    public var title: String
    public var minutes: Int
}
public struct DayPlan: Codable, Equatable, Sendable {
    public var day: String
    public var start: String
    public var end: String
    public var focus: Int
    public var pause: Int
    public var project: String
    public var busy: String
    public var blocks: [PlanBlock]
    public var remaining: [RemainingWork]
    public var work_minutes: Int
    public var remaining_minutes: Int
    public var saved_at: String
    public var settings: PlanSettings {
        PlanSettings(day: day, start: start, end: end, focus: focus, pause: pause, project: project, busy: busy)
    }
}
public struct ModelReply: Codable, Equatable, Sendable {
    public var reply: String
    public var tasks: [TaskInput]
}
public struct ModelHealth: Equatable, Sendable {
    public var connected: Bool
    public var ready: Bool
    public var message: String
    public init(connected: Bool = false, ready: Bool = false, message: String = "Связь ещё не проверена") {
        self.connected = connected; self.ready = ready; self.message = message
    }
}
public enum PlannerClock {
    public static func now() -> String { ISO8601DateFormatter().string(from: Date()) }
    public static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"; return f.string(from: date)
    }
    public static func time(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
    public static func date(_ day: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian); f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm"; f.isLenient = false
        return f.date(from: day + " 12:00")
    }
    public static func timestampDate(_ timestamp: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let date = f.date(from: timestamp) { return date }
        f.formatOptions.insert(.withFractionalSeconds)
        return f.date(from: timestamp)
    }
}
