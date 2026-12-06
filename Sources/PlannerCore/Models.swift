import Foundation

public enum PlannerError: Error, LocalizedError, Equatable {
    case invalid(String)
    case storage(String)
    case model(String)
    case authorizationDenied(ProjectAuthorizationDecision)
    public var errorDescription: String? {
        switch self {
        case .invalid(let s), .storage(let s), .model(let s): return s
        case .authorizationDenied(let decision):
            return decision.reason ?? "Недостаточно прав для выполнения действия."
        }
    }
}

/// Stable identity for every new collaboration entity. Legacy planning rows
/// retain their integer identifiers; workspaces, members and memberships use
/// UUIDs so their identity remains valid when a future sync layer remaps local
/// storage or merges records created on different devices.
public struct TeamEntityID: RawRepresentable, Codable, Hashable, Comparable, Sendable {
    public let rawValue: UUID
    public init(rawValue: UUID) { self.rawValue = rawValue }
    public init() { rawValue = UUID() }
    public init?(storageValue: String) {
        guard let value = UUID(uuidString:storageValue) else { return nil }
        rawValue = value
    }
    public var storageValue: String { rawValue.uuidString.lowercased() }
    public static func < (lhs:TeamEntityID,rhs:TeamEntityID) -> Bool {
        lhs.storageValue < rhs.storageValue
    }
    public init(from decoder:Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let identifier = TeamEntityID(storageValue:value) else {
            throw DecodingError.dataCorruptedError(
                in:container,debugDescription:"Ожидался корректный UUID командной сущности."
            )
        }
        self = identifier
    }
    public func encode(to encoder:Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

/// Local-first revision metadata. `version` is monotonically increased by
/// every accepted mutation and is deliberately separate from SQLite's schema
/// version; a future synchronizer can therefore compare individual records.
public struct VersionedRecordMetadata: Codable, Equatable, Sendable {
    public var createdAt: String
    public var updatedAt: String
    public var version: Int64
    public var archivedAt: String?
    public init(createdAt:String = PlannerClock.now(),updatedAt:String? = nil,
                version:Int64 = 1,archivedAt:String? = nil) {
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.version = version
        self.archivedAt = archivedAt
    }
    public var isArchived: Bool { archivedAt != nil }
    public func validated() throws -> VersionedRecordMetadata {
        guard version >= 1 else {
            throw PlannerError.invalid("Версия записи должна быть положительной.")
        }
        guard let created = PlannerClock.timestampDate(createdAt),
              let updated = PlannerClock.timestampDate(updatedAt),updated >= created else {
            throw PlannerError.invalid("Временные метки командной записи некорректны.")
        }
        if let archivedAt {
            guard let archived = PlannerClock.timestampDate(archivedAt),
                  archived >= created,archived <= updated else {
                throw PlannerError.invalid("Дата архивации командной записи некорректна.")
            }
        }
        return self
    }
    public func touched(at timestamp:String = PlannerClock.now()) throws -> VersionedRecordMetadata {
        let current = try validated()
        guard let changed = PlannerClock.timestampDate(timestamp),
              let previous = PlannerClock.timestampDate(current.updatedAt),changed >= previous else {
            throw PlannerError.invalid("Новое изменение не может предшествовать предыдущему.")
        }
        guard current.version < Int64.max else {
            throw PlannerError.invalid("Версия записи вышла за допустимый диапазон.")
        }
        var value = current
        value.updatedAt = timestamp
        value.version += 1
        return value
    }
    public func archived(at timestamp:String = PlannerClock.now()) throws -> VersionedRecordMetadata {
        var value = try touched(at:timestamp)
        value.archivedAt = timestamp
        return value
    }
    public func restored(at timestamp:String = PlannerClock.now()) throws -> VersionedRecordMetadata {
        var value = try touched(at:timestamp)
        value.archivedAt = nil
        return value
    }
}

public struct TeamWorkspace: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var name: String
    public var metadata: VersionedRecordMetadata
    public init(id:TeamEntityID = TeamEntityID(),name:String,
                metadata:VersionedRecordMetadata = VersionedRecordMetadata()) {
        self.id = id
        self.name = name
        self.metadata = metadata
    }
    public func validated() throws -> TeamWorkspace {
        var value = self
        value.name = try Validation.text(name,name:"Рабочее пространство",limit:80,required:true)
        value.metadata = try metadata.validated()
        return value
    }
}

public struct TeamMember: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var workspaceID: TeamEntityID
    public var displayName: String
    public var jobTitle: String
    public var email: String
    public var phone: String
    public var contactNote: String
    public var accent: ProjectAccent
    public var avatarData: Data?
    public var metadata: VersionedRecordMetadata
    public init(id:TeamEntityID = TeamEntityID(),workspaceID:TeamEntityID,
                displayName:String,jobTitle:String = "",email:String = "",phone:String = "",
                contactNote:String = "",accent:ProjectAccent = .automatic,
                avatarData:Data? = nil,
                metadata:VersionedRecordMetadata = VersionedRecordMetadata()) {
        self.id = id
        self.workspaceID = workspaceID
        self.displayName = displayName
        self.jobTitle = jobTitle
        self.email = email
        self.phone = phone
        self.contactNote = contactNote
        self.accent = accent
        self.avatarData = avatarData
        self.metadata = metadata
    }
    public func validated() throws -> TeamMember {
        var value = self
        value.displayName = try Validation.text(
            displayName,name:"Участник",limit:120,required:true
        )
        value.jobTitle = try Validation.text(jobTitle,name:"Должность",limit:120)
        value.email = try Validation.text(email,name:"Электронная почта",limit:254)
        value.phone = try Validation.text(phone,name:"Телефон",limit:50)
        value.contactNote = try Validation.text(contactNote,name:"Контакты",limit:500)
        if let avatarData {
            guard !avatarData.isEmpty,avatarData.count <= 2 * 1024 * 1024 else {
                throw PlannerError.invalid("Аватар должен занимать от 1 байта до 2 МБ.")
            }
        }
        value.metadata = try metadata.validated()
        return value
    }
    public var isActive: Bool { !metadata.isArchived }
    public var input: TeamMemberInput {
        TeamMemberInput(
            displayName:displayName,jobTitle:jobTitle,email:email,phone:phone,
            contactNote:contactNote,accent:accent,avatarData:avatarData
        )
    }
}

public struct TeamMemberInput: Codable, Equatable, Sendable {
    public var displayName: String
    public var jobTitle: String
    public var email: String
    public var phone: String
    public var contactNote: String
    public var accent: ProjectAccent
    public var avatarData: Data?
    public init(displayName:String = "",jobTitle:String = "",email:String = "",
                phone:String = "",contactNote:String = "",
                accent:ProjectAccent = .automatic,avatarData:Data? = nil) {
        self.displayName = displayName
        self.jobTitle = jobTitle
        self.email = email
        self.phone = phone
        self.contactNote = contactNote
        self.accent = accent
        self.avatarData = avatarData
    }
    public func validated() throws -> TeamMemberInput {
        let checked = try TeamMember(
            workspaceID:TeamEntityID(),displayName:displayName,jobTitle:jobTitle,email:email,
            phone:phone,contactNote:contactNote,accent:accent,avatarData:avatarData
        ).validated()
        return checked.input
    }
}

/// Product role inside one project. It describes authority; it does not
/// replace the concrete responsibility for a project, stage or task.
public enum ProjectMembershipRole: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case owner
    case manager
    case member
    case viewer
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .owner:return "Владелец"
        case .manager:return "Руководитель"
        case .member:return "Участник"
        case .viewer:return "Наблюдатель"
        }
    }
}

/// The local principal on whose behalf a store mutation is performed.
///
/// `localAdministrator` preserves the single-user local-first workflow and is
/// deliberately explicit: it is not inferred from a profile name or a project
/// membership. A member principal always receives its current role from the
/// database at authorization time. Maintenance/system authority is kept
/// internal to PlannerCore and is never exposed as a public bypass.
public enum ProjectAuthorizationPrincipal: Equatable, Hashable, Sendable {
    case localAdministrator
    case member(TeamEntityID)
}

/// Stable domain actions shared by Core, the UI and a future server-side
/// authorizer. Releases currently use project stages and therefore share
/// `manageProjectStages`.
public enum ProjectAuthorizationAction: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case viewProject
    case createProject
    case editProjectSettings
    case manageProjectLifecycle
    case manageProjectTeam
    case manageProjectOwnership
    case manageProjectStages
    case manageTaskAssignments
    case editProjectContent
    case editProjectTasks
    case editTaskPlanning
    case duplicateProject
    case manageWorkspaceMembers
    case manageWorkspaceData
    public var id: String { rawValue }
}

/// Machine-readable denial causes. UI may use the localized `reason` carried
/// by `ProjectAuthorizationDecision`, while integrations should branch on this
/// value instead of parsing user-facing text.
public enum ProjectAuthorizationReasonCode: String, Codable, Equatable, Hashable, Sendable {
    case actorNotFound
    case actorInactive
    case projectNotFound
    case projectArchived
    case membershipMissing
    case membershipInactive
    case insufficientRole
    case administratorRequired
}

public struct ProjectAuthorizationDecision: Equatable, Sendable {
    public var action: ProjectAuthorizationAction
    public var principal: ProjectAuthorizationPrincipal
    public var projectID: Int64?
    public var role: ProjectMembershipRole?
    public var isAllowed: Bool
    public var reasonCode: ProjectAuthorizationReasonCode?
    public var reason: String?
    public init(action:ProjectAuthorizationAction,principal:ProjectAuthorizationPrincipal,
                projectID:Int64?,role:ProjectMembershipRole? = nil,isAllowed:Bool,
                reasonCode:ProjectAuthorizationReasonCode? = nil,reason:String? = nil) {
        self.action = action
        self.principal = principal
        self.projectID = projectID
        self.role = role
        self.isAllowed = isAllowed
        self.reasonCode = reasonCode
        self.reason = reason
    }
}

public enum ProjectAuditActorKind: String, Codable, Equatable, Hashable, Sendable {
    case localAdministrator
    case member
    case system
}

/// Compatibility representation for callers written against schema v13.
/// Schema v14 stores and transports the richer `ActivityLogEntry`; the legacy
/// API projects those entries into this shape without creating a second row.
public struct ProjectAuditEvent: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var workspaceID: TeamEntityID
    public var projectID: Int64?
    public var actorMemberID: TeamEntityID?
    public var actorKind: ProjectAuditActorKind
    public var action: ProjectAuthorizationAction
    public var targetKind: String
    public var targetID: String?
    public var occurredAt: String
    public var detailsJSON: String
    public init(id:TeamEntityID = TeamEntityID(),workspaceID:TeamEntityID,projectID:Int64?,
                actorMemberID:TeamEntityID?,actorKind:ProjectAuditActorKind,
                action:ProjectAuthorizationAction,targetKind:String,targetID:String? = nil,
                occurredAt:String = PlannerClock.now(),detailsJSON:String = "{}") {
        self.id = id
        self.workspaceID = workspaceID
        self.projectID = projectID
        self.actorMemberID = actorMemberID
        self.actorKind = actorKind
        self.action = action
        self.targetKind = targetKind
        self.targetID = targetID
        self.occurredAt = occurredAt
        self.detailsJSON = detailsJSON
    }
}

/// Origin of a persisted activity event. The value describes the process that
/// initiated the mutation rather than the actor type: an imported event may
/// still retain a human author snapshot without granting that author access in
/// the destination workspace.
public enum ActivityLogSource: String, Codable, CaseIterable, Hashable, Sendable {
    case localUser
    case automation
    case importProcess
    case recovery
    case migration
    case system
}

/// Stable entity vocabulary used by project feeds and entity histories. It is
/// intentionally independent from localized UI labels.
public enum ActivityLogEntityKind: String, Codable, CaseIterable, Hashable, Sendable {
    case workspace
    case project
    case teamMember
    case projectMember
    case stage
    case stageCollection
    case sprint
    case release
    case task
    case taskDependency
    case note
    case noteCollection
    case material
    case materialCollection
    case comment
    case dayPlan
    case message
    case draft
}

/// Domain meaning of an activity event. Authorization remains available in
/// `authorizationAction`, while this value is suitable for a human activity
/// feed and filters.
public enum ActivityLogAction: String, Codable, CaseIterable, Hashable, Sendable {
    case created
    case updated
    case archived
    case restored
    case deleted
    case reordered
    case moved
    case duplicated
    case imported
    case activated
    case deactivated
    case statusChanged
    case assigneeChanged
    case deadlineChanged
    case priorityChanged
    case stageChanged
    case sprintChanged
    case releaseChanged
    case dependencyAdded
    case dependencyRemoved
    case blocked
    case unblocked
    case commentAdded
    case commentUpdated
    case commentDeleted
    case materialAdded
    case materialUpdated
    case materialRemoved
    case membershipChanged
    case ownershipChanged
    case planSaved
    case planDeleted
}

/// A deliberately small and presentation-safe field delta. Values are capped
/// and redacted before persistence; file paths, bookmarks, credentials and
/// free-form document bodies never enter this structure.
public struct ActivityFieldChange: Codable, Equatable, Hashable, Sendable {
    public var oldValue: String?
    public var newValue: String?
    public init(oldValue:String? = nil,newValue:String? = nil) {
        self.oldValue = oldValue
        self.newValue = newValue
    }
}

public struct ActivityLogEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: TeamEntityID
    public var workspaceID: TeamEntityID
    public var projectID: Int64?
    public var actorMemberID: TeamEntityID?
    public var actorDisplayName: String
    public var actorKind: ProjectAuditActorKind
    public var authorizationAction: ProjectAuthorizationAction
    public var entityKind: ActivityLogEntityKind
    public var entityID: String?
    public var action: ActivityLogAction
    public var source: ActivityLogSource
    public var occurredAt: String
    public var changedFieldsJSON: String
    public var correlationID: TeamEntityID?
    public init(id:TeamEntityID = TeamEntityID(),workspaceID:TeamEntityID,projectID:Int64?,
                actorMemberID:TeamEntityID?,actorDisplayName:String,
                actorKind:ProjectAuditActorKind,
                authorizationAction:ProjectAuthorizationAction,
                entityKind:ActivityLogEntityKind,entityID:String? = nil,
                action:ActivityLogAction,source:ActivityLogSource,
                occurredAt:String = PlannerClock.now(),changedFieldsJSON:String = "{}",
                correlationID:TeamEntityID? = nil) {
        self.id = id
        self.workspaceID = workspaceID
        self.projectID = projectID
        self.actorMemberID = actorMemberID
        self.actorDisplayName = actorDisplayName
        self.actorKind = actorKind
        self.authorizationAction = authorizationAction
        self.entityKind = entityKind
        self.entityID = entityID
        self.action = action
        self.source = source
        self.occurredAt = occurredAt
        self.changedFieldsJSON = changedFieldsJSON
        self.correlationID = correlationID
    }
    public var changedFields: [String:ActivityFieldChange] {
        guard let data = changedFieldsJSON.data(using:.utf8) else { return [:] }
        return (try? JSONDecoder().decode([String:ActivityFieldChange].self,from:data)) ?? [:]
    }
}

public struct ActivityLogCursor: Codable, Equatable, Hashable, Sendable {
    public var occurredAt: String
    public var id: TeamEntityID
    /// SQLite insertion sequence disambiguates entries produced in the same
    /// clock tick. A legacy nil sequence is resolved from this exact event in
    /// the requested filtered scope; missing or foreign cursors fail closed.
    public var sequence: Int64?
    public init(occurredAt:String,id:TeamEntityID,sequence:Int64? = nil) {
        self.occurredAt = occurredAt
        self.id = id
        self.sequence = sequence
    }
}

public struct ActivityLogFilter: Codable, Equatable, Hashable, Sendable {
    public var actorMemberID: TeamEntityID?
    public var actions: Set<ActivityLogAction>
    public var entityKinds: Set<ActivityLogEntityKind>
    public var sources: Set<ActivityLogSource>
    public var fromOccurredAt: String?
    public var throughOccurredAt: String?
    public init(actorMemberID:TeamEntityID? = nil,
                actions:Set<ActivityLogAction> = [],
                entityKinds:Set<ActivityLogEntityKind> = [],
                sources:Set<ActivityLogSource> = [],
                fromOccurredAt:String? = nil,throughOccurredAt:String? = nil) {
        self.actorMemberID = actorMemberID
        self.actions = actions
        self.entityKinds = entityKinds
        self.sources = sources
        self.fromOccurredAt = fromOccurredAt
        self.throughOccurredAt = throughOccurredAt
    }
}

public struct ActivityLogPage: Codable, Equatable, Sendable {
    public var entries: [ActivityLogEntry]
    public var nextCursor: ActivityLogCursor?
    public init(entries:[ActivityLogEntry],nextCursor:ActivityLogCursor?) {
        self.entries = entries
        self.nextCursor = nextCursor
    }
}

/// A first-class project discussion item. Comments may belong to the project
/// itself or to one task; the author name is snapshotted so history remains
/// readable after a member is deactivated. Bodies never enter `activity_log`.
public struct ProjectCommentInput: Codable, Equatable, Sendable {
    public var body: String
    public var taskID: Int64?
    public var parentCommentID: TeamEntityID?
    public var mentionedMemberIDs: [TeamEntityID]
    public var memberLinkIDs: [TeamEntityID]
    public var taskLinkIDs: [Int64]
    public var stageLinkIDs: [Int64]
    public var materialLinkIDs: [Int64]
    public init(body:String = "",taskID:Int64? = nil,
                parentCommentID:TeamEntityID? = nil,
                mentionedMemberIDs:[TeamEntityID] = [],
                memberLinkIDs:[TeamEntityID] = [],taskLinkIDs:[Int64] = [],
                stageLinkIDs:[Int64] = [],materialLinkIDs:[Int64] = []) {
        self.body = body
        self.taskID = taskID
        self.parentCommentID = parentCommentID
        self.mentionedMemberIDs = mentionedMemberIDs
        self.memberLinkIDs = memberLinkIDs
        self.taskLinkIDs = taskLinkIDs
        self.stageLinkIDs = stageLinkIDs
        self.materialLinkIDs = materialLinkIDs
    }
    public func validated() throws -> ProjectCommentInput {
        var value = self
        value.body = try Validation.text(
            body,name:"Комментарий",limit:4_000,required:true
        )
        if let taskID,taskID <= 0 {
            throw PlannerError.invalid("Комментарий связан с некорректной задачей.")
        }
        func unique<T:Hashable>(_ values:[T],name:String,limit:Int = 100) throws -> [T] {
            guard values.count <= limit,Set(values).count == values.count else {
                throw PlannerError.invalid("\(name) содержат повторения или превышают допустимый размер.")
            }
            return values
        }
        value.mentionedMemberIDs = try unique(mentionedMemberIDs,name:"Упоминания")
        value.memberLinkIDs = try unique(memberLinkIDs,name:"Ссылки на участников")
        value.taskLinkIDs = try unique(taskLinkIDs,name:"Ссылки на задачи")
        value.stageLinkIDs = try unique(stageLinkIDs,name:"Ссылки на этапы")
        value.materialLinkIDs = try unique(materialLinkIDs,name:"Ссылки на материалы")
        guard (value.taskLinkIDs + value.stageLinkIDs + value.materialLinkIDs)
            .allSatisfy({ $0 > 0 }) else {
            throw PlannerError.invalid("Комментарий содержит некорректную ссылку.")
        }
        return value
    }
}

public struct ProjectComment: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var projectID: Int64
    public var taskID: Int64?
    public var parentCommentID: TeamEntityID?
    public var authorMemberID: TeamEntityID?
    public var authorDisplayName: String
    public var body: String
    public var mentionedMemberIDs: [TeamEntityID]
    public var memberLinkIDs: [TeamEntityID]
    public var taskLinkIDs: [Int64]
    public var stageLinkIDs: [Int64]
    public var materialLinkIDs: [Int64]
    public var createdAt: String
    public var updatedAt: String
    public var editedAt: String?
    public var deletedAt: String?
    public var version: Int64
    public init(id:TeamEntityID = TeamEntityID(),projectID:Int64,taskID:Int64? = nil,
                parentCommentID:TeamEntityID? = nil,
                authorMemberID:TeamEntityID? = nil,authorDisplayName:String,
                body:String,mentionedMemberIDs:[TeamEntityID] = [],
                memberLinkIDs:[TeamEntityID] = [],taskLinkIDs:[Int64] = [],
                stageLinkIDs:[Int64] = [],materialLinkIDs:[Int64] = [],
                createdAt:String,updatedAt:String,editedAt:String? = nil,
                deletedAt:String? = nil,version:Int64 = 1) {
        self.id = id
        self.projectID = projectID
        self.taskID = taskID
        self.parentCommentID = parentCommentID
        self.authorMemberID = authorMemberID
        self.authorDisplayName = authorDisplayName
        self.body = body
        self.mentionedMemberIDs = mentionedMemberIDs
        self.memberLinkIDs = memberLinkIDs
        self.taskLinkIDs = taskLinkIDs
        self.stageLinkIDs = stageLinkIDs
        self.materialLinkIDs = materialLinkIDs
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.editedAt = editedAt
        self.deletedAt = deletedAt
        self.version = version
    }
    public var isEdited: Bool { editedAt != nil }
    public var isDeleted: Bool { deletedAt != nil }
    public var input: ProjectCommentInput {
        ProjectCommentInput(
            body:body,taskID:taskID,parentCommentID:parentCommentID,
            mentionedMemberIDs:mentionedMemberIDs,memberLinkIDs:memberLinkIDs,
            taskLinkIDs:taskLinkIDs,stageLinkIDs:stageLinkIDs,
            materialLinkIDs:materialLinkIDs
        )
    }
}

/// Project-level and task-level discussions share one API while retaining a
/// stable, hashable identity for navigation and per-principal read state.
public struct ProjectDiscussionScope: Codable, Equatable, Hashable, Sendable {
    public var projectID: Int64
    public var taskID: Int64?
    public init(projectID:Int64,taskID:Int64? = nil) {
        self.projectID = projectID
        self.taskID = taskID
    }
}

public struct ProjectDiscussionState: Codable, Equatable, Sendable {
    public var scope: ProjectDiscussionScope
    public var memberID: TeamEntityID?
    public var isWatching: Bool
    public var lastReadAt: String?
    public var lastReadCommentID: TeamEntityID?
    public var unreadCount: Int
    public init(scope:ProjectDiscussionScope,memberID:TeamEntityID? = nil,
                isWatching:Bool = false,lastReadAt:String? = nil,
                lastReadCommentID:TeamEntityID? = nil,unreadCount:Int = 0) {
        self.scope = scope
        self.memberID = memberID
        self.isWatching = isWatching
        self.lastReadAt = lastReadAt
        self.lastReadCommentID = lastReadCommentID
        self.unreadCount = unreadCount
    }
}

public struct ProjectCommentSearchResult: Codable, Equatable, Sendable {
    public var comment: ProjectComment
    public var snippet: String
    public init(comment:ProjectComment,snippet:String) {
        self.comment = comment
        self.snippet = snippet
    }
}

public enum ProjectSprintState: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case planned
    case active
    case completed
    case archived
    public var id: String { rawValue }
}

public struct ProjectSprintInput: Codable, Equatable, Sendable {
    public var name: String
    public var goal: String
    public var state: ProjectSprintState
    public var startDate: String
    public var endDate: String
    public init(name:String = "",goal:String = "",state:ProjectSprintState = .planned,
                startDate:String = "",endDate:String = "") {
        self.name = name
        self.goal = goal
        self.state = state
        self.startDate = startDate
        self.endDate = endDate
    }
    public func validated() throws -> ProjectSprintInput {
        var value = self
        value.name = try Validation.text(name,name:"Спринт",limit:80,required:true)
        value.goal = try Validation.text(goal,name:"Цель спринта",limit:1_000)
        value.startDate = try Validation.day(startDate,optional:true)
        value.endDate = try Validation.day(endDate,optional:true)
        if !value.startDate.isEmpty,!value.endDate.isEmpty,value.startDate > value.endDate {
            throw PlannerError.invalid("Начало спринта не может быть позже окончания.")
        }
        return value
    }
}

public struct ProjectSprint: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var projectID: Int64
    public var input: ProjectSprintInput
    /// Lifecycle state restored when an archived sprint is reactivated.
    /// It is present only while `input.state == .archived`.
    public var archivedPreviousState: ProjectSprintState?
    public var position: Int
    public var createdAt: String
    public var updatedAt: String
    public var version: Int64
    public init(id:TeamEntityID = TeamEntityID(),projectID:Int64,input:ProjectSprintInput,
                archivedPreviousState:ProjectSprintState? = nil,position:Int,
                createdAt:String,updatedAt:String,version:Int64 = 1) {
        self.id = id
        self.projectID = projectID
        self.input = input
        self.archivedPreviousState = archivedPreviousState
        self.position = position
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.version = version
    }
    public var name:String { input.name }
    public var goal:String { input.goal }
    public var state:ProjectSprintState { input.state }
    public var startDate:String { input.startDate }
    public var endDate:String { input.endDate }
}

public struct TaskSprintAssignment: Codable, Equatable, Sendable {
    public var taskID: Int64
    public var sprintID: TeamEntityID
    public var createdAt: String
    public var updatedAt: String
    public init(taskID:Int64,sprintID:TeamEntityID,createdAt:String,updatedAt:String) {
        self.taskID = taskID
        self.sprintID = sprintID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct ProjectMembership: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var workspaceID: TeamEntityID
    public var projectID: Int64
    public var memberID: TeamEntityID
    public var role: ProjectMembershipRole
    public var metadata: VersionedRecordMetadata
    public init(id:TeamEntityID = TeamEntityID(),workspaceID:TeamEntityID,projectID:Int64,
                memberID:TeamEntityID,role:ProjectMembershipRole,
                metadata:VersionedRecordMetadata = VersionedRecordMetadata()) {
        self.id = id
        self.workspaceID = workspaceID
        self.projectID = projectID
        self.memberID = memberID
        self.role = role
        self.metadata = metadata
    }
    public func validated() throws -> ProjectMembership {
        guard projectID > 0 else {
            throw PlannerError.invalid("Участие должно относиться к существующему проекту.")
        }
        var value = self
        value.metadata = try metadata.validated()
        return value
    }
}

public struct ProjectTeamScope: Codable, Equatable, Sendable {
    public var projectID: Int64
    public var workspaceID: TeamEntityID
    public var metadata: VersionedRecordMetadata
    public init(projectID:Int64,workspaceID:TeamEntityID,
                metadata:VersionedRecordMetadata = VersionedRecordMetadata()) {
        self.projectID = projectID
        self.workspaceID = workspaceID
        self.metadata = metadata
    }
    public func validated() throws -> ProjectTeamScope {
        guard projectID > 0 else {
            throw PlannerError.invalid("Команда должна относиться к существующему проекту.")
        }
        var value = self
        value.metadata = try metadata.validated()
        return value
    }
}

/// Responsibility is intentionally independent from project permissions.
/// Owner/manager grant authority, while these values identify accountable and
/// informed people for concrete work.
public enum TeamResponsibilityKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case projectOwner
    case stageOwner
    case primaryAssignee
    case collaborator
    case watcher
    case noteOwner
    case meetingParticipant
    public var id: String { rawValue }
    public var isAccountable: Bool {
        self == .projectOwner || self == .stageOwner || self == .primaryAssignee || self == .noteOwner
    }
}

public enum TeamAssignmentTargetKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case project
    case stage
    case task
    case note
    public var id: String { rawValue }
}

public struct ProjectTeamAssignment: Codable, Identifiable, Equatable, Sendable {
    public var id: TeamEntityID
    public var projectID: Int64
    public var targetKind: TeamAssignmentTargetKind
    public var targetID: Int64
    public var memberID: TeamEntityID
    public var responsibility: TeamResponsibilityKind
    public var metadata: VersionedRecordMetadata
    public init(id:TeamEntityID = TeamEntityID(),projectID:Int64,
                targetKind:TeamAssignmentTargetKind,targetID:Int64,
                memberID:TeamEntityID,responsibility:TeamResponsibilityKind,
                metadata:VersionedRecordMetadata = VersionedRecordMetadata()) {
        self.id = id
        self.projectID = projectID
        self.targetKind = targetKind
        self.targetID = targetID
        self.memberID = memberID
        self.responsibility = responsibility
        self.metadata = metadata
    }
    public func validated() throws -> ProjectTeamAssignment {
        guard projectID > 0,targetID > 0 else {
            throw PlannerError.invalid("Назначение должно ссылаться на существующий объект проекта.")
        }
        let allowed:Bool
        switch (targetKind,responsibility) {
        case (.project,.projectOwner),(.stage,.stageOwner),(.task,.primaryAssignee),
             (.task,.collaborator),(.task,.watcher),(.note,.noteOwner),
             (.note,.meetingParticipant):
            allowed = true
        default:
            allowed = false
        }
        guard allowed,targetKind != .project || targetID == projectID else {
            throw PlannerError.invalid("Роль не соответствует объекту назначения.")
        }
        var value = self
        value.metadata = try metadata.validated()
        return value
    }
    public var isActive: Bool { !metadata.isArchived }
}

public struct TeamDirectory: Codable, Equatable, Sendable {
    public var workspaces: [TeamWorkspace]
    public var members: [TeamMember]
    public var projectScopes: [ProjectTeamScope]
    public var memberships: [ProjectMembership]
    public var assignments: [ProjectTeamAssignment]
    public init(workspaces:[TeamWorkspace] = [],members:[TeamMember] = [],
                projectScopes:[ProjectTeamScope] = [],memberships:[ProjectMembership] = [],
                assignments:[ProjectTeamAssignment] = []) {
        self.workspaces = workspaces
        self.members = members
        self.projectScopes = projectScopes
        self.memberships = memberships
        self.assignments = assignments
    }
}

/// The complete result of an editor save which changes both project content
/// and its typed team links. Both snapshots are produced by the same SQLite
/// transaction, so the application can publish them without an intermediate
/// half-saved state.
public struct ProjectTeamEditorMutation: Equatable, Sendable {
    public var planning: ProjectPlanning
    public var teamDirectory: TeamDirectory
    public init(planning:ProjectPlanning,teamDirectory:TeamDirectory) {
        self.planning = planning
        self.teamDirectory = teamDirectory
    }
}

public struct TeamMemberImpact: Codable, Equatable, Sendable {
    public var memberID: TeamEntityID
    public var activeProjectIDs: [Int64]
    public var projectOwnerCount: Int
    public var stageOwnerCount: Int
    public var primaryAssigneeCount: Int
    public var collaboratorCount: Int
    public var watcherCount: Int
    public var noteOwnerCount: Int
    public var meetingParticipantCount: Int
    public init(memberID:TeamEntityID,activeProjectIDs:[Int64] = [],projectOwnerCount:Int = 0,
                stageOwnerCount:Int = 0,primaryAssigneeCount:Int = 0,
                collaboratorCount:Int = 0,watcherCount:Int = 0,noteOwnerCount:Int = 0,
                meetingParticipantCount:Int = 0) {
        self.memberID = memberID
        self.activeProjectIDs = activeProjectIDs.sorted()
        self.projectOwnerCount = projectOwnerCount
        self.stageOwnerCount = stageOwnerCount
        self.primaryAssigneeCount = primaryAssigneeCount
        self.collaboratorCount = collaboratorCount
        self.watcherCount = watcherCount
        self.noteOwnerCount = noteOwnerCount
        self.meetingParticipantCount = meetingParticipantCount
    }
    public var activeAssignmentCount:Int {
        projectOwnerCount + stageOwnerCount + primaryAssigneeCount + collaboratorCount +
        watcherCount + noteOwnerCount + meetingParticipantCount
    }
}

/// Read-only impact shown before a soft merge. The source UUID remains in
/// archived history; only active work and memberships move to the survivor.
public struct TeamMemberMergePreview: Equatable, Sendable {
    public var sourceID: TeamEntityID
    public var survivorID: TeamEntityID
    public var activeProjectCount: Int
    public var activeMembershipCount: Int
    public var activeAssignmentCount: Int
    public var ownerTransferCount: Int
    public init(sourceID:TeamEntityID,survivorID:TeamEntityID,
                activeProjectCount:Int,activeMembershipCount:Int,
                activeAssignmentCount:Int,ownerTransferCount:Int) {
        self.sourceID = sourceID
        self.survivorID = survivorID
        self.activeProjectCount = activeProjectCount
        self.activeMembershipCount = activeMembershipCount
        self.activeAssignmentCount = activeAssignmentCount
        self.ownerTransferCount = ownerTransferCount
    }
}

public struct TeamMemberMergeResult: Equatable, Sendable {
    public var preview: TeamMemberMergePreview
    public var directory: TeamDirectory
    public init(preview:TeamMemberMergePreview,directory:TeamDirectory) {
        self.preview = preview
        self.directory = directory
    }
}

/// The optional scalar makes multiple primary assignees unrepresentable.
/// Watching is an orthogonal subscription and may coexist with a work role.
public struct TaskTeamAssignment: Codable, Equatable, Sendable {
    public var primaryAssigneeID: TeamEntityID?
    public var collaboratorIDs: [TeamEntityID]
    public var watcherIDs: [TeamEntityID]
    public init(primaryAssigneeID:TeamEntityID? = nil,collaboratorIDs:[TeamEntityID] = [],
                watcherIDs:[TeamEntityID] = []) {
        self.primaryAssigneeID = primaryAssigneeID
        self.collaboratorIDs = collaboratorIDs
        self.watcherIDs = watcherIDs
    }
    public func validated() throws -> TaskTeamAssignment {
        func canonical(_ values:[TeamEntityID],name:String) throws -> [TeamEntityID] {
            guard Set(values).count == values.count else {
                throw PlannerError.invalid("Список \(name) не должен содержать повторов.")
            }
            return values.sorted()
        }
        var value = self
        value.collaboratorIDs = try canonical(collaboratorIDs,name:"соисполнителей")
        value.watcherIDs = try canonical(watcherIDs,name:"наблюдателей")
        let collaborators = Set(value.collaboratorIDs)
        guard primaryAssigneeID.map({ !collaborators.contains($0) }) ?? true else {
            throw PlannerError.invalid(
                "Основной исполнитель не должен повторяться среди соисполнителей."
            )
        }
        return value
    }
}

public enum TeamRemovalDecision: String, Codable, Equatable, Sendable {
    case hardDelete
    case archive
}

/// Referenced records are archived so history and future sync identities stay
/// intact. Only records which have never participated in persisted work may be
/// physically removed.
public enum TeamRecordLifecyclePolicy {
    public static func removalDecision(hasPersistedReferences:Bool) -> TeamRemovalDecision {
        hasPersistedReferences ? .archive : .hardDelete
    }
    public static let restorePreservesIdentity = true
}

/// Capabilities of the first team architecture release. This is an executable
/// product boundary, not a claim that a local SQLite file is multi-user.
public enum TeamCollaborationScope {
    public static let isLocalFirst = true
    public static let supportsOfflineWrites = true
    public static let supportsSimultaneousRemoteEditing = false
    public static let requiresStableIdentifiersForNewEntities = true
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
public enum TaskExecutionStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case inProgress
    case testing
    case blocked
    case completed
    case archived
    public var id: String { rawValue }
}

/// The three axes are intentionally orthogonal. Execution is the concise
/// user-facing state, workflow is the detailed team process, and sprint
/// membership only groups work in time; assigning a sprint never completes or
/// moves a task through the workflow.
public struct TaskPlanningDimensions: Codable, Equatable, Sendable {
    public var executionStatus: TaskExecutionStatus
    public var workflowState: ProjectWorkflowState
    public var sprintID: TeamEntityID?
    public init(executionStatus:TaskExecutionStatus,workflowState:ProjectWorkflowState,
                sprintID:TeamEntityID? = nil) {
        self.executionStatus = executionStatus
        self.workflowState = workflowState
        self.sprintID = sprintID
    }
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
    public var team_directory: TeamDirectory
    public init(projects: [PlannerProject], project_materials: [ProjectMaterial],
                project_planning: [ProjectPlanning], tasks: [PlannerTask],
                messages: [ChatMessage], day_plan: DayPlan?,
                team_directory:TeamDirectory = TeamDirectory()) {
        self.projects = projects
        self.project_materials = project_materials
        self.project_planning = project_planning
        self.tasks = tasks
        self.messages = messages
        self.day_plan = day_plan
        self.team_directory = team_directory
    }


    private enum CodingKeys:String,CodingKey {
        case projects,project_materials,project_planning,tasks,messages,day_plan,team_directory
    }
    public init(from decoder:Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        projects = try values.decode([PlannerProject].self,forKey:.projects)
        project_materials = try values.decode([ProjectMaterial].self,forKey:.project_materials)
        project_planning = try values.decode([ProjectPlanning].self,forKey:.project_planning)
        tasks = try values.decode([PlannerTask].self,forKey:.tasks)
        messages = try values.decode([ChatMessage].self,forKey:.messages)
        day_plan = try values.decodeIfPresent(DayPlan.self,forKey:.day_plan)
        team_directory = try values.decodeIfPresent(TeamDirectory.self,forKey:.team_directory) ?? TeamDirectory()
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
    /// Canonical persisted instant used by SQLite, JSON and portable archives.
    /// A fixed UTC representation is important because activity pagination uses
    /// the timestamp's lexical order before falling back to SQLite row order.
    public static func timestamp(_ date:Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT:0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from:date)
    }
    public static func now() -> String { timestamp(Date()) }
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
    /// Parses any supported ISO-8601 instant and returns the one persisted UTC
    /// spelling. Import paths may use this to normalize legacy input exactly
    /// once, while current-format validators can require `isCanonicalTimestamp`.
    public static func canonicalTimestamp(_ value:String) -> String? {
        timestampDate(value).map(timestamp)
    }
    public static func isCanonicalTimestamp(_ value:String) -> Bool {
        canonicalTimestamp(value) == value
    }
}
