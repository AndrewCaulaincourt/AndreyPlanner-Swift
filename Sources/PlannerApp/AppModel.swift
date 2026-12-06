import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin
#if canImport(PlannerCore)
import PlannerCore
#endif

private extension UTType {
    static let andreyPlannerProjectArchive = UTType(
        exportedAs:"local.andrey.planner.project-archive",conformingTo:.package
    )
}

enum PlannerPage:String,CaseIterable,Identifiable {
    case today, tasks, projects, assistant
    var id:String { rawValue }
    var title:String {
        switch self {
        case .today:return "Сегодня"
        case .tasks:return "Задачи"
        case .projects:return "Проекты"
        case .assistant:return "Помощник"
        }
    }
    var symbol:String {
        switch self {
        case .today:return "calendar"
        case .tasks:return "checklist"
        case .projects:return "folder"
        case .assistant:return "sparkles"
        }
    }
    var tint:Color {
        switch self {
        case .today:return .blue
        case .tasks:return .orange
        case .projects:return PlannerTheme.blue
        case .assistant:return .purple
        }
    }
}

enum ProjectRoute:Hashable,Sendable {
    case project(String)
    case task(Int64)
}

enum ProjectContentDestination:String,Equatable,Sendable {
    case overview
    case plan
    case notes
    case materials
    case discussions
}

struct ProjectContentRoute:Equatable,Sendable {
    let projectName:String
    let destination:ProjectContentDestination
    let entityID:Int64?
    let commentID:TeamEntityID?
    let taskID:Int64?

    init(projectName:String,destination:ProjectContentDestination,
         entityID:Int64? = nil,commentID:TeamEntityID? = nil,taskID:Int64? = nil) {
        self.projectName = projectName
        self.destination = destination
        self.entityID = entityID
        self.commentID = commentID
        self.taskID = taskID
    }
}

/// An immutable UI-facing projection of a project's discussion data. It is
/// deliberately separate from notes and assistant messages: comments have
/// their own identity, read state and lifecycle in PlannerCore.
struct ProjectDiscussionSnapshot:Equatable,Sendable {
    let projectID:Int64
    var comments:[ProjectComment]
    var state:ProjectDiscussionState

    init(projectID:Int64,comments:[ProjectComment],state:ProjectDiscussionState) {
        self.projectID = projectID
        self.comments = comments.sorted(by:Self.commentComesBefore)
        self.state = state
    }

    private static func commentComesBefore(_ lhs:ProjectComment,_ rhs:ProjectComment) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.storageValue < rhs.id.storageValue
    }
}

struct ProjectSummary:Identifiable,Equatable,Sendable {
    let name:String
    let activeCount:Int
    let completedCount:Int
    let archivedCount:Int
    let remainingMinutes:Int

    var id:String { name }
    var plannedCount:Int { activeCount + completedCount }
    var hasOnlyArchivedTasks:Bool { plannedCount == 0 && archivedCount > 0 }
    var progress:Double {
        guard plannedCount > 0 else { return 0 }
        return Double(completedCount) / Double(plannedCount)
    }
}

enum ProjectOverviewChangeKind:String,Equatable,Sendable {
    case project
    case stage
    case task
    case note
    case material
}

/// A truthful, actor-free description of the latest persisted change to one
/// project entity. The core keeps a separate authorization audit journal, but
/// that journal is not part of the overview snapshot yet. Until the overview
/// has an explicit audit-event projection, it reports only what entity
/// timestamps can prove instead of inventing an author or event description.
struct ProjectOverviewChange:Identifiable,Equatable,Sendable {
    let kind:ProjectOverviewChangeKind
    let sourceID:Int64
    let title:String
    let changedAt:Date

    var id:String { "\(kind.rawValue):\(sourceID)" }
}

/// One normalization rule is shared by overview aggregation and plan filters,
/// so an assignee keeps the same workload even when older data differs only by
/// case, surrounding whitespace or diacritics.
func canonicalProjectPersonName(_ value:String) -> String {
    let locale = Locale(identifier:"ru_RU")
    return value.trimmingCharacters(in:.whitespacesAndNewlines)
        .folding(options:[.caseInsensitive,.diacriticInsensitive],locale:locale)
        .lowercased(with:locale)
}

private enum ProjectOverviewWorkloadKey:Hashable {
    case member(TeamEntityID)
    case legacy(String)
    case unassigned
}

/// Remaining executable work grouped by the task-level assignee. A missing
/// assignee stays explicit so the overview can expose work that still needs an
/// owner instead of silently hiding it from a team summary.
struct ProjectOverviewWorkload:Identifiable,Equatable,Sendable {
    let memberID:TeamEntityID?
    let assignee:String?
    let taskCount:Int
    let remainingMinutes:Int

    init(memberID:TeamEntityID? = nil,assignee:String?,taskCount:Int,remainingMinutes:Int) {
        self.memberID = memberID
        self.assignee = assignee
        self.taskCount = taskCount
        self.remainingMinutes = remainingMinutes
    }

    var id:String {
        if let memberID { return "member:\(memberID.rawValue.uuidString)" }
        if let assignee { return "legacy:\(canonicalProjectPersonName(assignee))" }
        return "unassigned"
    }
}

/// Stable, typed task-list filtering. Names are deliberately not used as
/// identifiers: two people in one workspace may have the same display name.
enum TeamMemberFilterSelection:Hashable,Sendable {
    case all
    case unassigned
    case member(TeamEntityID)
}

/// An immutable projection of the data needed by the selected-project
/// overview. Construction is pure: the type only filters, orders and combines
/// the snapshot values passed to it.
struct ProjectOverviewState:Equatable,Sendable {
    let projectName:String
    let project:PlannerProject?
    let summary:ProjectSummary
    let stages:[ProjectStage]
    let notes:[ProjectNote]
    let materials:[ProjectMaterial]
    let responsibleNames:[String]
    let workloads:[ProjectOverviewWorkload]
    let recentChanges:[ProjectOverviewChange]
    let actionableTasks:[PlannerTask]
    let readyTasks:[PlannerTask]

    var nextSteps:[PlannerTask] { Array(readyTasks.prefix(4)) }
    var recentNotes:[ProjectNote] { Self.recentlyChanged(notes) }
    var recentMaterials:[ProjectMaterial] { Self.recentlyChanged(materials) }

    init(projectName:String,project:PlannerProject?,summary:ProjectSummary,
         stages:[ProjectStage],notes:[ProjectNote],materials:[ProjectMaterial],
         tasks:[PlannerTask],taskPlanning:[TaskPlanning],
         actionableTasks:[PlannerTask],readyTasks:[PlannerTask],
         teamDirectory:TeamDirectory = TeamDirectory()) {
        self.projectName = projectName
        self.project = project
        self.summary = summary

        let projectID = project?.id
        let matchingStages = stages.filter { projectID == nil || $0.project_id == projectID }
        self.stages = matchingStages.sorted { ($0.position,$0.id) < ($1.position,$1.id) }

        let matchingNotes = notes.filter {
            (projectID == nil || $0.project_id == projectID) && $0.status != .archived
        }
        self.notes = matchingNotes.sorted { lhs,rhs in
            if lhs.is_pinned != rhs.is_pinned { return lhs.is_pinned && !rhs.is_pinned }
            return (lhs.position,lhs.id) < (rhs.position,rhs.id)
        }
        self.materials = materials.filter { projectID == nil || $0.project_id == projectID }
            .sorted { ($0.position,$0.id) < ($1.position,$1.id) }

        let matchingTasks = tasks.filter { $0.project == projectName }
        let currentTaskIDs = Set(matchingTasks.filter { $0.status != "archived" }.map(\.id))
        let projectTaskPlanning = taskPlanning.filter {
            projectID == nil || $0.project_id == projectID
        }
        let matchingPlanning = projectTaskPlanning.filter { currentTaskIDs.contains($0.task_id) }
            .sorted { $0.task_id < $1.task_id }
        responsibleNames = Self.responsibleNames(
            projectOwner:project?.owner ?? "",
            stages:self.stages,
            taskPlanning:matchingPlanning,
            notes:self.notes,
            projectID:projectID,
            teamDirectory:teamDirectory
        )

        self.actionableTasks = Self.orderedTasks(actionableTasks.filter {
            $0.project == projectName && $0.status == "todo"
        })
        workloads = Self.workloads(
            tasks:self.actionableTasks,taskPlanning:matchingPlanning,
            projectID:projectID,teamDirectory:teamDirectory
        )
        let actionableIDs = Set(self.actionableTasks.map(\.id))
        self.readyTasks = Self.orderedTasks(readyTasks.filter {
            $0.project == projectName && $0.status == "todo" && actionableIDs.contains($0.id)
        })
        recentChanges = Self.recentChanges(
            project:project,
            stages:self.stages,
            tasks:matchingTasks,
            taskPlanning:projectTaskPlanning,
            notes:self.notes,
            materials:self.materials
        )
    }

    private static func responsibleNames(projectOwner:String,stages:[ProjectStage],
                                         taskPlanning:[TaskPlanning],notes:[ProjectNote],
                                         projectID:Int64?,teamDirectory:TeamDirectory) -> [String] {
        var result:[String] = []
        var canonical:Set<String> = []
        let members = Dictionary(uniqueKeysWithValues:teamDirectory.members.map { ($0.id,$0) })
        let allAssignments = teamDirectory.assignments.filter {
            projectID == nil || $0.projectID == projectID
        }
        func displayName(_ memberID:TeamEntityID) -> String? {
            guard let member = members[memberID] else { return nil }
            return member.isActive ? member.displayName : "\(member.displayName) (неактивен)"
        }
        func assignments(_ targetKind:TeamAssignmentTargetKind,_ targetID:Int64,
                         _ responsibilities:Set<TeamResponsibilityKind>) -> [ProjectTeamAssignment] {
            allAssignments.filter {
                $0.isActive && $0.targetKind == targetKind && $0.targetID == targetID &&
                responsibilities.contains($0.responsibility)
            }.sorted { $0.id < $1.id }
        }
        func hasTypedHistory(_ targetKind:TeamAssignmentTargetKind,_ targetID:Int64,
                             _ responsibilities:Set<TeamResponsibilityKind>) -> Bool {
            allAssignments.contains {
                $0.targetKind == targetKind && $0.targetID == targetID &&
                responsibilities.contains($0.responsibility)
            }
        }

        var candidates:[String] = []
        if let projectID {
            let typed = assignments(.project,projectID,[.projectOwner])
            candidates += hasTypedHistory(.project,projectID,[.projectOwner]) ?
                typed.compactMap { displayName($0.memberID) } : [projectOwner]
        } else {
            candidates.append(projectOwner)
        }
        for stage in stages {
            let typed = assignments(.stage,stage.id,[.stageOwner])
            candidates += hasTypedHistory(.stage,stage.id,[.stageOwner]) ?
                typed.compactMap { displayName($0.memberID) } : [stage.owner]
        }
        for planning in taskPlanning {
            let allTyped = assignments(
                .task,planning.task_id,[.primaryAssignee,.collaborator,.watcher]
            )
            let hasTyped = hasTypedHistory(
                .task,planning.task_id,[.primaryAssignee,.collaborator,.watcher]
            )
            candidates += hasTyped ? allTyped.filter {
                $0.responsibility == .primaryAssignee || $0.responsibility == .collaborator
            }.compactMap { displayName($0.memberID) } : [planning.assignee]
        }
        for note in notes {
            let allTyped = assignments(.note,note.id,[.noteOwner,.meetingParticipant])
            let hasTyped = hasTypedHistory(.note,note.id,[.noteOwner,.meetingParticipant])
            candidates += hasTyped ? allTyped.filter {
                $0.responsibility == .noteOwner
            }.compactMap { displayName($0.memberID) } : [note.owner]
        }
        for candidate in candidates {
            let display = candidate.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            let key = canonicalProjectPersonName(display)
            guard canonical.insert(key).inserted else { continue }
            result.append(display)
        }
        return result
    }

    private static func workloads(tasks:[PlannerTask],taskPlanning:[TaskPlanning],
                                  projectID:Int64?,teamDirectory:TeamDirectory)
        -> [ProjectOverviewWorkload] {
        var planningByTask:[Int64:TaskPlanning] = [:]
        for planning in taskPlanning { planningByTask[planning.task_id] = planning }
        let members = Dictionary(uniqueKeysWithValues:teamDirectory.members.map { ($0.id,$0) })
        let allTaskAssignments = teamDirectory.assignments.filter {
            $0.targetKind == .task &&
            (projectID == nil || $0.projectID == projectID) &&
            [.primaryAssignee,.collaborator,.watcher].contains($0.responsibility)
        }
        let assignmentsByTask = Dictionary(grouping:allTaskAssignments.filter(\.isActive),by:\.targetID)
        let typedTaskIDs = Set(allTaskAssignments.map(\.targetID))
        var grouped:[ProjectOverviewWorkloadKey:(
            memberID:TeamEntityID?,assignee:String?,taskCount:Int,remainingMinutes:Int
        )] = [:]
        for task in tasks {
            let typed = assignmentsByTask[task.id,default:[]]
            let primaryID = typed.first(where:{ $0.responsibility == .primaryAssignee })?.memberID
            let member = primaryID.flatMap { members[$0] }
            let legacy = planningByTask[task.id]?.assignee
                .trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            let memberID:TeamEntityID?
            let assignee:String?
            let key:ProjectOverviewWorkloadKey
            if typedTaskIDs.contains(task.id) {
                memberID = primaryID
                assignee = member.map {
                    $0.isActive ? $0.displayName : "\($0.displayName) (неактивен)"
                }
                key = primaryID.map(ProjectOverviewWorkloadKey.member) ?? .unassigned
            } else if !legacy.isEmpty {
                memberID = nil
                assignee = legacy
                key = .legacy(canonicalProjectPersonName(legacy))
            } else {
                memberID = nil
                assignee = nil
                key = .unassigned
            }
            let current = grouped[key] ?? (memberID,assignee,0,0)
            grouped[key] = (
                current.memberID,current.assignee,current.taskCount+1,
                current.remainingMinutes+task.minutes
            )
        }
        return grouped.values.map {
            ProjectOverviewWorkload(
                memberID:$0.memberID,assignee:$0.assignee,
                taskCount:$0.taskCount,remainingMinutes:$0.remainingMinutes
            )
        }.sorted { lhs,rhs in
            if (lhs.assignee == nil) != (rhs.assignee == nil) { return lhs.assignee != nil }
            if lhs.remainingMinutes != rhs.remainingMinutes {
                return lhs.remainingMinutes > rhs.remainingMinutes
            }
            if lhs.taskCount != rhs.taskCount { return lhs.taskCount > rhs.taskCount }
            return (lhs.assignee ?? "").localizedStandardCompare(rhs.assignee ?? "") == .orderedAscending
        }
    }

    private static func recentChanges(project:PlannerProject?,stages:[ProjectStage],
                                      tasks:[PlannerTask],taskPlanning:[TaskPlanning],
                                      notes:[ProjectNote],materials:[ProjectMaterial]) -> [ProjectOverviewChange] {
        var result:[ProjectOverviewChange] = []
        if let project,let changedAt = latestTimestamp(project.created_at,project.updated_at) {
            result.append(ProjectOverviewChange(
                kind:.project,sourceID:project.id,title:project.name,changedAt:changedAt
            ))
        }
        result += stages.compactMap { stage in
            guard let changedAt = latestTimestamp(stage.created_at,stage.updated_at) else { return nil }
            return ProjectOverviewChange(kind:.stage,sourceID:stage.id,title:stage.name,changedAt:changedAt)
        }
        let planningByTask = Dictionary(grouping:taskPlanning,by:\.task_id)
        result += tasks.compactMap { task in
            let taskPlanningTimestamps = planningByTask[task.id,default:[]].flatMap {
                [$0.created_at,$0.updated_at]
            }
            guard let changedAt = latestTimestamp(
                [task.created_at,task.updated_at,task.completed_at ?? ""] + taskPlanningTimestamps
            ) else { return nil }
            return ProjectOverviewChange(kind:.task,sourceID:task.id,title:task.title,changedAt:changedAt)
        }
        result += notes.compactMap { note in
            guard let changedAt = latestTimestamp(note.created_at,note.updated_at) else { return nil }
            return ProjectOverviewChange(kind:.note,sourceID:note.id,title:note.title,changedAt:changedAt)
        }
        result += materials.compactMap { material in
            guard let changedAt = latestTimestamp(material.created_at,material.updated_at) else { return nil }
            return ProjectOverviewChange(
                kind:.material,sourceID:material.id,title:material.display_name,changedAt:changedAt
            )
        }
        return result.sorted { lhs,rhs in
            if lhs.changedAt != rhs.changedAt { return lhs.changedAt > rhs.changedAt }
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            return lhs.sourceID < rhs.sourceID
        }
    }

    private static func latestTimestamp(_ values:String...) -> Date? {
        latestTimestamp(values)
    }

    private static func latestTimestamp(_ values:[String]) -> Date? {
        values.compactMap(PlannerClock.timestampDate).max()
    }

    private static func recentlyChanged(_ notes:[ProjectNote]) -> [ProjectNote] {
        notes.sorted { lhs,rhs in
            recencyOrder(
                lhsDate:latestTimestamp(lhs.created_at,lhs.updated_at),lhsPosition:lhs.position,lhsID:lhs.id,
                rhsDate:latestTimestamp(rhs.created_at,rhs.updated_at),rhsPosition:rhs.position,rhsID:rhs.id
            )
        }
    }

    private static func recentlyChanged(_ materials:[ProjectMaterial]) -> [ProjectMaterial] {
        materials.sorted { lhs,rhs in
            recencyOrder(
                lhsDate:latestTimestamp(lhs.created_at,lhs.updated_at),lhsPosition:lhs.position,lhsID:lhs.id,
                rhsDate:latestTimestamp(rhs.created_at,rhs.updated_at),rhsPosition:rhs.position,rhsID:rhs.id
            )
        }
    }

    private static func recencyOrder(lhsDate:Date?,lhsPosition:Int64,lhsID:Int64,
                                    rhsDate:Date?,rhsPosition:Int64,rhsID:Int64) -> Bool {
        switch (lhsDate,rhsDate) {
        case let (left?,right?) where left != right:return left > right
        case (_?,nil):return true
        case (nil,_?):return false
        default:break
        }
        return (lhsPosition,lhsID) < (rhsPosition,rhsID)
    }

    private static func orderedTasks(_ tasks:[PlannerTask]) -> [PlannerTask] {
        tasks.sorted { lhs,rhs in
            let leftDate = canonicalDay(lhs.due_date)
            let rightDate = canonicalDay(rhs.due_date)
            switch (leftDate,rightDate) {
            case let (left?,right?) where left != right:return left < right
            case (_?,nil):return true
            case (nil,_?):return false
            default:break
            }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.id != rhs.id { return lhs.id < rhs.id }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private static func canonicalDay(_ value:String) -> Date? {
        guard !value.isEmpty,(try? Validation.day(value)) != nil else { return nil }
        return PlannerClock.date(value)
    }
}

enum ProjectTaskIntervalKind:Equatable,Sendable {
    case unscheduled
    case deadline
    case milestone
    case range
    case invalid
}

/// A presentation-safe interpretation of the planning dates. The persisted
/// finish is the task's existing due date; only the optional start belongs to
/// project-planning metadata.
struct ProjectTaskInterval:Equatable,Sendable {
    let taskID:Int64
    let startDate:String
    let dueDate:String
    let scheduleMode:ProjectScheduleMode
    let kind:ProjectTaskIntervalKind

    init(taskID:Int64,startDate:String,dueDate:String,
         scheduleMode:ProjectScheduleMode = .automatic) {
        self.taskID = taskID
        self.startDate = startDate
        self.dueDate = dueDate
        self.scheduleMode = scheduleMode
        let start = projectPlanningDate(startDate)
        let due = projectPlanningDate(dueDate)
        if startDate.isEmpty && dueDate.isEmpty {
            kind = .unscheduled
        } else if startDate.isEmpty, due != nil {
            kind = scheduleMode == .milestone ? .milestone : .deadline
        } else if scheduleMode == .milestone {
            kind = .invalid
        } else if let start,let due,start <= due {
            kind = .range
        } else {
            kind = .invalid
        }
    }

    var isDraggable:Bool { kind == .deadline || kind == .milestone || kind == .range }

    /// Returns canonical shifted dates, or nil if the current interval is not
    /// schedulable or the shift would leave Foundation's supported day range.
    func shifted(byDays days:Int) -> (startDate:String,dueDate:String)? {
        guard isDraggable,let due = projectPlanningDate(dueDate),
              let shiftedDue = projectPlanningCalendar.date(byAdding:.day,value:days,to:due) else { return nil }
        let dueValue = projectPlanningDay(shiftedDue)
        guard projectPlanningDate(dueValue) == shiftedDue else { return nil }
        if kind == .deadline || kind == .milestone { return ("",dueValue) }
        guard let start = projectPlanningDate(startDate),
              let shiftedStart = projectPlanningCalendar.date(byAdding:.day,value:days,to:start) else { return nil }
        let startValue = projectPlanningDay(shiftedStart)
        guard projectPlanningDate(startValue) == shiftedStart,shiftedStart <= shiftedDue else { return nil }
        return (startValue,dueValue)
    }
}

enum ProjectTaskBlockedState:Equatable,Sendable {
    case unblocked
    case manual(reason:String)
    case dependencies(predecessorIDs:[Int64])
    case manualAndDependencies(reason:String,predecessorIDs:[Int64])

    var isBlocked:Bool { self != .unblocked }
    var manualReason:String {
        switch self {
        case .manual(let reason),.manualAndDependencies(let reason,_):return reason
        case .unblocked,.dependencies:return ""
        }
    }
    var predecessorIDs:[Int64] {
        switch self {
        case .dependencies(let ids),.manualAndDependencies(_,let ids):return ids
        case .unblocked,.manual:return []
        }
    }
}

private var projectPlanningCalendar:Calendar {
    var calendar = Calendar(identifier:.gregorian)
    calendar.locale = Locale(identifier:"en_US_POSIX")
    calendar.timeZone = TimeZone(secondsFromGMT:0)!
    return calendar
}

private func projectPlanningDate(_ value:String) -> Date? {
    guard !value.isEmpty,(try? Validation.day(value)) == value else { return nil }
    let parts = value.split(separator:"-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return projectPlanningCalendar.date(from:DateComponents(
        timeZone:projectPlanningCalendar.timeZone,
        year:parts[0],month:parts[1],day:parts[2],hour:12
    ))
}

private func projectPlanningDay(_ date:Date) -> String {
    let formatter = DateFormatter()
    formatter.calendar = projectPlanningCalendar
    formatter.locale = Locale(identifier:"en_US_POSIX")
    formatter.timeZone = projectPlanningCalendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from:date)
}

/// Adding `predecessor -> task` is invalid when task already reaches the
/// predecessor through one or more successor edges.
func projectDependencyWouldCreateCycle(taskID:Int64,predecessorID:Int64,
                                       dependencies:[TaskDependency]) -> Bool {
    guard taskID != predecessorID else { return true }
    var successors:[Int64:[Int64]] = [:]
    for dependency in dependencies {
        successors[dependency.predecessor_task_id,default:[]].append(dependency.task_id)
    }
    var visited:Set<Int64> = []
    var stack = [taskID]
    while let current = stack.popLast() {
        guard visited.insert(current).inserted else { continue }
        if current == predecessorID { return true }
        stack.append(contentsOf:successors[current] ?? [])
    }
    return false
}

enum ProjectMaterialAvailability:Equatable,Sendable {
    case checking
    case available
    case missing
    case permissionDenied
    case invalidBookmark
}

enum ProjectMaterialFileError:Error,LocalizedError,Equatable,Sendable {
    case notFileURL
    case symbolicLink
    case notRegularFile
    case missing
    case permissionDenied
    case cannotCreateBookmark
    case cannotOpen

    var errorDescription:String? {
        switch self {
        case .notFileURL:return "Можно добавить только файл с этого Mac."
        case .symbolicLink:return "Символическую ссылку добавить нельзя. Выбери исходный файл."
        case .notRegularFile:return "Можно добавить только обычный файл, а не папку или специальный объект."
        case .missing:return "Файл больше не находится в сохранённом месте. Выбери его заново."
        case .permissionDenied:return "Нет доступа к файлу. Проверь права или выбери его заново."
        case .cannotCreateBookmark:return "Не удалось сохранить безопасную ссылку на файл."
        case .cannotOpen:return "Не удалось открыть файл в подходящем приложении."
        }
    }
}

struct ProjectMaterialFileResolution:Sendable {
    let availability:ProjectMaterialAvailability
    let url:URL?
    let refreshedInput:ProjectMaterialInput?

    static func unavailable(_ availability:ProjectMaterialAvailability) -> ProjectMaterialFileResolution {
        ProjectMaterialFileResolution(availability:availability,url:nil,refreshedInput:nil)
    }
}

/// Keeps AppKit and security-scoped URL work outside the persistence layer and
/// makes file-system outcomes deterministic in AppModel tests.
struct ProjectMaterialFileClient:@unchecked Sendable {
    typealias Prepare = @Sendable (URL) throws -> ProjectMaterialInput
    typealias Resolve = @Sendable (ProjectMaterial) -> ProjectMaterialFileResolution
    typealias Action = @MainActor @Sendable (URL) throws -> Void

    let prepare:Prepare
    let resolve:Resolve
    let open:Action
    let reveal:Action

    static let live = ProjectMaterialFileClient(
        prepare:{ try LiveProjectMaterialFiles.prepare($0) },
        resolve:{ LiveProjectMaterialFiles.resolve($0) },
        open:{ try LiveProjectMaterialFiles.open($0) },
        reveal:{ try LiveProjectMaterialFiles.reveal($0) }
    )
}

private enum LiveProjectMaterialFiles {
    private struct FileFacts:Equatable {
        let url:URL
        let displayName:String
        let contentType:String
        let byteSize:Int64
        let identity:String
    }

    private static func fileError(_ code:Int32) -> ProjectMaterialFileError {
        if code == ENOENT || code == ENOTDIR { return .missing }
        if code == EACCES || code == EPERM { return .permissionDenied }
        return .notRegularFile
    }

    private static func facts(for sourceURL:URL) throws -> FileFacts {
        guard sourceURL.isFileURL else { throw ProjectMaterialFileError.notFileURL }
        let url = sourceURL.standardizedFileURL
        var information = stat()
        var result:Int32 = -1
        var callError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { callError = EINVAL; return }
            result = Darwin.lstat(path,&information)
            if result != 0 { callError = errno }
        }
        guard result == 0 else { throw fileError(callError) }
        let kind = mode_t(information.st_mode) & mode_t(S_IFMT)
        guard kind != mode_t(S_IFLNK) else { throw ProjectMaterialFileError.symbolicLink }
        guard kind == mode_t(S_IFREG) else { throw ProjectMaterialFileError.notRegularFile }
        guard FileManager.default.isReadableFile(atPath:url.path) else {
            throw ProjectMaterialFileError.permissionDenied
        }
        let values = try? url.resourceValues(forKeys:[.contentTypeKey])
        let contentType = values?.contentType?.identifier ??
            UTType(filenameExtension:url.pathExtension)?.identifier ?? ""
        let birth = information.st_birthtimespec
        let identity = "\(UInt64(information.st_dev)):\(UInt64(information.st_ino)):\(birth.tv_sec):\(birth.tv_nsec)"
        return FileFacts(
            url:url,
            displayName:url.lastPathComponent,
            contentType:contentType,
            byteSize:max(0,Int64(information.st_size)),
            identity:identity
        )
    }

    private static func withSecurityScope<T>(_ url:URL,_ body:() throws -> T) rethrows -> T {
        let accessStarted = url.startAccessingSecurityScopedResource()
        defer { if accessStarted { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    private static func bookmark(for url:URL) throws -> Data {
        do {
            return try url.bookmarkData(
                options:[.withSecurityScope,.securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys:nil,
                relativeTo:nil
            )
        } catch {
            // Unsigned, non-sandbox development builds may not have a running
            // ScopedBookmarksAgent. A regular opaque bookmark is still able to
            // follow local moves; signed sandbox builds take the branch above.
            do {
                return try url.bookmarkData(options:.minimalBookmark,
                                            includingResourceValuesForKeys:nil,relativeTo:nil)
            } catch {
                throw ProjectMaterialFileError.cannotCreateBookmark
            }
        }
    }

    static func prepare(_ sourceURL:URL) throws -> ProjectMaterialInput {
        try withSecurityScope(sourceURL) {
            let before = try facts(for:sourceURL)
            let bookmark = try bookmark(for:before.url)
            // Refuse a replacement race between lstat and bookmark creation.
            let after = try facts(for:before.url)
            guard before.identity == after.identity else { throw ProjectMaterialFileError.missing }
            return try ProjectMaterialInput(
                display_name:after.displayName,
                content_type:after.contentType,
                byte_size:after.byteSize,
                bookmark_data:bookmark,
                last_known_path:after.url.path,
                file_identity:after.identity
            ).validated()
        }
    }

    private static func preparedResolution(_ url:URL,material:ProjectMaterial,
                                           forceRefresh:Bool) -> ProjectMaterialFileResolution {
        do {
            let input = try prepare(url)
            guard input.file_identity == material.file_identity else {
                return .unavailable(.missing)
            }
            let metadataChanged = input.display_name != material.display_name ||
                input.content_type != material.content_type || input.byte_size != material.byte_size ||
                input.last_known_path != material.last_known_path
            return ProjectMaterialFileResolution(
                availability:.available,
                // Preserve the URL returned by bookmark resolution: recreating
                // one from its path would discard its security-scope capability.
                url:url,
                refreshedInput:forceRefresh || metadataChanged ? input : nil
            )
        } catch ProjectMaterialFileError.permissionDenied {
            return .unavailable(.permissionDenied)
        } catch {
            return .unavailable(.missing)
        }
    }

    private static func bookmarkFailureAvailability(_ error:Error) -> ProjectMaterialAvailability {
        let cocoa = error as NSError
        if cocoa.domain == NSCocoaErrorDomain {
            if cocoa.code == CocoaError.Code.fileReadNoPermission.rawValue { return .permissionDenied }
            if cocoa.code == CocoaError.Code.fileNoSuchFile.rawValue ||
                cocoa.code == CocoaError.Code.fileReadNoSuchFile.rawValue { return .missing }
        }
        if cocoa.domain == NSPOSIXErrorDomain,
           cocoa.code == Int(EACCES) || cocoa.code == Int(EPERM) { return .permissionDenied }
        return .invalidBookmark
    }

    private static func resolveBookmark(_ data:Data,options:URL.BookmarkResolutionOptions,
                                        stale:inout Bool) throws -> URL {
        try URL(resolvingBookmarkData:data,options:options,relativeTo:nil,bookmarkDataIsStale:&stale)
    }

    static func resolve(_ material:ProjectMaterial) -> ProjectMaterialFileResolution {
        var bookmarkIsStale = false
        var bookmarkFailure:ProjectMaterialAvailability = .invalidBookmark
        do {
            let url:URL
            do {
                url = try resolveBookmark(material.bookmark_data,
                                          options:[.withSecurityScope,.withoutUI],stale:&bookmarkIsStale)
            } catch {
                bookmarkIsStale = false
                url = try resolveBookmark(material.bookmark_data,options:.withoutUI,stale:&bookmarkIsStale)
            }
            let resolved = preparedResolution(url,material:material,forceRefresh:bookmarkIsStale)
            if resolved.availability == .available || resolved.availability == .permissionDenied {
                return resolved
            }
            bookmarkFailure = resolved.availability
        } catch {
            bookmarkFailure = bookmarkFailureAvailability(error)
            if bookmarkFailure == .permissionDenied { return .unavailable(.permissionDenied) }
        }

        // A path alone is not proof of identity: another document may have been
        // created at the old location. `preparedResolution` compares the saved
        // device/inode/birth-time identity before returning a usable URL.
        let fallback = preparedResolution(
            URL(fileURLWithPath:material.last_known_path),material:material,forceRefresh:true
        )
        if fallback.availability == .available || fallback.availability == .permissionDenied {
            return fallback
        }
        return .unavailable(bookmarkFailure == .invalidBookmark ? .invalidBookmark : .missing)
    }

    @MainActor static func open(_ url:URL) throws {
        try withSecurityScope(url) {
            guard NSWorkspace.shared.open(url) else { throw ProjectMaterialFileError.cannotOpen }
        }
    }

    @MainActor static func reveal(_ url:URL) throws {
        try withSecurityScope(url) {
            guard FileManager.default.fileExists(atPath:url.path) else {
                throw ProjectMaterialFileError.missing
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
private func projectNameComesBefore(_ lhs:String,_ rhs:String) -> Bool {
    let comparison = lhs.localizedStandardCompare(rhs)
    return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
}
struct TaskEditorItem:Identifiable {
    let id = UUID()
    var taskID:Int64? = nil
    var draftID:Int64? = nil
    var parentTaskID:Int64? = nil
    var input = TaskInput()
    var executionStatus:TaskExecutionStatus = .inProgress
    var workflowState:ProjectWorkflowState = .automatic
    var manualBlockReason:String = ""
    var unfinishedPredecessorTitles:[String] = []
    var activeSubtaskCount:Int = 0
    var parentArchived = false
    var title:String {
        if draftID != nil { return "Проверить черновик" }
        if taskID != nil { return parentTaskID == nil ? "Изменить задачу" : "Изменить подзадачу" }
        return parentTaskID == nil ? "Новая задача" : "Новая подзадача"
    }
}
extension TaskExecutionStatus {
    var title:String {
        switch self {
        case .inProgress:return "Выполняется"
        case .testing:return "Тест"
        case .blocked:return "Заблокировано"
        case .completed:return "Выполнено"
        case .archived:return "Архивировано"
        }
    }
    var symbol:String {
        switch self {
        case .inProgress:return "circle.dotted"
        case .testing:return "checkmark.seal"
        case .blocked:return "lock.fill"
        case .completed:return "checkmark.circle.fill"
        case .archived:return "archivebox.fill"
        }
    }
}

/// A single immutable projection for the task-list render pass. Keeping the
/// derived status, subtask progress and search match together prevents every
/// row from rebuilding the same task/planning indexes independently.
struct TaskListRowPresentation:Identifiable,Equatable {
    var task:PlannerTask
    var executionStatus:TaskExecutionStatus
    var subtaskProgress:TaskProgress
    var matchingSubtask:PlannerTask?
    var id:Int64 { task.id }
}

struct TaskListPresentation:Equatable {
    var rows:[TaskListRowPresentation]
    var statusCounts:[TaskExecutionStatus:Int]
    var statusByTaskID:[Int64:TaskExecutionStatus]
}
struct AppAlert:Identifiable { let id = UUID(); var message:String }

enum AppRecoveryKind:String,Equatable,Sendable {
    case sqliteRestore
    case jsonImport

    var title:String {
        switch self {
        case .sqliteRestore:return "Восстановление базы"
        case .jsonImport:return "Импорт JSON"
        }
    }
    var actionTitle:String {
        switch self {
        case .sqliteRestore:return "Восстановить данные"
        case .jsonImport:return "Заменить данные"
        }
    }
}

enum AppRecoveryActivity:Equatable,Sendable {
    case idle
    case automaticBackup
    case inspecting(AppRecoveryKind)
    case applying(AppRecoveryKind)

    var isBusy:Bool { self != .idle }
    var blocksDataAccess:Bool {
        if case .applying = self { return true }
        return false
    }
}

struct AppRecoveryPreview:Identifiable,Equatable,Sendable {
    let id:UUID
    let kind:AppRecoveryKind
    let sourceName:String
    let summary:DatabaseSummary
    let versionText:String
    let warnings:[String]

    init(id:UUID = UUID(),kind:AppRecoveryKind,sourceName:String,summary:DatabaseSummary,
         versionText:String,warnings:[String]) {
        self.id = id
        self.kind = kind
        self.sourceName = sourceName
        self.summary = summary
        self.versionText = versionText
        self.warnings = warnings
    }
}

struct AppRecoveryReport:Identifiable,Equatable,Sendable {
    let id = UUID()
    let kind:AppRecoveryKind
    let summary:DatabaseSummary
    let emergencyBackupURL:URL
    let warnings:[String]
}

enum AppProjectArchiveActivity:Equatable,Sendable {
    case idle
    case exporting
    case inspecting
    case importing

    var isBusy:Bool { self != .idle }
    var blocksDataAccess:Bool { self == .importing }
}

struct AppProjectArchivePreview:Identifiable,Equatable,Sendable {
    let id:UUID
    let sourceURL:URL
    let sourceName:String
    let originalProjectName:String
    let stageCount:Int
    let taskCount:Int
    let noteCount:Int
    let materialCount:Int
    let teamMembers:[AppProjectArchiveTeamMemberPreview]

    init(id:UUID = UUID(),sourceURL:URL,manifest:PortableProjectArchiveManifest) {
        self.id = id
        self.sourceURL = sourceURL
        sourceName = sourceURL.lastPathComponent
        originalProjectName = manifest.record.project.input.name
        stageCount = manifest.record.stages.count
        taskCount = manifest.record.tasks.count
        noteCount = manifest.record.notes.count
        materialCount = manifest.record.materials.count
        teamMembers = (manifest.record.team?.members ?? []).map {
            AppProjectArchiveTeamMemberPreview(
                ref:$0.ref,displayName:$0.display_name,accent:$0.accent,
                sourceRole:$0.source_role
            )
        }
    }
}

struct AppProjectArchiveTeamMemberPreview:Identifiable,Equatable,Sendable {
    let ref:Int
    let displayName:String
    let accent:ProjectAccent
    let sourceRole:ProjectMembershipRole
    var id:Int { ref }
}

/// A deliberate import choice keyed by the archive-local member reference.
/// Display names never participate in identity resolution.
enum AppProjectArchiveTeamMemberChoice:Hashable,Sendable {
    case createNew
    case existing(TeamEntityID)
}

struct AppProjectArchiveReport:Identifiable,Equatable,Sendable {
    let id = UUID()
    let projectName:String
    let stageCount:Int
    let taskCount:Int
    let noteCount:Int
    let materialCount:Int
}

struct AutomaticBackupStatus:Equatable,Sendable {
    var isRunning = false
    var lastURL:URL?
    var lastSuccess:Date?
    var retainedCount = 0
    var lastError:String?
}

struct StoreSnapshot:Sendable {
    let projects:[PlannerProject]
    let materials:[ProjectMaterial]
    let projectPlanning:[ProjectPlanning]
    let tasks:[PlannerTask]
    let messages:[ChatMessage]
    let plan:DayPlan?
    let teamDirectory:TeamDirectory
    let discussions:[Int64:ProjectDiscussionSnapshot]
}

/// The selected local actor is a device preference, not project data. Keeping
/// the choice under the database identifier prevents an imported or alternate
/// database from accidentally inheriting another workspace's member UUID.
private struct ProjectAuthorizationSelectionStore:@unchecked Sendable {
    private static let keyPrefix = "authorization.principal.database."
    private static let administratorValue = "local-administrator"
    let defaults:UserDefaults

    func principal(databaseIdentifier:String) -> ProjectAuthorizationPrincipal {
        guard let raw = defaults.string(forKey:Self.keyPrefix+databaseIdentifier) else {
            return .localAdministrator
        }
        if raw == Self.administratorValue { return .localAdministrator }
        if raw.hasPrefix("member:"),
           let memberID = TeamEntityID(storageValue:String(raw.dropFirst("member:".count))) {
            return .member(memberID)
        }
        return .localAdministrator
    }

    func save(_ principal:ProjectAuthorizationPrincipal,databaseIdentifier:String) {
        let raw:String
        switch principal {
        case .localAdministrator:raw = Self.administratorValue
        case .member(let memberID):raw = "member:\(memberID.storageValue)"
        }
        defaults.set(raw,forKey:Self.keyPrefix+databaseIdentifier)
    }
}

private struct TeamMutationOutput<Value:Sendable>:Sendable {
    let value:Value
    let directory:TeamDirectory
}
private struct DiscussionMutationOutput<Value:Sendable>:Sendable {
    let value:Value
    let comments:[ProjectComment]
    let states:[ProjectDiscussionState]
    let project:PlannerProject
}
private struct ProjectDuplicateMutationOutput:Sendable {
    let value:PortableProjectImportResult
    let directory:TeamDirectory
    let comments:[ProjectComment]
    let state:ProjectDiscussionState
}
private struct OpenedStore:Sendable {
    let store:PlannerStore
    let databaseIdentifier:String
    let authorizationPrincipal:ProjectAuthorizationPrincipal
    let backupURL:URL?
    let snapshot:StoreSnapshot?
    let snapshotError:String?
}
private struct RecoveredStore<Value:Sendable>:Sendable {
    let value:Value
    let snapshot:StoreSnapshot
    let databaseIdentifier:String
    let authorizationPrincipal:ProjectAuthorizationPrincipal
}
private struct ChatStart:Sendable {
    let history:[ChatMessage]
    let tasks:[PlannerTask]
}
private struct AuthorizationPrincipalSwitch:Sendable {
    let principal:ProjectAuthorizationPrincipal
    let snapshot:StoreSnapshot
}

enum PlannerTerminationDecision:Equatable,Sendable {
    case terminateImmediately
    case requestConfirmation
}

struct PlannerTerminationState:Equatable,Sendable {
    var hasUnsavedTaskEditorChanges = false
    var hasUnsavedProjectEditorChanges = false
    var hasUnsentChatText = false
    var isOpeningStore = false
    var isSavingTask = false
    var isSavingPlan = false
    var isChatBusy = false
    var hasPendingStoreMutation = false
    var hasPendingFileOperation = false
    var isDataRecoveryActive = false

    var decision:PlannerTerminationDecision {
        hasUnsavedTaskEditorChanges || hasUnsavedProjectEditorChanges || hasUnsentChatText || isOpeningStore || isSavingTask ||
            isSavingPlan || isChatBusy || hasPendingStoreMutation || hasPendingFileOperation || isDataRecoveryActive
            ? .requestConfirmation : .terminateImmediately
    }
    var warningText:String {
        var reasons:[String] = []
        if hasUnsavedTaskEditorChanges { reasons.append("В редакторе задачи есть несохранённые изменения.") }
        if hasUnsavedProjectEditorChanges { reasons.append("В редакторе проекта есть несохранённые изменения.") }
        if hasUnsentChatText { reasons.append("В поле сообщения остался неотправленный текст.") }
        if isOpeningStore { reasons.append("Проверка локальных данных ещё не завершена.") }
        if isSavingTask || isSavingPlan || hasPendingStoreMutation {
            reasons.append("Изменение локальных данных ещё сохраняется.")
        }
        if isChatBusy { reasons.append("Локальный помощник ещё готовит ответ.") }
        if hasPendingFileOperation { reasons.append("Операция с файлом ещё выполняется.") }
        if isDataRecoveryActive { reasons.append("Резервное копирование или восстановление данных ещё не завершено.") }
        reasons.append("Если выйти сейчас, незавершённый ввод или результат операции может не сохраниться.")
        return reasons.joined(separator:"\n")
    }
}

struct AppModelClient:Sendable {
    typealias Health = @Sendable () async -> ModelHealth
    typealias Chat = @Sendable (_ message:String,_ history:[ChatMessage],_ tasks:[PlannerTask],_ day:String,_ time:String) async throws -> ModelReply
    let health:Health
    let chat:Chat
    static func live(_ client:OllamaClient = OllamaClient()) -> AppModelClient {
        AppModelClient(
            health:{ await client.health() },
            chat:{ message,history,tasks,day,time in
                try await client.chat(message:message,history:history,tasks:tasks,day:day,time:time)
            }
        )
    }
}

struct AppRecoveryClient:Sendable {
    typealias AutomaticBackup = @Sendable (PlannerStore,URL,AutomaticBackupPolicy,Date) throws -> AutomaticBackupResult
    typealias InspectSQLite = @Sendable (StagedSQLiteRecoverySource) throws -> SQLiteRestorePreview
    typealias RestoreSQLite = @Sendable (
        PlannerStore?,URL,StagedSQLiteRecoverySource,URL?
    ) throws -> SQLiteRestoreResult
    typealias InspectJSON = @Sendable (PlannerStore,Data) throws -> JSONImportPreview
    typealias ReplaceJSON = @Sendable (PlannerStore,Data,URL?) throws -> JSONImportResult

    let automaticBackup:AutomaticBackup
    let inspectSQLite:InspectSQLite
    let restoreSQLite:RestoreSQLite
    let inspectJSON:InspectJSON
    let replaceJSON:ReplaceJSON

    static let live = AppRecoveryClient(
        automaticBackup:{ store,directory,policy,now in
            try store.createAutomaticBackupIfNeeded(in:directory,policy:policy,now:now)
        },
        inspectSQLite:{ source in
            let preview = try PlannerStore.inspectSQLiteRestore(at:source.url)
            guard preview.sourceByteCount == source.byteCount,
                  preview.sourceSHA256.lowercased() == source.sha256 else {
                throw PlannerError.storage(
                    "Закреплённая копия изменилась во время предварительной проверки."
                )
            }
            return preview
        },
        restoreSQLite:{ store,target,source,emergencyDirectory in
            if let store {
                return try store.restoreSQLite(
                    from:source.url,emergencyDirectory:emergencyDirectory,
                    expectedByteCount:source.byteCount,expectedSHA256:source.sha256
                )
            }
            return try PlannerStore.restoreSQLite(
                at:target,from:source.url,emergencyDirectory:emergencyDirectory,
                expectedByteCount:source.byteCount,expectedSHA256:source.sha256
            )
        },
        inspectJSON:{ store,data in try store.inspectJSONImport(data) },
        replaceJSON:{ store,data,emergencyDirectory in
            try store.replaceAllData(withJSON:data,emergencyDirectory:emergencyDirectory)
        }
    )
}

struct StagedSQLiteRecoverySource:Equatable,Sendable {
    let url:URL
    let byteCount:Int64
    let sha256:String
    fileprivate let device:UInt64
    fileprivate let inode:UInt64
    fileprivate let links:UInt64
    fileprivate let modifiedSeconds:Int64
    fileprivate let modifiedNanoseconds:Int64
    fileprivate let changedSeconds:Int64
    fileprivate let changedNanoseconds:Int64
}

struct AppRecoverySourceClient:Sendable {
    typealias Stage = @Sendable (URL,URL) throws -> StagedSQLiteRecoverySource
    typealias Verify = @Sendable (StagedSQLiteRecoverySource) throws -> URL
    typealias Discard = @Sendable (StagedSQLiteRecoverySource) -> Void

    let stageSQLite:Stage
    let verifySQLite:Verify
    let discardSQLite:Discard

    static let live = AppRecoverySourceClient(
        stageSQLite:{ try LiveRecoverySourceFiles.stageSQLite($0,in:$1) },
        verifySQLite:{ try LiveRecoverySourceFiles.verifySQLite($0) },
        discardSQLite:{ LiveRecoverySourceFiles.discardSQLite($0.url) }
    )
}

private enum LiveRecoverySourceFiles {
    private struct Metadata:Equatable {
        let device:UInt64
        let inode:UInt64
        let size:Int64
        let links:UInt64
        let modifiedSeconds:Int64
        let modifiedNanoseconds:Int64
        let changedSeconds:Int64
        let changedNanoseconds:Int64
    }

    private static func storageError(_ prefix:String,code:Int32 = errno) -> PlannerError {
        .storage("\(prefix): \(String(cString:strerror(code))).")
    }

    private static func metadata(_ descriptor:Int32) throws -> Metadata {
        var info = stat()
        guard Darwin.fstat(descriptor,&info) == 0 else { throw storageError("Не удалось проверить копию") }
        guard mode_t(info.st_mode) & mode_t(S_IFMT) == mode_t(S_IFREG),info.st_nlink == 1,
              info.st_size >= 0 else {
            throw PlannerError.invalid("Можно выбрать только обычный файл SQLite без дополнительных ссылок.")
        }
        return Metadata(
            device:UInt64(info.st_dev),inode:UInt64(info.st_ino),size:Int64(info.st_size),
            links:UInt64(info.st_nlink),modifiedSeconds:Int64(info.st_mtimespec.tv_sec),
            modifiedNanoseconds:Int64(info.st_mtimespec.tv_nsec),
            changedSeconds:Int64(info.st_ctimespec.tv_sec),
            changedNanoseconds:Int64(info.st_ctimespec.tv_nsec)
        )
    }

    private static func openReadOnly(_ url:URL) throws -> Int32 {
        var descriptor:Int32 = -1,callError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { callError = EINVAL; return }
            descriptor = Darwin.open(path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 { callError = errno }
        }
        guard descriptor >= 0 else { throw storageError("Не удалось открыть выбранную копию",code:callError) }
        return descriptor
    }

    private static func openDirectory(_ url:URL) throws -> Int32 {
        var descriptor:Int32 = -1,callError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { callError = EINVAL; return }
            descriptor = Darwin.open(path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 { callError = errno }
        }
        guard descriptor >= 0 else { throw storageError("Не удалось открыть служебный каталог",code:callError) }
        var info = stat()
        guard Darwin.fstat(descriptor,&info) == 0,info.st_uid == geteuid(),
              mode_t(info.st_mode) & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            _ = Darwin.close(descriptor)
            throw PlannerError.storage("Служебный каталог восстановления не прошёл проверку безопасности.")
        }
        _ = Darwin.fchmod(descriptor,0o700)
        return descriptor
    }

    private static func digestAndMetadata(_ descriptor:Int32) throws -> (Metadata,String) {
        let before = try metadata(descriptor)
        guard Darwin.lseek(descriptor,0,SEEK_SET) == 0 else {
            throw storageError("Не удалось проверить содержимое копии")
        }
        var hasher = SHA256()
        var readBytes:Int64 = 0
        var buffer = [UInt8](repeating:0,count:128 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor,$0.baseAddress,$0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw storageError("Не удалось проверить содержимое копии")
            }
            if count == 0 { break }
            readBytes += Int64(count)
            guard readBytes <= before.size else {
                throw PlannerError.storage("Проверяемая копия была изменена во время чтения.")
            }
            buffer.withUnsafeBytes { bytes in
                hasher.update(data:Data(bytes:bytes.baseAddress!,count:count))
            }
        }
        guard readBytes == before.size,try metadata(descriptor) == before else {
            throw PlannerError.storage("Проверяемая копия была изменена во время чтения.")
        }
        return (before,hasher.finalize().map { String(format:"%02x",$0) }.joined())
    }

    static func stageSQLite(_ source:URL,in directory:URL) throws -> StagedSQLiteRecoverySource {
        guard source.isFileURL,directory.isFileURL else {
            throw PlannerError.invalid("Выбери локальный файл SQLite.")
        }
        for suffix in ["-wal","-shm","-journal"] where FileManager.default.fileExists(atPath:source.path+suffix) {
            throw PlannerError.storage("Выбран активный файл SQLite. Сначала создай согласованную резервную копию.")
        }
        if !FileManager.default.fileExists(atPath:directory.path) {
            try FileManager.default.createDirectory(
                at:directory,withIntermediateDirectories:true,
                attributes:[.posixPermissions:0o700]
            )
        }
        let directoryFD = try openDirectory(directory)
        defer { _ = Darwin.close(directoryFD) }
        let sourceFD = try openReadOnly(source)
        defer { _ = Darwin.close(sourceFD) }
        let before = try metadata(sourceFD)
        let name = "candidate-\(UUID().uuidString).sqlite3"
        let destinationFD = name.withCString {
            Darwin.openat(directoryFD,$0,O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        }
        guard destinationFD >= 0 else { throw storageError("Не удалось закрепить выбранную копию") }
        var succeeded = false
        defer {
            _ = Darwin.close(destinationFD)
            if !succeeded { _ = name.withCString { Darwin.unlinkat(directoryFD,$0,0) } }
        }
        var copied:Int64 = 0
        var buffer = [UInt8](repeating:0,count:128 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(sourceFD,$0.baseAddress,$0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw storageError("Не удалось прочитать выбранную копию")
            }
            if count == 0 { break }
            copied += Int64(count)
            guard copied <= before.size else { throw PlannerError.storage("Копия изменилась во время чтения.") }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes {
                    Darwin.write(destinationFD,$0.baseAddress!.advanced(by:offset),count-offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw storageError("Не удалось закрепить выбранную копию")
                }
                guard written > 0 else { throw PlannerError.storage("Не удалось записать выбранную копию.") }
                offset += written
            }
        }
        guard copied == before.size,try metadata(sourceFD) == before else {
            throw PlannerError.storage("Копия была изменена во время предварительной проверки.")
        }
        for suffix in ["-wal","-shm","-journal"]
            where FileManager.default.fileExists(atPath:source.path+suffix) {
            throw PlannerError.storage(
                "Во время чтения рядом с выбранной SQLite появился WAL или журнал. " +
                "Создай новую согласованную резервную копию."
            )
        }
        guard Darwin.fsync(destinationFD) == 0,Darwin.fsync(directoryFD) == 0 else {
            throw storageError("Не удалось надёжно сохранить проверяемую копию")
        }
        let verified = try digestAndMetadata(destinationFD)
        succeeded = true
        return StagedSQLiteRecoverySource(
            url:directory.appendingPathComponent(name),byteCount:verified.0.size,sha256:verified.1,
            device:verified.0.device,inode:verified.0.inode,links:verified.0.links,
            modifiedSeconds:verified.0.modifiedSeconds,
            modifiedNanoseconds:verified.0.modifiedNanoseconds,
            changedSeconds:verified.0.changedSeconds,
            changedNanoseconds:verified.0.changedNanoseconds
        )
    }

    static func verifySQLite(_ source:StagedSQLiteRecoverySource) throws -> URL {
        guard source.url.lastPathComponent.hasPrefix("candidate-"),
              source.url.pathExtension == "sqlite3",
              source.url.deletingLastPathComponent().lastPathComponent == "Recovery Candidates" else {
            throw PlannerError.storage("Закреплённая копия имеет неверное расположение.")
        }
        let descriptor = try openReadOnly(source.url)
        defer { _ = Darwin.close(descriptor) }
        let verified = try digestAndMetadata(descriptor)
        let expected = Metadata(
            device:source.device,inode:source.inode,size:source.byteCount,links:source.links,
            modifiedSeconds:source.modifiedSeconds,modifiedNanoseconds:source.modifiedNanoseconds,
            changedSeconds:source.changedSeconds,changedNanoseconds:source.changedNanoseconds
        )
        guard verified.0 == expected,verified.1 == source.sha256 else {
            throw PlannerError.storage(
                "Закреплённая копия была изменена после предварительной проверки. Выбери файл заново."
            )
        }
        return source.url
    }

    static func discardSQLite(_ url:URL) {
        guard url.lastPathComponent.hasPrefix("candidate-"),url.pathExtension == "sqlite3",
              url.deletingLastPathComponent().lastPathComponent == "Recovery Candidates" else { return }
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return false }
            return Darwin.lstat(path,&info) == 0
        }),mode_t(info.st_mode) & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(),info.st_nlink == 1 else { return }
        _ = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.unlink(path)
        }
        if let descriptor = try? openDirectory(url.deletingLastPathComponent()) {
            _ = Darwin.fsync(descriptor)
            _ = Darwin.close(descriptor)
        }
    }

    static func discardStaleCandidates(in directory:URL,
                                       olderThan cutoff:Date = Date().addingTimeInterval(-86_400)) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at:directory,includingPropertiesForKeys:[.contentModificationDateKey],
            options:[.skipsHiddenFiles]
        ) else { return }
        for url in urls where url.lastPathComponent.hasPrefix("candidate-") &&
            url.pathExtension == "sqlite3" {
            let date = try? url.resourceValues(forKeys:[.contentModificationDateKey])
                .contentModificationDate
            if let date,date < cutoff { discardSQLite(url) }
        }
    }
}

typealias AppStoreFactory = @Sendable (URL) throws -> PlannerStore
typealias AppSnapshotLoader = @Sendable (PlannerStore,String) throws -> StoreSnapshot

private func isPersistentStoreFailure(_ error:Error) -> Bool {
    if error is CancellationError { return false }
    guard let plannerError = error as? PlannerError else { return true }
    if case .storage = plannerError { return true }
    return false
}

private actor StoreWorker {
    private var activeSession = 0
    private var writesAllowed = false

    func beginSession(_ session:Int) {
        guard session > activeSession else { return }
        activeSession = session
        writesAllowed = false
    }
    private func requireSession(_ session:Int) throws {
        guard session == activeSession else { throw CancellationError() }
    }
    func open(session:Int,url:URL,day:String,factory:AppStoreFactory,loader:AppSnapshotLoader,
              authorizationSelections:ProjectAuthorizationSelectionStore) throws -> OpenedStore {
        try requireSession(session)
        try Task.checkCancellation()
        do {
            let candidate = try factory(url)
            do {
                let databaseIdentifier = try candidate.databaseIdentifier()
                let principal = authorizationSelections.principal(
                    databaseIdentifier:databaseIdentifier
                )
                candidate.setAuthorizationPrincipal(principal)
                let snapshot = try loader(candidate,day)
                try Task.checkCancellation()
                try requireSession(session)
                writesAllowed = true
                return OpenedStore(
                    store:candidate,databaseIdentifier:databaseIdentifier,
                    authorizationPrincipal:principal,backupURL:candidate.initialBackupURL,
                    snapshot:snapshot,snapshotError:nil
                )
            } catch is CancellationError {
                if session == activeSession { writesAllowed = false }
                throw CancellationError()
            } catch {
                try requireSession(session)
                writesAllowed = false
                let databaseIdentifier = (try? candidate.databaseIdentifier()) ?? ""
                let principal = databaseIdentifier.isEmpty
                    ? ProjectAuthorizationPrincipal.localAdministrator
                    : authorizationSelections.principal(databaseIdentifier:databaseIdentifier)
                candidate.setAuthorizationPrincipal(principal)
                return OpenedStore(
                    store:candidate,databaseIdentifier:databaseIdentifier,
                    authorizationPrincipal:principal,backupURL:candidate.initialBackupURL,
                    snapshot:nil,snapshotError:error.localizedDescription
                )
            }
        } catch {
            if session == activeSession { writesAllowed = false }
            throw error
        }
    }
    func reload(session:Int,_ operation:@Sendable () throws -> StoreSnapshot) throws -> StoreSnapshot {
        try requireSession(session)
        guard writesAllowed else {
            throw PlannerError.storage("Для выхода из режима восстановления нужно полностью переоткрыть базу.")
        }
        do {
            try Task.checkCancellation()
            let snapshot = try operation()
            try Task.checkCancellation()
            try requireSession(session)
            return snapshot
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if session == activeSession { writesAllowed = false }
            throw error
        }
    }
    func read<T:Sendable>(session:Int,_ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        try Task.checkCancellation()
        return try operation()
    }
    func switchAuthorizationPrincipal(
        session:Int,store:PlannerStore,principal:ProjectAuthorizationPrincipal,
        day:String,loader:@Sendable (PlannerStore,String) throws -> StoreSnapshot
    ) throws -> AuthorizationPrincipalSwitch {
        try requireSession(session)
        guard writesAllowed else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        try Task.checkCancellation()
        do {
            // Snapshot under the requested actor first. The scoped Core lock
            // restores the previous actor if loading fails, so neither the
            // persisted choice nor the visible data can become half-switched.
            let snapshot = try store.withAuthorizationPrincipal(principal) {
                try loader(store,day)
            }
            try Task.checkCancellation()
            try requireSession(session)
            store.setAuthorizationPrincipal(principal)
            return AuthorizationPrincipalSwitch(principal:principal,snapshot:snapshot)
        } catch {
            if session == activeSession,isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
    func write<T:Sendable>(session:Int,store:PlannerStore,
                           principal:ProjectAuthorizationPrincipal,
                           _ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        guard writesAllowed else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        try Task.checkCancellation()
        do { return try store.withAuthorizationPrincipal(principal,operation:operation) }
        catch {
            if session == activeSession, isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
    func writeEvenIfCancelled<T:Sendable>(session:Int,store:PlannerStore,
                                          principal:ProjectAuthorizationPrincipal,
                                          _ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        guard writesAllowed else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        do { return try store.withAuthorizationPrincipal(principal,operation:operation) }
        catch {
            if session == activeSession, isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
    /// Destructive recovery is the sole operation allowed to release the
    /// recovery write latch. The fresh snapshot is loaded before writes are
    /// enabled again, so a partially readable replacement never becomes live.
    func recover<T:Sendable>(session:Int,store:PlannerStore,
                             authorizationSelections:ProjectAuthorizationSelectionStore,
                             operation:@Sendable () throws -> T,
                             snapshot:@Sendable () throws -> StoreSnapshot) throws -> RecoveredStore<T> {
        try requireSession(session)
        writesAllowed = false
        do {
            let value = try operation()
            let databaseIdentifier = try store.databaseIdentifier()
            let principal = authorizationSelections.principal(
                databaseIdentifier:databaseIdentifier
            )
            store.setAuthorizationPrincipal(principal)
            let loaded = try snapshot()
            try requireSession(session)
            writesAllowed = true
            return RecoveredStore(
                value:value,snapshot:loaded,databaseIdentifier:databaseIdentifier,
                authorizationPrincipal:principal
            )
        } catch {
            if session == activeSession { writesAllowed = false }
            throw error
        }
    }
}

@MainActor final class AppModel:ObservableObject {
    @Published var page:PlannerPage = .today
    @Published var projectRecords:[PlannerProject] = []
    @Published var projectMaterials:[ProjectMaterial] = []
    @Published private(set) var projectPlannings:[ProjectPlanning] = []
    @Published private(set) var projectDiscussionSnapshots:[Int64:ProjectDiscussionSnapshot] = [:]
    @Published private(set) var projectDiscussionStates:[ProjectDiscussionScope:ProjectDiscussionState] = [:]
    @Published private(set) var projectMaterialAvailabilityByID:[Int64:ProjectMaterialAvailability] = [:]
    @Published var tasks:[PlannerTask] = []
    @Published var messages:[ChatMessage] = []
    @Published var plan:DayPlan?
    @Published private(set) var teamDirectory = TeamDirectory()
    @Published private(set) var currentAuthorizationPrincipal:ProjectAuthorizationPrincipal = .localAdministrator
    @Published private(set) var authorizationDatabaseIdentifier:String?
    @Published var selectedDate = Date()
    @Published var planSettings:PlanSettings
    @Published var taskStatus:TaskExecutionStatus = .inProgress
    @Published var projectFilter = ""
    @Published var taskAssigneeFilter:TeamMemberFilterSelection = .all
    @Published var taskWatcherFilter:TeamMemberFilterSelection = .all
    @Published var projectPath:[ProjectRoute] = []
    @Published var search = ""
    @Published var showGlobalSearch = false
    @Published var pendingProjectContentRoute:ProjectContentRoute?
    @Published var editor:TaskEditorItem?
    @Published var showSettings = false
    @Published var showOnboarding = false
    @Published var alert:AppAlert?
    @Published var startupError:String?
    /// Set only when a store which has already produced a valid snapshot
    /// becomes unavailable. `startupError` remains the public, backwards-
    /// compatible error surfaced by the recovery UI.
    @Published private(set) var recoveryError:String?
    @Published var toast:String?
    @Published var health = ModelHealth()
    @Published var checkingHealth = false
    @Published var isChatBusy = false
    @Published var composer = ""
    @Published var backupPath:String?
    @Published private(set) var automaticBackupStatus = AutomaticBackupStatus()
    @Published private(set) var recoveryActivity:AppRecoveryActivity = .idle
    @Published var recoveryPreview:AppRecoveryPreview?
    @Published var recoveryReport:AppRecoveryReport?
    @Published private(set) var projectArchiveActivity:AppProjectArchiveActivity = .idle
    @Published var projectArchivePreview:AppProjectArchivePreview?
    @Published var projectArchiveImportName = ""
    @Published private(set) var projectArchiveTeamWorkspaceID:TeamEntityID?
    @Published private(set) var projectArchiveTeamMemberChoices:[Int:AppProjectArchiveTeamMemberChoice] = [:]
    @Published var projectArchiveReport:AppProjectArchiveReport?
    @Published var projectArchiveExportProjectID:Int64?
    @Published private(set) var store:PlannerStore?
    @Published private(set) var isOpeningStore = true
    @Published private(set) var isReloading = false
    @Published private(set) var isSavingTask = false
    @Published private(set) var isSavingPlan = false
    @Published private(set) var isSavingProject = false
    @Published private(set) var hasUnsavedTaskEditorChanges = false
    @Published private(set) var hasUnsavedProjectEditorChanges = false
    @Published private(set) var pendingStoreMutations = 0
    @Published private(set) var pendingTaskMutationIDs:Set<Int64> = []
    @Published private(set) var pendingProjectMaterialIDs:Set<Int64> = []
    @Published private(set) var pendingProjectMaterialProjects:Set<Int64> = []
    @Published private(set) var pendingPlanningProjectIDs:Set<Int64> = []
    @Published private(set) var pendingPlanningTaskIDs:Set<Int64> = []
    @Published private(set) var pendingProjectNoteIDs:Set<Int64> = []
    @Published private(set) var pendingDiscussionScopes:Set<ProjectDiscussionScope> = []
    @Published private(set) var pendingDiscussionCommentIDs:Set<TeamEntityID> = []
    @Published private(set) var pendingFileOperations = 0
    private let storeURL:URL
    private let storeFactory:AppStoreFactory
    private let snapshotLoader:AppSnapshotLoader
    private let client:AppModelClient
    private let recoveryClient:AppRecoveryClient
    private let recoverySourceClient:AppRecoverySourceClient
    private let materialFileClient:ProjectMaterialFileClient
    private let projectArchiveFileClient:PortableProjectArchiveFileClient
    private let authorizationSelections:ProjectAuthorizationSelectionStore
    private let storeWorker = StoreWorker()
    private var generation:Task<Void,Never>?
    private var toastTask:Task<Void,Never>?
    private var automaticBackupLoop:Task<Void,Never>?
    private var foregroundBackupTask:Task<Void,Never>?
    private var openTask:Task<Void,Never>?
    private var reloadTask:Task<Void,Never>?
    private var materialResolutionTasks:[Int64:Task<Void,Never>] = [:]
    private var materialResolutionGeneration:[Int64:Int] = [:]
    private var resolvedProjectMaterialURLs:[Int64:URL] = [:]
    private var openRequest = 0
    private var reloadRequest = 0
    private var storeSession = 0
    private var planningMutationTokens:Set<UUID> = []
    private var discussionMutationTokens:Set<UUID> = []
    private var dirtyTaskEditorID:UUID?
    private var dirtyProjectEditorIDs:Set<UUID> = []
    private var openProjectEditorIDs:Set<UUID> = []
    private var pendingSQLiteRestoreSource:StagedSQLiteRecoverySource?
    private var pendingJSONImportData:Data?
    private var recoveryRequest = 0
    private var projectArchiveRequest = 0
    private var pendingProjectArchiveManifest:PortableProjectArchiveManifest?
    private var pendingExternalProjectArchiveURLs:[URL] = []
    private var pendingExternalProjectArchiveKeys:Set<String> = []
    private var activeExternalProjectArchiveURL:URL?
    private var externalProjectArchiveDrainTask:Task<Void,Never>?
    private var hasLoadedSuccessfulSnapshot = false
    private var didStartImportedMaterialScavenge = false
    init(storeURL:URL = PlannerStore.defaultURL,
         client:AppModelClient = .live(),
         recoveryClient:AppRecoveryClient = .live,
         recoverySourceClient:AppRecoverySourceClient = .live,
         storeFactory:@escaping AppStoreFactory = { try PlannerStore(url:$0) },
         snapshotLoader:@escaping AppSnapshotLoader = { try AppModel.loadSnapshot(from:$0,day:$1) },
         materialFileClient:ProjectMaterialFileClient = .live,
         projectArchiveFileClient:PortableProjectArchiveFileClient = .live,
         authorizationDefaults:UserDefaults = .standard,
         automaticallyOpen:Bool = true) {
        self.storeURL = storeURL
        self.client = client
        self.recoveryClient = recoveryClient
        self.recoverySourceClient = recoverySourceClient
        self.storeFactory = storeFactory
        self.snapshotLoader = snapshotLoader
        self.materialFileClient = materialFileClient
        self.projectArchiveFileClient = projectArchiveFileClient
        authorizationSelections = ProjectAuthorizationSelectionStore(defaults:authorizationDefaults)
        let now = Date()
        let start = min(((Calendar.current.component(.hour,from:now)*60+Calendar.current.component(.minute,from:now)+14)/15)*15,1320)
        planSettings = PlanSettings(day:PlannerClock.day(now),start:Validation.hhmm(start),end:Validation.hhmm(min(start+120,1439)))
        isOpeningStore = automaticallyOpen
        if automaticallyOpen { openStore() }
    }
    var selectedDay:String { PlannerClock.day(selectedDate) }
    var rootTasks:[PlannerTask] { tasks.filter { $0.parent_task_id == nil } }
    /// Tasks which can be put into a day plan. A decomposed parent is a
    /// container, so only its unfinished children are actionable.
    var activeTasks:[PlannerTask] {
        tasks.filter { task in
            guard task.status == "todo", !hasArchivedAncestor(task),
                  projectRecord(named:task.project)?.isArchived != true else { return false }
            if task.parent_task_id != nil { return true }
            return subtasks(of:task,includeArchived:false).isEmpty
        }
    }
    var activeProjectRecords:[PlannerProject] {
        projectRecords.filter { !$0.isArchived }.sorted { projectNameComesBefore($0.name,$1.name) }
    }
    var archivedProjectRecords:[PlannerProject] {
        projectRecords.filter(\.isArchived).sorted { lhs,rhs in
            if lhs.archived_at != rhs.archived_at { return (lhs.archived_at ?? "") > (rhs.archived_at ?? "") }
            return projectNameComesBefore(lhs.name,rhs.name)
        }
    }
    var allProjectNames:[String] {
        projectRecords.map(\.name).sorted(by:projectNameComesBefore)
    }
    var projects:[String] {
        let activeNames = Set(activeProjectRecords.map(\.name))
        let legacyNames = rootTasks.compactMap { task in
            projectRecord(named:task.project) == nil ? task.project : nil
        }
        return Array(activeNames.union(legacyNames)).sorted(by:projectNameComesBefore)
    }
    var projectSummaries:[ProjectSummary] {
        projects.map { projectSummary(named:$0) }
    }
    var archivedProjectSummaries:[ProjectSummary] {
        archivedProjectRecords.map { projectSummary(named:$0.name) }
    }
    func projectSummary(named project:String) -> ProjectSummary {
        let projectTasks = rootTasks.filter { $0.project == project }
        let actionable = tasks.filter { task in
            guard task.project == project,task.status == "todo",!hasArchivedAncestor(task) else { return false }
            if task.parent_task_id != nil { return true }
            return subtasks(of:task,includeArchived:false).isEmpty
        }
        return ProjectSummary(
            name:project,
            activeCount:projectTasks.filter { $0.status == "todo" }.count,
            completedCount:projectTasks.filter { $0.status == "done" }.count,
            archivedCount:projectTasks.filter { $0.status == "archived" }.count,
            remainingMinutes:actionable.reduce(0) { $0 + $1.minutes }
        )
    }
    var projectBreadcrumbs:[String] {
        guard page == .projects else { return [page.title] }
        var result = [PlannerPage.projects.title]
        var currentProject:String?
        for route in projectPath {
            switch route {
            case .project(let project):
                result.append(project)
                currentProject = project
            case .task(let id):
                if let task = tasks.first(where:{ $0.id == id }) {
                    if currentProject != task.project {
                        result.append(task.project)
                        currentProject = task.project
                    }
                    result.append(task.title)
                }
            }
        }
        return result
    }
    var currentProjectName:String? {
        guard page == .projects else { return nil }
        for route in projectPath.reversed() {
            switch route {
            case .project(let project):return project
            case .task(let id):
                if let task = tasks.first(where:{ $0.id == id }) { return task.project }
            }
        }
        return nil
    }
    var suggestedProjectForNewTask:String {
        if let currentProjectName,projectRecord(named:currentProjectName)?.isArchived != true {
            return currentProjectName
        }
        if page == .tasks, !projectFilter.isEmpty { return projectFilter }
        return "Личное"
    }
    var taskListPresentation:TaskListPresentation {
        let statuses = taskExecutionStatusesByID()
        let archivedProjectNames = Set(projectRecords.lazy.filter(\.isArchived).map(\.name))
        let childrenByParentID = Dictionary(grouping:tasks.compactMap { task -> PlannerTask? in
            task.parent_task_id == nil ? nil : task
        },by:{ $0.parent_task_id! })
        var counts = Dictionary(uniqueKeysWithValues:TaskExecutionStatus.allCases.map { ($0,0) })
        var rows:[TaskListRowPresentation] = []
        for task in rootTasks {
            guard let status = statuses[task.id],
                  taskMatchesListContext(
                    task,selectedStatus:status,statuses:statuses,
                    childrenByParentID:childrenByParentID,
                    archivedProjectNames:archivedProjectNames
                  ) else { continue }
            counts[status,default:0] += 1
            guard status == taskStatus else { continue }
            let allChildren = childrenByParentID[task.id,default:[]]
                .sorted {
                    let lhs = $0.subtask_position ?? Int64.max
                    let rhs = $1.subtask_position ?? Int64.max
                    return lhs == rhs ? $0.id < $1.id : lhs < rhs
                }
            let activeChildren = allChildren.filter { $0.status != "archived" }
            let progress = TaskProgress(
                completed:activeChildren.filter { $0.status == "done" }.count,
                total:activeChildren.count
            )
            let searchableChildren = status == .archived ? allChildren : activeChildren
            let matchingSubtask = search.isEmpty ? nil : searchableChildren.first { child in
                [child.title,child.result].contains {
                    $0.localizedCaseInsensitiveContains(search)
                }
            }
            rows.append(TaskListRowPresentation(
                task:task,executionStatus:status,subtaskProgress:progress,
                matchingSubtask:matchingSubtask
            ))
        }
        return TaskListPresentation(
            rows:rows,statusCounts:counts,statusByTaskID:statuses
        )
    }
    var filteredTasks:[PlannerTask] { taskListPresentation.rows.map(\.task) }
    var taskStatusCounts:[TaskExecutionStatus:Int] { taskListPresentation.statusCounts }
    var taskProjectFilters:[String] {
        var names = projects
        if !projectFilter.isEmpty,!names.contains(projectFilter) { names.append(projectFilter) }
        return names.sorted(by:projectNameComesBefore)
    }
    func executionStatus(for task:PlannerTask) -> TaskExecutionStatus {
        let planning = planning(for:task)
        return taskExecutionStatus(
            taskStatus:task.status,
            workflowState:planning?.state ?? .automatic,
            isBlocked:blockedState(for:task).isBlocked
        )
    }
    private func taskExecutionStatusesByID() -> [Int64:TaskExecutionStatus] {
        let tasksByID = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,$0) })
        let planningByID = Dictionary(uniqueKeysWithValues:projectPlannings
            .flatMap(\.task_planning).map { ($0.task_id,$0) })
        return Dictionary(uniqueKeysWithValues:tasks.map { task in
            let planning = planningByID[task.id]
            let hasManualBlock = !(planning?.manual_block_reason
                .trimmingCharacters(in:.whitespacesAndNewlines) ?? "").isEmpty
            let hasDependencyBlock = planning?.predecessor_ids.contains {
                tasksByID[$0]?.status != "done"
            } ?? false
            return (
                task.id,
                taskExecutionStatus(
                    taskStatus:task.status,
                    workflowState:planning?.state ?? .automatic,
                    isBlocked:hasManualBlock || hasDependencyBlock
                )
            )
        })
    }
    private func taskMatchesListContext(
        _ task:PlannerTask,selectedStatus:TaskExecutionStatus,
        statuses:[Int64:TaskExecutionStatus],
        childrenByParentID:[Int64:[PlannerTask]],
        archivedProjectNames:Set<String>
    ) -> Bool {
        guard statuses[task.id] == selectedStatus else { return false }
        let belongsToArchivedProject = archivedProjectNames.contains(task.project)
        let explicitlyBrowsingArchivedProject = selectedStatus == .archived && projectFilter == task.project
        guard !belongsToArchivedProject || explicitlyBrowsingArchivedProject else { return false }
        guard projectFilter.isEmpty || task.project == projectFilter else { return false }
        let familyIDs = [task.id] + childrenByParentID[task.id,default:[]].map(\.id)
        guard taskFamilyMatchesTeamFilter(
            familyIDs,selection:taskAssigneeFilter,
            responsibilities:[.primaryAssignee,.collaborator]
        ),taskFamilyMatchesTeamFilter(
            familyIDs,selection:taskWatcherFilter,responsibilities:[.watcher]
        ) else { return false }
        guard !search.isEmpty else { return true }
        if [task.title,task.project,task.result].contains(where:{
            $0.localizedCaseInsensitiveContains(search)
        }) { return true }
        return childrenByParentID[task.id,default:[]].contains { child in
            guard selectedStatus == .archived || child.status != "archived" else { return false }
            return [child.title,child.result].contains {
                $0.localizedCaseInsensitiveContains(search)
            }
        }
    }
    private func taskFamilyMatchesTeamFilter(
        _ taskIDs:[Int64],selection:TeamMemberFilterSelection,
        responsibilities:Set<TeamResponsibilityKind>
    ) -> Bool {
        guard selection != .all else { return true }
        let ids = Set(taskIDs)
        let matching = teamDirectory.assignments.filter {
            $0.isActive && $0.targetKind == .task && ids.contains($0.targetID) &&
            responsibilities.contains($0.responsibility)
        }
        switch selection {
        case .all:return true
        case .unassigned:return matching.isEmpty
        case .member(let memberID):return matching.contains { $0.memberID == memberID }
        }
    }
    var completedForSelectedDay:Int {
        tasks.filter { t in
            guard t.status == "done", let s = t.completed_at, let d = PlannerClock.timestampDate(s) else { return false }
            return Calendar.current.isDate(d,inSameDayAs:selectedDate)
        }.count
    }
    var overdue:[PlannerTask] { activeTasks.filter{ !$0.due_date.isEmpty && $0.due_date < selectedDay } }
    var dueSelectedDay:[PlannerTask] { activeTasks.filter{$0.due_date == selectedDay} }
    var remaining:[RemainingWork] { (plan?.remaining ?? []).filter { r in activeTasks.contains{$0.id == r.task_id} } }
    var databaseURL:URL { storeURL }
    var dataDirectory:URL { storeURL.deletingLastPathComponent() }
    var automaticBackupDirectory:URL {
        dataDirectory.appendingPathComponent("Backups/Automatic",isDirectory:true)
    }
    var recoveryBackupDirectory:URL {
        dataDirectory.appendingPathComponent("Backups/Recovery",isDirectory:true)
    }
    var recoveryCandidateDirectory:URL {
        dataDirectory.appendingPathComponent("Recovery Candidates",isDirectory:true)
    }
    var importedProjectMaterialsDirectory:URL {
        dataDirectory.appendingPathComponent("Imported Materials",isDirectory:true)
    }
    var pendingExternalProjectArchiveOpenCount:Int { pendingExternalProjectArchiveURLs.count }
    var dataReady:Bool {
        store != nil && startupError == nil && !isOpeningStore && !isReloading &&
            !recoveryActivity.blocksDataAccess && !projectArchiveActivity.blocksDataAccess
    }
    var canReload:Bool {
        dataReady && recoveryActivity == .idle && recoveryPreview == nil &&
            projectArchiveActivity == .idle && projectArchivePreview == nil &&
            pendingStoreMutations == 0 && pendingFileOperations == 0
    }
    /// Runtime recovery keeps the current page mounted while it contains text
    /// which exists only in SwiftUI/AppModel memory. Reopening the store would
    /// otherwise destroy that draft together with its editor hierarchy.
    var hasRecoveryProtectedDraft:Bool {
        guard recoveryError != nil else { return false }
        let state = terminationState
        return state.hasUnsavedTaskEditorChanges ||
            state.hasUnsavedProjectEditorChanges ||
            state.hasUnsentChatText
    }

    /// Returns the first actionable reason why a destructive data operation
    /// cannot start. Buttons stay available whenever possible so the user sees
    /// this exact explanation instead of an unexplained disabled control.
    func recoveryBlockerMessage(for kind:AppRecoveryKind,
                                allowingCurrentPreview:Bool = false) -> String? {
        if projectArchiveActivity.isBusy || projectArchivePreview != nil || projectArchiveReport != nil {
            return "Сначала заверши операцию с архивом проекта."
        }
        if recoveryActivity.isBusy {
            return "Дождись завершения текущей операции с данными."
        }
        if recoveryPreview != nil,!allowingCurrentPreview {
            return "Сначала заверши или отмени уже подготовленное восстановление."
        }
        if isOpeningStore { return "Дождись завершения проверки локальных данных." }
        if isReloading { return "Дождись завершения обновления данных." }
        if hasUnsavedTaskEditorChanges {
            return "Сначала сохрани или закрой несохранённые изменения задачи."
        }
        if hasUnsavedProjectEditorChanges {
            return "Сначала сохрани или закрой несохранённые изменения проекта."
        }
        if editor != nil { return "Сначала закрой редактор задачи: восстановление заменит её исходные данные." }
        if !openProjectEditorIDs.isEmpty {
            return "Сначала закрой редактор проекта, этапа или заметки."
        }
        if !composer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            return "Сначала отправь или очисти текст сообщения помощнику."
        }
        if isSavingTask { return "Дождись сохранения задачи." }
        if isSavingPlan { return "Дождись сохранения плана дня." }
        if isSavingProject { return "Дождись сохранения проекта." }
        if isChatBusy { return "Дождись ответа локального помощника или отмени запрос." }
        if pendingStoreMutations > 0 || !pendingPlanningProjectIDs.isEmpty ||
            !pendingPlanningTaskIDs.isEmpty || !pendingProjectNoteIDs.isEmpty {
            return "Дождись сохранения текущих изменений в базе."
        }
        if pendingFileOperations > 0 || !pendingProjectMaterialIDs.isEmpty ||
            !pendingProjectMaterialProjects.isEmpty {
            return "Дождись завершения операции с материалами или файлами."
        }
        if kind == .jsonImport,store == nil {
            return "JSON можно импортировать после открытия базы. Для аварийного восстановления выбери копию SQLite."
        }
        return nil
    }

    func projectArchiveBlockerMessage(allowingCurrentPreview:Bool = false) -> String? {
        if recoveryActivity.isBusy || recoveryPreview != nil || recoveryReport != nil {
            return "Сначала заверши операцию восстановления данных."
        }
        if projectArchiveActivity.isBusy {
            return "Дождись завершения текущей операции с архивом проекта."
        }
        if projectArchivePreview != nil,!allowingCurrentPreview {
            return "Сначала заверши или отмени уже подготовленный импорт проекта."
        }
        if isOpeningStore { return "Дождись завершения проверки локальных данных." }
        if isReloading { return "Дождись завершения обновления данных." }
        if store == nil || startupError != nil {
            return "Сначала восстанови доступ к локальной базе."
        }
        if hasUnsavedTaskEditorChanges {
            return "Сначала сохрани или закрой несохранённые изменения задачи."
        }
        if hasUnsavedProjectEditorChanges {
            return "Сначала сохрани или закрой несохранённые изменения проекта."
        }
        if editor != nil { return "Сначала закрой редактор задачи." }
        if !openProjectEditorIDs.isEmpty {
            return "Сначала закрой редактор проекта, этапа или заметки."
        }
        if !composer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            return "Сначала отправь или очисти текст сообщения помощнику."
        }
        if isSavingTask || isSavingPlan || isSavingProject || isChatBusy || pendingStoreMutations > 0 {
            return "Дождись сохранения текущих изменений."
        }
        if pendingFileOperations > 0 || !pendingProjectMaterialIDs.isEmpty ||
            !pendingProjectMaterialProjects.isEmpty {
            return "Дождись завершения операции с материалами или файлами."
        }
        return nil
    }

    func projectRecord(named name:String) -> PlannerProject? {
        projectRecords.first { $0.name == name }
    }
    func projectTint(named name:String) -> Color {
        projectRecord(named:name).map(PlannerTheme.project) ?? PlannerTheme.project(name)
    }
    func materials(in project:String) -> [ProjectMaterial] {
        guard let projectID = projectRecord(named:project)?.id else { return [] }
        return projectMaterials.filter { $0.project_id == projectID }.sorted {
            ($0.position,$0.id) < ($1.position,$1.id)
        }
    }
    func projectMaterialAvailability(for material:ProjectMaterial) -> ProjectMaterialAvailability {
        projectMaterialAvailabilityByID[material.id] ?? .checking
    }
    func isProjectMaterialPending(_ material:ProjectMaterial) -> Bool {
        pendingProjectMaterialIDs.contains(material.id)
    }
    func projectMaterialsPending(in project:String) -> Bool {
        guard let id = projectRecord(named:project)?.id else { return false }
        return pendingProjectMaterialProjects.contains(id)
    }
    func isProjectMaterialOperationPending(project:String) -> Bool {
        guard let id = projectRecord(named:project)?.id else { return false }
        return pendingProjectMaterialProjects.contains(id) ||
            projectMaterials.contains { $0.project_id == id && pendingProjectMaterialIDs.contains($0.id) }
    }

    func projectPlanning(named project:String) -> ProjectPlanning? {
        guard let projectID = projectRecord(named:project)?.id else { return nil }
        return projectPlannings.first { $0.project.id == projectID }
    }
    func stages(in project:String) -> [ProjectStage] {
        (projectPlanning(named:project)?.stages ?? []).sorted {
            ($0.position,$0.id) < ($1.position,$1.id)
        }
    }
    func notes(in project:String) -> [ProjectNote] {
        (projectPlanning(named:project)?.notes ?? []).sorted { lhs,rhs in
            if lhs.is_pinned != rhs.is_pinned { return lhs.is_pinned && !rhs.is_pinned }
            return (lhs.position,lhs.id) < (rhs.position,rhs.id)
        }
    }
    func projectDiscussionSnapshot(projectID:Int64) -> ProjectDiscussionSnapshot? {
        projectDiscussionSnapshots[projectID]
    }
    func projectDiscussionSnapshot(project:String) -> ProjectDiscussionSnapshot? {
        guard let projectID = projectRecord(named:project)?.id else { return nil }
        return projectDiscussionSnapshot(projectID:projectID)
    }
    func projectComments(projectID:Int64,taskID:Int64? = nil,
                         includeDeleted:Bool = true) -> [ProjectComment] {
        let comments = projectDiscussionSnapshots[projectID]?.comments ?? []
        return comments.filter { comment in
            (taskID == nil || comment.taskID == taskID) && (includeDeleted || !comment.isDeleted)
        }
    }
    func projectDiscussionState(projectID:Int64,taskID:Int64? = nil) -> ProjectDiscussionState? {
        projectDiscussionStates[ProjectDiscussionScope(projectID:projectID,taskID:taskID)]
    }
    func projectDiscussionUnreadCount(projectID:Int64,taskID:Int64? = nil) -> Int {
        projectDiscussionState(projectID:projectID,taskID:taskID)?.unreadCount ?? 0
    }
    func isProjectDiscussionPending(projectID:Int64,taskID:Int64? = nil) -> Bool {
        pendingDiscussionScopes.contains(ProjectDiscussionScope(projectID:projectID,taskID:taskID))
    }
    func isAnyProjectDiscussionPending(projectID:Int64) -> Bool {
        pendingDiscussionScopes.contains { $0.projectID == projectID }
    }
    func isProjectCommentPending(_ commentID:TeamEntityID) -> Bool {
        pendingDiscussionCommentIDs.contains(commentID)
    }
    func canEditProjectComment(_ comment:ProjectComment) -> Bool {
        projectCommentEditReason(comment) == nil
    }
    func projectCommentEditReason(_ comment:ProjectComment) -> String? {
        guard !comment.isDeleted else { return "Удалённый комментарий сначала нужно восстановить." }
        guard let project = projectRecords.first(where:{ $0.id == comment.projectID }) else {
            return "Проект больше не найден."
        }
        if project.isArchived { return "Архивный проект доступен только для чтения." }
        if let reason = authorizationReason(for:.editProjectContent,projectID:comment.projectID) {
            return reason
        }
        switch currentAuthorizationPrincipal {
        case .localAdministrator:
            return comment.authorMemberID == nil ? nil : "Изменять можно только собственные комментарии."
        case .member(let memberID):
            return comment.authorMemberID == memberID ? nil : "Изменять можно только собственные комментарии."
        }
    }
    func projectOverviewState(named project:String,
                              today:String = PlannerClock.day()) -> ProjectOverviewState {
        let record = projectRecord(named:project)
        let summary = record == nil ? ProjectSummary(
            name:project,activeCount:0,completedCount:0,archivedCount:0,remainingMinutes:0
        ) : projectSummary(named:project)
        let planning = projectPlanning(named:project)
        let projectActionableTasks = activeTasks.filter { $0.project == project }
        let readyTasks = projectActionableTasks.filter {
            dayPlanExclusionReason(for:$0,day:today) == nil
        }
        return ProjectOverviewState(
            projectName:project,
            project:record,
            summary:summary,
            stages:planning?.stages ?? [],
            notes:planning?.notes ?? [],
            materials:materials(in:project),
            tasks:tasks,
            taskPlanning:planning?.task_planning ?? [],
            actionableTasks:projectActionableTasks,
            readyTasks:readyTasks,
            teamDirectory:teamDirectory
        )
    }

    // MARK: - Local team directory

    var currentAuthorizationPrincipalTitle:String {
        switch currentAuthorizationPrincipal {
        case .localAdministrator:return "Локальный администратор этого Mac"
        case .member(let memberID):
            guard let member = teamMember(id:memberID) else { return "Участник больше недоступен" }
            return member.isActive ? member.displayName : "\(member.displayName) · деактивирован"
        }
    }

    var canSwitchAuthorizationPrincipal:Bool {
        dataReady && pendingStoreMutations == 0 && pendingFileOperations == 0 &&
            materialResolutionTasks.isEmpty && !isSavingTask && !isSavingProject &&
            !isSavingPlan && !isChatBusy && !isOpeningStore && !isReloading &&
            editor == nil && openProjectEditorIDs.isEmpty &&
            recoveryActivity == .idle && recoveryPreview == nil && recoveryReport == nil &&
            projectArchiveActivity == .idle && projectArchivePreview == nil &&
            projectArchiveReport == nil
    }

    func setCurrentAuthorizationPrincipal(_ principal:ProjectAuthorizationPrincipal) async throws {
        guard dataReady,let store,let databaseIdentifier = authorizationDatabaseIdentifier else {
            throw PlannerError.storage("Дождись завершения открытия локальных данных.")
        }
        guard canSwitchAuthorizationPrincipal else {
            throw PlannerError.invalid(
                "Дождись завершения текущего сохранения, проверки файла или восстановления данных."
            )
        }
        let session = storeSession
        let day = selectedDay
        let switched = try await storeWorker.switchAuthorizationPrincipal(
            session:session,store:store,principal:principal,day:day,loader:snapshotLoader
        )
        guard storeSession == session,self.store === store else { throw CancellationError() }
        authorizationSelections.save(switched.principal,databaseIdentifier:databaseIdentifier)
        currentAuthorizationPrincipal = switched.principal
        apply(switched.snapshot,day:day,resetForm:false)
        notify("Локальная роль переключена: \(currentAuthorizationPrincipalTitle)")
    }

    func authorizationDecision(
        for action:ProjectAuthorizationAction,projectID:Int64? = nil
    ) -> ProjectAuthorizationDecision {
        // A failed startup deliberately has no open store, but the local
        // administrator must still be able to inspect and restore a verified
        // SQLite backup. Member roles are database-backed and therefore cannot
        // be asserted while that database is unavailable.
        if store == nil,action == .manageWorkspaceData {
            let allowed = currentAuthorizationPrincipal == .localAdministrator
            return ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
                isAllowed:allowed,
                reasonCode:allowed ? nil : .administratorRequired,
                reason:allowed ? nil :
                    "Восстановление без открытой базы доступно только локальному администратору."
            )
        }
        guard let store,dataReady else {
            return ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
                isAllowed:false,reason:"Данные сейчас доступны только для восстановления."
            )
        }
        do { return try store.authorizationDecision(for:action,projectID:projectID) }
        catch {
            return ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
                isAllowed:false,reason:error.localizedDescription
            )
        }
    }

    func can(_ action:ProjectAuthorizationAction,projectID:Int64? = nil) -> Bool {
        authorizationDecision(for:action,projectID:projectID).isAllowed
    }

    func authorizationReason(
        for action:ProjectAuthorizationAction,projectID:Int64? = nil
    ) -> String? {
        let decision = authorizationDecision(for:action,projectID:projectID)
        return decision.isAllowed ? nil : decision.reason ?? "Недостаточно прав для выполнения действия."
    }

    func authorizationRole(in projectID:Int64) -> ProjectMembershipRole? {
        authorizationDecision(for:.viewProject,projectID:projectID).role
    }

    func authorizationRoleTitle(in projectID:Int64) -> String {
        if currentAuthorizationPrincipal == .localAdministrator { return "Администратор Mac" }
        guard let role = authorizationRole(in:projectID) else { return "Без роли" }
        switch role {
        case .owner:return "Владелец"
        case .manager:return "Руководитель"
        case .member:return "Участник"
        case .viewer:return "Наблюдатель"
        }
    }

    func isAuthorizationReadOnly(projectID:Int64) -> Bool {
        guard currentAuthorizationPrincipal != .localAdministrator else { return false }
        let decision = authorizationDecision(for:.editProjectContent,projectID:projectID)
        return !decision.isAllowed && (
            decision.role == .viewer || decision.reasonCode == .membershipMissing ||
            decision.reasonCode == .membershipInactive || decision.reasonCode == .actorInactive ||
            decision.reasonCode == .actorNotFound
        )
    }

    /// Reads one stable page of the append-only activity journal under the
    /// actor that initiated the request. Keeping this hop in AppModel avoids
    /// letting SwiftUI views reach into the store directly and prevents a
    /// queued request from silently inheriting a subsequently selected actor.
    func activityLogPage(
        projectID:Int64,taskID:Int64? = nil,filter:ActivityLogFilter = ActivityLogFilter(),
        after:ActivityLogCursor? = nil,limit:Int = 50
    ) async throws -> ActivityLogPage {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        let result = try await storeWorker.read(session:session) {
            try store.withAuthorizationPrincipal(principal) {
                try store.activityLog(
                    projectID:projectID,taskID:taskID,filter:filter,after:after,limit:limit
                )
            }
        }
        try Task.checkCancellation()
        guard storeSession == session,self.store === store else { throw CancellationError() }
        return result
    }

    func teamMember(id:TeamEntityID) -> TeamMember? {
        teamDirectory.members.first { $0.id == id }
    }
    var primaryTeamWorkspaceID:TeamEntityID? {
        teamDirectory.workspaces.filter { !$0.metadata.isArchived }.min {
            if $0.metadata.createdAt != $1.metadata.createdAt {
                return $0.metadata.createdAt < $1.metadata.createdAt
            }
            return $0.id < $1.id
        }?.id
    }
    func workspaceTeamMembers(includeInactive:Bool = false) -> [TeamMember] {
        let workspaceID = primaryTeamWorkspaceID
        return teamDirectory.members.filter {
            (workspaceID == nil || $0.workspaceID == workspaceID) &&
                (includeInactive || $0.isActive)
        }.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
    func teamMemberships(in projectID:Int64,includeArchived:Bool = false) -> [ProjectMembership] {
        teamDirectory.memberships.filter {
            $0.projectID == projectID && (includeArchived || !$0.metadata.isArchived)
        }.sorted {
            if $0.role != $1.role { return teamRoleSortIndex($0.role) < teamRoleSortIndex($1.role) }
            let left = teamMember(id:$0.memberID)?.displayName ?? ""
            let right = teamMember(id:$1.memberID)?.displayName ?? ""
            let order = left.localizedStandardCompare(right)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
    func teamMemberships(in project:String,includeArchived:Bool = false) -> [ProjectMembership] {
        guard let projectID = projectRecord(named:project)?.id else { return [] }
        return teamMemberships(in:projectID,includeArchived:includeArchived)
    }
    func teamMembers(in projectID:Int64,includeInactive:Bool = false) -> [TeamMember] {
        let memberships = teamMemberships(in:projectID,includeArchived:includeInactive)
        let identifiers = Set(memberships.map(\.memberID))
        return teamDirectory.members.filter {
            identifiers.contains($0.id) && (includeInactive || $0.isActive)
        }.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
    func teamMembers(in project:String,includeInactive:Bool = false) -> [TeamMember] {
        guard let projectID = projectRecord(named:project)?.id else { return [] }
        return teamMembers(in:projectID,includeInactive:includeInactive)
    }
    func projectTeamOwner(projectID:Int64) -> TeamMember? {
        if let ownerID = activeTeamAssignments(
            projectID:projectID,targetKind:.project,targetID:projectID,
            responsibility:.projectOwner
        ).first?.memberID {
            return teamMember(id:ownerID)
        }
        return teamMemberships(in:projectID).first(where:{ $0.role == .owner })
            .flatMap { teamMember(id:$0.memberID) }
    }
    func stageTeamOwner(stageID:Int64) -> TeamMember? {
        activeTeamAssignments(targetKind:.stage,targetID:stageID,responsibility:.stageOwner)
            .first.flatMap { teamMember(id:$0.memberID) }
    }
    func noteTeamOwner(noteID:Int64) -> TeamMember? {
        activeTeamAssignments(targetKind:.note,targetID:noteID,responsibility:.noteOwner)
            .first.flatMap { teamMember(id:$0.memberID) }
    }
    func meetingTeamParticipants(noteID:Int64) -> [TeamMember] {
        activeTeamAssignments(
            targetKind:.note,targetID:noteID,responsibility:.meetingParticipant
        ).compactMap { teamMember(id:$0.memberID) }
    }
    func taskTeamAssignment(taskID:Int64) -> TaskTeamAssignment {
        let assignments = activeTeamAssignments(targetKind:.task,targetID:taskID)
        return TaskTeamAssignment(
            primaryAssigneeID:assignments.first(where:{ $0.responsibility == .primaryAssignee })?.memberID,
            collaboratorIDs:assignments.filter { $0.responsibility == .collaborator }.map(\.memberID).sorted(),
            watcherIDs:assignments.filter { $0.responsibility == .watcher }.map(\.memberID).sorted()
        )
    }
    func hasTaskTeamAssignmentHistory(taskID:Int64) -> Bool {
        hasTeamAssignmentHistory(
            targetKind:.task,targetID:taskID,
            responsibilities:[.primaryAssignee,.collaborator,.watcher]
        )
    }
    func hasTeamAssignmentHistory(targetKind:TeamAssignmentTargetKind,targetID:Int64,
                                  responsibilities:Set<TeamResponsibilityKind>) -> Bool {
        teamDirectory.assignments.contains {
            $0.targetKind == targetKind && $0.targetID == targetID &&
            responsibilities.contains($0.responsibility)
        }
    }
    func teamMemberImpact(_ memberID:TeamEntityID) -> TeamMemberImpact {
        let operationalProjectIDs = Set(
            projectRecords.lazy.filter { !$0.isArchived }.map(\.id)
        )
        let assignments = teamDirectory.assignments.filter {
            $0.memberID == memberID && $0.isActive &&
            operationalProjectIDs.contains($0.projectID)
        }
        func count(_ kind:TeamResponsibilityKind) -> Int {
            assignments.filter { $0.responsibility == kind }.count
        }
        return TeamMemberImpact(
            memberID:memberID,
            activeProjectIDs:Array(Set(assignments.map(\.projectID))),
            projectOwnerCount:count(.projectOwner),stageOwnerCount:count(.stageOwner),
            primaryAssigneeCount:count(.primaryAssignee),collaboratorCount:count(.collaborator),
            watcherCount:count(.watcher),noteOwnerCount:count(.noteOwner),
            meetingParticipantCount:count(.meetingParticipant)
        )
    }
    private func activeTeamAssignments(
        projectID:Int64? = nil,targetKind:TeamAssignmentTargetKind? = nil,
        targetID:Int64? = nil,responsibility:TeamResponsibilityKind? = nil
    ) -> [ProjectTeamAssignment] {
        teamDirectory.assignments.filter {
            $0.isActive && (projectID == nil || $0.projectID == projectID) &&
            (targetKind == nil || $0.targetKind == targetKind) &&
            (targetID == nil || $0.targetID == targetID) &&
            (responsibility == nil || $0.responsibility == responsibility)
        }.sorted { $0.id < $1.id }
    }
    private func teamRoleSortIndex(_ role:ProjectMembershipRole) -> Int {
        switch role { case .owner:return 0; case .manager:return 1; case .member:return 2; case .viewer:return 3 }
    }
    func planning(for task:PlannerTask) -> TaskPlanning? {
        guard let current = self.task(id:task.id),
              let projectID = projectRecord(named:current.project)?.id else { return nil }
        if let saved = projectPlannings.first(where:{ $0.project.id == projectID })?
            .task_planning.first(where:{ $0.task_id == current.id }) {
            return saved
        }
        // A freshly-created or legacy task can briefly exist before its next
        // snapshot. This neutral value keeps the UI truthful and writable.
        return TaskPlanning(task_id:current.id,project_id:projectID,due_date:current.due_date)
    }
    /// Subtasks inherit their parent's stage for project views until the user
    /// explicitly assigns the subtask elsewhere. The inherited value is not
    /// persisted, so changing the parent never rewrites child records.
    func effectiveStageID(for task:PlannerTask) -> Int64? {
        if let stageID = planning(for:task)?.stage_id { return stageID }
        guard let parent = parent(of:task) else { return nil }
        return planning(for:parent)?.stage_id
    }
    func planningInterval(for task:PlannerTask) -> ProjectTaskInterval {
        let current = self.task(id:task.id) ?? task
        let planning = self.planning(for:current)
        return ProjectTaskInterval(
            taskID:current.id,
            startDate:planning?.start_date ?? "",
            dueDate:planning?.due_date ?? current.due_date,
            scheduleMode:planning?.schedule_mode ?? .automatic
        )
    }
    func dependencies(for task:PlannerTask) -> [TaskDependency] {
        guard let current = self.task(id:task.id),
              let projectID = projectRecord(named:current.project)?.id else { return [] }
        return projectPlannings.first { $0.project.id == projectID }?.dependencies
            .filter { $0.task_id == current.id } ?? []
    }
    func predecessors(of task:PlannerTask) -> [PlannerTask] {
        let byID = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,$0) })
        return (planning(for:task)?.predecessor_ids ?? dependencies(for:task).map(\.predecessor_task_id))
            .compactMap { byID[$0] }
    }
    func successors(of task:PlannerTask) -> [PlannerTask] {
        guard let current = self.task(id:task.id),
              let planning = projectPlanning(named:current.project) else { return [] }
        let ids = planning.dependencies.filter { $0.predecessor_task_id == current.id }.map(\.task_id)
        let byID = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,$0) })
        return ids.compactMap { byID[$0] }
    }
    func blockedState(for task:PlannerTask) -> ProjectTaskBlockedState {
        guard let planning = planning(for:task) else { return .unblocked }
        let reason = planning.manual_block_reason.trimmingCharacters(in:.whitespacesAndNewlines)
        let byID = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,$0) })
        let blocking = Array(Set(planning.predecessor_ids.filter { byID[$0]?.status != "done" })).sorted()
        switch (reason.isEmpty,blocking.isEmpty) {
        case (true,true):return .unblocked
        case (false,true):return .manual(reason:reason)
        case (true,false):return .dependencies(predecessorIDs:blocking)
        case (false,false):return .manualAndDependencies(reason:reason,predecessorIDs:blocking)
        }
    }
    /// Mirrors the store's day-plan eligibility rules so project summaries do
    /// not call a backlog item, milestone, paused stage, or future task the
    /// "next" actionable task.
    func dayPlanExclusionReason(for task:PlannerTask,day:String = PlannerClock.day()) -> String? {
        guard let current = self.task(id:task.id) else { return "Задача больше недоступна." }
        guard current.status == "todo" else {
            return current.status == "done" ? "Задача уже завершена." : "Задача находится в архиве."
        }
        if let project = projectRecord(named:current.project) {
            if project.isArchived { return "Проект находится в архиве." }
            switch project.state {
            case .active:break
            case .planned:return "Проект ещё не переведён в работу."
            case .paused:return "Проект находится на паузе."
            case .completed:return "Проект завершён."
            }
        }
        if current.parent_task_id == nil,!subtasks(of:current,includeArchived:false).isEmpty {
            return "В план дня попадают её незавершённые подзадачи."
        }
        if hasArchivedAncestor(current) { return "Родительская задача находится в архиве." }
        let planning = self.planning(for:current)
        if let reason = planning?.manual_block_reason.trimmingCharacters(in:.whitespacesAndNewlines),!reason.isEmpty {
            return "Ручная блокировка: \(reason)"
        }
        if let start = planning?.start_date,!start.isEmpty,start > day {
            return "Работа начинается \(start)."
        }
        switch planning?.state ?? .automatic {
        case .backlog:return "Рабочее состояние — бэклог."
        case .paused:return "Рабочее состояние — на паузе."
        case .automatic,.ready,.in_progress,.review,.testing:break
        }
        if planning?.schedule_mode == .milestone {
            return "Контрольная точка не является блоком работы."
        }
        if let stageID = effectiveStageID(for:current),
           let stage = stages(in:current.project).first(where:{ $0.id == stageID }) {
            switch stage.state {
            case .automatic,.active:break
            case .planned:return "Этап «\(stage.name)» ещё запланирован."
            case .paused:return "Этап «\(stage.name)» на паузе."
            case .completed:return "Этап «\(stage.name)» завершён."
            case .skipped:return "Этап «\(stage.name)» пропущен."
            }
        }
        let unfinished = predecessors(of:current).filter { $0.status != "done" }
        if unfinished.count == 1,let predecessor = unfinished.first {
            return "Ожидает завершения «\(predecessor.title)»."
        }
        if !unfinished.isEmpty { return "Ожидает завершения \(unfinished.count) связанных задач." }
        return nil
    }
    func dependencyCandidates(for task:PlannerTask) -> [PlannerTask] {
        guard let current = self.task(id:task.id),
              let snapshot = projectPlanning(named:current.project) else { return [] }
        let existing = Set(planning(for:current)?.predecessor_ids ?? [])
        return snapshot.tasks.filter { candidate in
            !existing.contains(candidate.id) && candidate.id != current.id &&
                !tasksAreInSameHierarchyBranch(current,candidate) &&
                !projectDependencyWouldCreateCycle(taskID:current.id,predecessorID:candidate.id,
                                                   dependencies:snapshot.dependencies)
        }
    }
    func availablePredecessors(for task:PlannerTask) -> [PlannerTask] {
        dependencyCandidates(for:task)
    }
    func canAddDependency(predecessor:PlannerTask,successor:PlannerTask) -> Bool {
        guard let currentPredecessor = task(id:predecessor.id),let currentSuccessor = task(id:successor.id),
              currentPredecessor.project == currentSuccessor.project,
              let snapshot = projectPlanning(named:currentSuccessor.project) else { return false }
        return !dependencies(for:currentSuccessor).contains(where:{
            $0.predecessor_task_id == currentPredecessor.id
        }) && !tasksAreInSameHierarchyBranch(currentPredecessor,currentSuccessor) &&
            !projectDependencyWouldCreateCycle(
            taskID:currentSuccessor.id,predecessorID:currentPredecessor.id,
            dependencies:snapshot.dependencies
        )
    }
    private func tasksAreInSameHierarchyBranch(_ lhs:PlannerTask,_ rhs:PlannerTask) -> Bool {
        lhs.parent_task_id == rhs.id || rhs.parent_task_id == lhs.id
    }
    func isPlanningPending(project:String) -> Bool {
        guard let id = projectRecord(named:project)?.id else { return false }
        return pendingPlanningProjectIDs.contains(id)
    }
    func isPlanningPending(task:PlannerTask) -> Bool {
        pendingPlanningTaskIDs.contains(task.id) || isPlanningPending(project:task.project)
    }
    func isProjectNotePending(_ note:ProjectNote) -> Bool {
        pendingProjectNoteIDs.contains(note.id) ||
            pendingPlanningProjectIDs.contains(note.project_id)
    }
    func projectNotesPending(in project:String) -> Bool {
        guard let id = projectRecord(named:project)?.id else { return false }
        return pendingPlanningProjectIDs.contains(id)
    }
    func canMutatePlanning(project:String) -> Bool {
        guard let record = projectRecord(named:project) else { return false }
        return dataReady && !record.isArchived &&
            can(.editTaskPlanning,projectID:record.id) && !isPlanningPending(project:project)
    }
    func canEditProjectContent(project:String) -> Bool {
        guard let record = projectRecord(named:project) else { return false }
        return dataReady && !record.isArchived &&
            can(.editProjectContent,projectID:record.id) && !isPlanningPending(project:project)
    }
    func canMutatePlanning(project:String,taskIDs:Set<Int64>) -> Bool {
        canMutatePlanning(project:project) &&
            taskIDs.isDisjoint(with:pendingPlanningTaskIDs) &&
            taskIDs.isDisjoint(with:pendingTaskMutationIDs)
    }
    func canMutatePlanning(task:PlannerTask) -> Bool {
        guard self.task(id:task.id) != nil,
              let projectID = projectRecord(named:task.project)?.id else { return false }
        return can(.editProjectTasks,projectID:projectID) &&
            can(.editTaskPlanning,projectID:projectID) &&
            canMutatePlanning(project:task.project,taskIDs:[task.id])
    }
    func taskMutationAuthorizationReason(_ task:PlannerTask) -> String? {
        guard let project = projectRecord(named:task.project) else { return "Проект задачи больше не найден." }
        if project.isArchived { return "Сначала восстанови проект из архива, затем изменяй задачу." }
        return authorizationReason(for:.editProjectTasks,projectID:project.id) ??
            authorizationReason(for:.editTaskPlanning,projectID:project.id)
    }

    func task(id:Int64) -> PlannerTask? { tasks.first { $0.id == id } }
    func parent(of task:PlannerTask) -> PlannerTask? {
        guard let parentID = task.parent_task_id else { return nil }
        return self.task(id:parentID)
    }
    func subtasks(of task:PlannerTask,includeArchived:Bool = false) -> [PlannerTask] {
        tasks.filter { child in
            child.parent_task_id == task.id && (includeArchived || child.status != "archived")
        }.sorted { lhs,rhs in
            let left = lhs.subtask_position ?? Int64.max
            let right = rhs.subtask_position ?? Int64.max
            return left == right ? lhs.id < rhs.id : left < right
        }
    }
    func archivedSubtasks(of task:PlannerTask) -> [PlannerTask] {
        tasks.filter { $0.parent_task_id == task.id && $0.status == "archived" }
            .sorted { ($0.subtask_position ?? Int64.max,$0.id) < ($1.subtask_position ?? Int64.max,$1.id) }
    }
    func subtaskProgress(of task:PlannerTask) -> TaskProgress {
        let children = subtasks(of:task)
        return TaskProgress(completed:children.filter { $0.status == "done" }.count,total:children.count)
    }
    func isTaskMutationPending(_ task:PlannerTask) -> Bool {
        pendingTaskMutationIDs.contains(task.id) || pendingPlanningTaskIDs.contains(task.id)
    }
    func isTaskFamilyMutationPending(_ task:PlannerTask) -> Bool {
        let family = familyTaskIDs(for:task)
        return !family.isDisjoint(with:pendingTaskMutationIDs) ||
            !family.isDisjoint(with:pendingPlanningTaskIDs)
    }
    private func familyTaskIDs(for task:PlannerTask) -> Set<Int64> {
        let root = parent(of:task) ?? task
        return Set([root.id] + tasks.filter { $0.parent_task_id == root.id }.map(\.id))
    }
    private func hasArchivedAncestor(_ task:PlannerTask) -> Bool {
        guard let parent = parent(of:task) else { return false }
        return parent.status == "archived"
    }
    private func requireActiveProject(for task:PlannerTask) -> Bool {
        guard projectRecord(named:task.project)?.isArchived != true else {
            alert = AppAlert(message:"Сначала восстанови проект из архива.")
            return false
        }
        return true
    }
    var terminationState:PlannerTerminationState {
        PlannerTerminationState(
            // Keep termination fail-safe even if SwiftUI has not delivered the
            // editor's latest dirty-state callback yet. An open editor is cheap
            // to confirm; losing its local state is not.
            hasUnsavedTaskEditorChanges:hasUnsavedTaskEditorChanges || editor != nil,
            hasUnsavedProjectEditorChanges:hasUnsavedProjectEditorChanges,
            hasUnsentChatText:!composer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
            isOpeningStore:isOpeningStore,
            isSavingTask:isSavingTask,
            isSavingPlan:isSavingPlan,
            isChatBusy:isChatBusy,
            hasPendingStoreMutation:pendingStoreMutations > 0,
            hasPendingFileOperation:pendingFileOperations > 0,
            isDataRecoveryActive:recoveryActivity.isBusy
        )
    }
    func updateTaskEditorDirty(_ dirty:Bool,editorID:UUID) {
        if dirty {
            dirtyTaskEditorID = editorID
            hasUnsavedTaskEditorChanges = true
        } else if dirtyTaskEditorID == editorID {
            dirtyTaskEditorID = nil
            hasUnsavedTaskEditorChanges = false
        }
    }
    func taskEditorDidDisappear(editorID:UUID) {
        guard dirtyTaskEditorID == editorID else { return }
        dirtyTaskEditorID = nil
        hasUnsavedTaskEditorChanges = false
    }
    func updateProjectEditorDirty(_ dirty:Bool,editorID:UUID) {
        openProjectEditorIDs.insert(editorID)
        if dirty { dirtyProjectEditorIDs.insert(editorID) }
        else { dirtyProjectEditorIDs.remove(editorID) }
        hasUnsavedProjectEditorChanges = !dirtyProjectEditorIDs.isEmpty
    }
    func projectEditorDidDisappear(editorID:UUID) {
        openProjectEditorIDs.remove(editorID)
        dirtyProjectEditorIDs.remove(editorID)
        hasUnsavedProjectEditorChanges = !dirtyProjectEditorIDs.isEmpty
    }
    func showTasks() {
        pendingProjectContentRoute = nil
        resetTaskFilters()
        page = .tasks
    }
    func selectTaskStatus(_ status:TaskExecutionStatus) {
        taskStatus = status
        if status != .archived,!projectFilter.isEmpty,
           projectRecord(named:projectFilter)?.isArchived == true {
            projectFilter = ""
        }
    }
    func resetTaskFilters() {
        taskStatus = .inProgress
        projectFilter = ""
        search = ""
        taskAssigneeFilter = .all
        taskWatcherFilter = .all
    }
    private func reconcileTaskTeamFilters() {
        let available = Set(workspaceTeamMembers().map(\.id))
        if case .member(let id) = taskAssigneeFilter,!available.contains(id) {
            taskAssigneeFilter = .all
        }
        if case .member(let id) = taskWatcherFilter,!available.contains(id) {
            taskWatcherFilter = .all
        }
    }
    func showProjects() {
        pendingProjectContentRoute = nil
        projectPath = []
        page = .projects
    }
    func showProject(_ project:String) {
        // A pre-v3/partially loaded snapshot can still expose a project only
        // through its tasks. Keep that legacy route usable while persisted
        // project records (including archived ones) remain the source of truth
        // whenever they are available.
        guard projectRecord(named:project) != nil || tasks.contains(where:{ $0.project == project }) else {
            return
        }
        pendingProjectContentRoute = nil
        projectPath = [.project(project)]
        page = .projects
    }
    func showTaskDetails(_ task:PlannerTask) {
        guard let current = tasks.first(where:{ $0.id == task.id }) else { return }
        pendingProjectContentRoute = nil
        var path:[ProjectRoute] = [.project(current.project)]
        if let parent = parent(of:current) { path.append(.task(parent.id)) }
        path.append(.task(current.id))
        projectPath = path
        page = .projects
    }
    func showParentOrProject(of task:PlannerTask) {
        if let parent = parent(of:task) { showTaskDetails(parent) }
        else { showProject(task.project) }
    }
    func showArchivedTasks(in project:String) {
        guard projectRecord(named:project) != nil || tasks.contains(where:{ $0.project == project }) else { return }
        projectFilter = project
        taskStatus = .archived
        search = ""
        page = .tasks
    }
    func showTaskSearch() {
        showTasks()
        Task { @MainActor in
            await Task.yield()
            NotificationCenter.default.post(name:.focusTaskSearch,object:nil)
        }
    }
    func presentGlobalSearch() {
        guard dataReady else { return }
        showGlobalSearch = true
    }
    func makeGlobalSearchIndex() -> GlobalSearchIndex {
        GlobalSearchIndex(
            projects:projectRecords,tasks:tasks,planning:projectPlannings,
            materials:projectMaterials,
            comments:projectDiscussionSnapshots.values.flatMap(\.comments),
            teamDirectory:teamDirectory
        )
    }
    func openGlobalSearchAction(_ action:GlobalSearchActionID) {
        showGlobalSearch = false
        switch action {
        case .project(let projectID,_):
            guard let project = projectRecords.first(where:{ $0.id == projectID }) else {
                alert = AppAlert(message:"Проект больше не найден.")
                return
            }
            showProject(project.name)
        case .task(let taskID,_,_):
            guard let task = task(id:taskID) else {
                alert = AppAlert(message:"Задача больше не найдена.")
                return
            }
            showTaskDetails(task)
        case .comment(let commentID,let projectID,let taskID,_):
            guard let project = projectRecords.first(where:{ $0.id == projectID }),
                  projectDiscussionSnapshots[projectID]?.comments.contains(where:{
                      $0.id == commentID && !$0.isDeleted
                  }) == true else {
                alert = AppAlert(message:"Комментарий больше не найден или был удалён.")
                return
            }
            showProject(project.name)
            pendingProjectContentRoute = ProjectContentRoute(
                projectName:project.name,destination:.discussions,
                commentID:commentID,taskID:taskID
            )
        case .note(let noteID,let projectID,_):
            guard let project = projectRecords.first(where:{ $0.id == projectID }),
                  projectPlannings.first(where:{ $0.project.id == projectID })?
                    .notes.contains(where:{ $0.id == noteID }) == true else {
                alert = AppAlert(message:"Заметка больше не найдена.")
                return
            }
            showProject(project.name)
            pendingProjectContentRoute = ProjectContentRoute(
                projectName:project.name,destination:.notes,entityID:noteID
            )
        case .material(let materialID,let projectID,_):
            guard let project = projectRecords.first(where:{ $0.id == projectID }),
                  projectMaterials.contains(where:{ $0.id == materialID && $0.project_id == projectID }) else {
                alert = AppAlert(message:"Материал больше не найден.")
                return
            }
            showProject(project.name)
            pendingProjectContentRoute = ProjectContentRoute(
                projectName:project.name,destination:.materials,entityID:materialID
            )
        }
    }
    func openStore() {
        guard !hasRecoveryProtectedDraft else {
            alert = AppAlert(message:
                "Сначала скопируй или закрой несохранённый текст. После этого базу можно будет безопасно открыть повторно."
            )
            return
        }
        openRequest += 1
        storeSession += 1
        let request = openRequest, session = storeSession, day = selectedDay, url = storeURL
        let factory = storeFactory, loader = snapshotLoader
        let authorizationSelections = authorizationSelections
        openTask?.cancel(); reloadTask?.cancel(); generation?.cancel(); cancelMaterialResolutions(); reloadRequest += 1
        cancelPendingPlanningMutations()
        cancelPendingDiscussionMutations()
        isOpeningStore = true; isReloading = false; startupError = nil; recoveryError = nil
        openTask = Task { [weak self] in
            do {
                guard let worker = self?.storeWorker else { return }
                await worker.beginSession(session)
                let opened = try await worker.open(
                    session:session,url:url,day:day,factory:factory,loader:loader,
                    authorizationSelections:authorizationSelections
                )
                try Task.checkCancellation()
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.isOpeningStore = false
                self.store = opened.store
                self.authorizationDatabaseIdentifier = opened.databaseIdentifier.isEmpty
                    ? nil : opened.databaseIdentifier
                self.currentAuthorizationPrincipal = opened.authorizationPrincipal
                self.backupPath = opened.backupURL?.path
                if let snapshot = opened.snapshot {
                    self.startupError = nil; self.recoveryError = nil
                    if self.selectedDay == day { self.apply(snapshot,day:day,resetForm:true) }
                    else { try self.reload(resetForm:true) }
                    self.createAutomaticBackupIfNeeded()
                    self.startAutomaticBackupLoop()
                    await self.checkHealth()
                } else {
                    self.enterRecovery(opened.snapshotError ?? "Не удалось прочитать содержимое базы.",store:opened.store)
                }
            } catch is CancellationError {
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.handleOpenFailure("Открытие локальных данных отменено.")
            } catch {
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.handleOpenFailure(error.localizedDescription)
            }
        }
    }
    func reload(resetForm:Bool = false) throws {
        guard let store else { throw PlannerError.storage("База не открыта. Проверь сообщение при запуске.") }
        guard startupError == nil else {
            throw PlannerError.storage("Для выхода из режима восстановления нажми «Повторить»: база будет полностью проверена и переоткрыта.")
        }
        guard !recoveryActivity.blocksDataAccess,recoveryPreview == nil else {
            throw PlannerError.storage("Дождись завершения восстановления данных или закрой его предварительный просмотр.")
        }
        reloadRequest += 1
        let request = reloadRequest, session = storeSession, day = selectedDay, loader = snapshotLoader
        reloadTask?.cancel()
        isReloading = true
        reloadTask = Task { [weak self] in
            do {
                guard let worker = self?.storeWorker else { return }
                let snapshot = try await worker.reload(session:session) {
                    try loader(store,day)
                }
                try Task.checkCancellation()
                guard let self, self.reloadRequest == request,
                      self.storeSession == session, self.store === store, self.selectedDay == day else { return }
                self.apply(snapshot,day:day,resetForm:resetForm)
                self.startupError = nil; self.recoveryError = nil
                self.isReloading = false; self.reloadTask = nil
            } catch is CancellationError {
                guard let self, self.reloadRequest == request,
                      self.storeSession == session, self.store === store else { return }
                self.isReloading = false; self.reloadTask = nil
            } catch {
                guard let self, self.reloadRequest == request,
                      self.storeSession == session, self.store === store else { return }
                self.enterRecovery(error.localizedDescription,store:store)
            }
        }
    }
    nonisolated static func loadSnapshot(from store:PlannerStore,day:String) throws -> StoreSnapshot {
        try Task.checkCancellation()
        let snapshot = try store.snapshot(day:day)
        try Task.checkCancellation()
        var discussions:[Int64:ProjectDiscussionSnapshot] = [:]
        for project in snapshot.projects {
            try Task.checkCancellation()
            let scope = ProjectDiscussionScope(projectID:project.id)
            let comments = try store.projectComments(projectID:project.id,includeDeleted:true)
            let state = try store.projectDiscussionState(scope:scope)
            discussions[project.id] = ProjectDiscussionSnapshot(
                projectID:project.id,comments:comments,state:state
            )
        }
        return StoreSnapshot(
            projects:snapshot.projects,
            materials:snapshot.project_materials,
            projectPlanning:snapshot.project_planning,
            tasks:snapshot.tasks,
            messages:snapshot.messages,
            plan:snapshot.day_plan,
            teamDirectory:snapshot.team_directory,
            discussions:discussions
        )
    }
    private func enterRecovery(_ message:String,store:PlannerStore) {
        generation?.cancel()
        reloadTask?.cancel()
        cancelMaterialResolutions()
        cancelPendingPlanningMutations()
        cancelPendingDiscussionMutations()
        reloadRequest += 1
        self.store = store
        if hasLoadedSuccessfulSnapshot {
            recoveryError = message
        } else {
            clearInMemorySnapshot()
            recoveryError = nil
        }
        startupError = message
        isOpeningStore = false; isReloading = false
        reloadTask = nil
    }
    private func handleOpenFailure(_ message:String) {
        isOpeningStore = false
        if hasLoadedSuccessfulSnapshot {
            recoveryError = message
        } else {
            store = nil
            backupPath = nil
            authorizationDatabaseIdentifier = nil
            currentAuthorizationPrincipal = .localAdministrator
            clearInMemorySnapshot()
            recoveryError = nil
        }
        startupError = message
    }
    private func clearInMemorySnapshot() {
        projectRecords = []; projectMaterials = []; projectPlannings = []
        projectDiscussionSnapshots = [:]; projectDiscussionStates = [:]
        projectMaterialAvailabilityByID = [:]; resolvedProjectMaterialURLs = [:]
        tasks = []; messages = []; plan = nil; teamDirectory = TeamDirectory()
    }
    @discardableResult private func enterRecoveryIfNeeded(_ error:Error,store:PlannerStore,session:Int) -> Bool {
        guard storeSession == session, self.store === store, isPersistentStoreFailure(error) else { return false }
        enterRecovery(error.localizedDescription,store:store)
        return true
    }
    private func apply(_ snapshot:StoreSnapshot,day:String,resetForm:Bool) {
        projectRecords = snapshot.projects
        projectMaterials = snapshot.materials
        projectPlannings = snapshot.projectPlanning
        projectDiscussionSnapshots = snapshot.discussions
        projectDiscussionStates = Dictionary(uniqueKeysWithValues:
            snapshot.discussions.values.map { ($0.state.scope,$0.state) }
        )
        tasks = snapshot.tasks; messages = snapshot.messages; plan = snapshot.plan
        teamDirectory = snapshot.teamDirectory
        reconcileTaskTeamFilters()
        if resetForm, let plan = snapshot.plan { planSettings = plan.settings }
        planSettings.day = day
        if !projectFilter.isEmpty,
           projectRecord(named:projectFilter) == nil,
           !tasks.contains(where:{ $0.project == projectFilter }) {
            projectFilter = ""
        }
        if let selected = projectArchiveExportProjectID,
           !snapshot.projects.contains(where:{ $0.id == selected }) {
            projectArchiveExportProjectID = nil
        }
        if projectArchiveExportProjectID == nil {
            projectArchiveExportProjectID = snapshot.projects.sorted {
                projectNameComesBefore($0.name,$1.name)
            }.first?.id
        }
        reconcileProjectPath()
        beginMaterialAvailabilityRefresh()
        if !didStartImportedMaterialScavenge {
            didStartImportedMaterialScavenge = true
            let root = importedProjectMaterialsDirectory
            let candidates = recoveryCandidateDirectory
            let referenced = Set(snapshot.materials.map(\.last_known_path))
            Task.detached(priority:.utility) {
                PortableProjectArchiveFiles.scavengeManagedImports(
                    at:root,referencedMaterialPaths:referenced
                )
                LiveRecoverySourceFiles.discardStaleCandidates(in:candidates)
            }
        }
        hasLoadedSuccessfulSnapshot = true
    }
    private func cancelPendingPlanningMutations() {
        let count = planningMutationTokens.count
        planningMutationTokens.removeAll()
        pendingPlanningProjectIDs.removeAll()
        pendingPlanningTaskIDs.removeAll()
        pendingProjectNoteIDs.removeAll()
        pendingStoreMutations = max(0,pendingStoreMutations-count)
    }
    private func cancelPendingDiscussionMutations() {
        let count = discussionMutationTokens.count
        discussionMutationTokens.removeAll()
        pendingDiscussionScopes.removeAll()
        pendingDiscussionCommentIDs.removeAll()
        pendingStoreMutations = max(0,pendingStoreMutations-count)
    }
    private func cancelMaterialResolutions() {
        for task in materialResolutionTasks.values { task.cancel() }
        materialResolutionTasks.removeAll()
        for id in materialResolutionGeneration.keys {
            materialResolutionGeneration[id,default:0] += 1
        }
    }
    private func beginMaterialAvailabilityRefresh() {
        // A task/plan reload must not cancel a user-initiated Open/Reveal action.
        for (id,task) in Array(materialResolutionTasks) where !pendingProjectMaterialIDs.contains(id) {
            task.cancel()
            materialResolutionTasks[id] = nil
            materialResolutionGeneration[id,default:0] += 1
        }
        let currentIDs = Set(projectMaterials.map(\.id))
        projectMaterialAvailabilityByID = projectMaterialAvailabilityByID.filter { currentIDs.contains($0.key) }
        resolvedProjectMaterialURLs = resolvedProjectMaterialURLs.filter { currentIDs.contains($0.key) }
        for material in projectMaterials where !pendingProjectMaterialIDs.contains(material.id) {
            startProjectMaterialResolution(material,action:nil,countsAsFileOperation:false)
        }
    }
    private enum MaterialResolvedAction { case open, reveal }
    private func materialUnavailableMessage(_ availability:ProjectMaterialAvailability) -> String {
        switch availability {
        case .checking:return "Файл ещё проверяется."
        case .available:return ""
        case .missing:return "Файл «не найден». Выбери его заново, чтобы обновить связь с проектом."
        case .permissionDenied:return "Нет доступа к файлу. Проверь права или выбери его заново."
        case .invalidBookmark:return "Сохранённая ссылка на файл повреждена. Выбери файл заново."
        }
    }
    private func mergeProjectMaterials(_ changed:[ProjectMaterial]) {
        guard !changed.isEmpty else { return }
        let changedIDs = Set(changed.map(\.id))
        projectMaterials.removeAll { changedIDs.contains($0.id) }
        projectMaterials.append(contentsOf:changed)
        projectMaterials.sort {
            if $0.project_id != $1.project_id { return $0.project_id < $1.project_id }
            return ($0.position,$0.id) < ($1.position,$1.id)
        }
    }
    private func startProjectMaterialResolution(_ material:ProjectMaterial,
                                                action:MaterialResolvedAction?,
                                                countsAsFileOperation:Bool = true) {
        guard startupError == nil,!isOpeningStore,let store else { return }
        if action != nil { guard dataReady else { return } }
        guard projectMaterials.contains(where:{ $0.id == material.id }) else { return }
        if action != nil, pendingProjectMaterialIDs.contains(material.id) { return }
        materialResolutionTasks[material.id]?.cancel()
        materialResolutionGeneration[material.id,default:0] += 1
        let generation = materialResolutionGeneration[material.id] ?? 0
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        let fileClient = materialFileClient
        projectMaterialAvailabilityByID[material.id] = .checking
        resolvedProjectMaterialURLs[material.id] = nil
        if countsAsFileOperation {
            pendingFileOperations += 1
            pendingProjectMaterialIDs.insert(material.id)
        }
        let operation = Task { [weak self] in
            guard let self else { return }
            defer {
                if countsAsFileOperation {
                    self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                    self.pendingProjectMaterialIDs.remove(material.id)
                }
                if self.materialResolutionGeneration[material.id] == generation {
                    self.materialResolutionTasks[material.id] = nil
                }
            }
            let resolution = await Task.detached(priority:.utility) {
                fileClient.resolve(material)
            }.value
            guard !Task.isCancelled,self.materialResolutionGeneration[material.id] == generation,
                  self.storeSession == session,self.store === store,
                  self.projectMaterials.contains(where:{ $0.id == material.id }) else { return }

            if let input = resolution.refreshedInput,
               self.projectRecords.first(where:{ $0.id == material.project_id })?.isArchived != true {
                do {
                    let refreshed = try await self.storeWorker.write(
                        session:session,store:store,principal:principal
                    ) {
                        try store.refreshProjectMaterial(id:material.id,input:input)
                    }
                    guard !Task.isCancelled,self.materialResolutionGeneration[material.id] == generation,
                          self.storeSession == session,self.store === store else { return }
                    self.mergeProjectMaterials([refreshed])
                } catch is CancellationError {
                    return
                } catch {
                    guard self.storeSession == session,self.store === store else { return }
                    // The project may have been archived while the bookmark was
                    // being resolved. Opening the already resolved local URL is
                    // still a read-only operation, so only persistence is skipped.
                    if self.projectRecords.first(where:{ $0.id == material.project_id })?.isArchived == true {
                        // Continue below and publish the resolution.
                    } else if let plannerError = error as? PlannerError,
                              case .authorizationDenied = plannerError {
                        // A viewer may still open or reveal an existing file. The
                        // refreshed security bookmark is optional metadata, so a
                        // denied write must not turn this read-only action into a
                        // dead end.
                    } else {
                        if !self.enterRecoveryIfNeeded(error,store:store,session:session),action != nil {
                            self.alert = AppAlert(message:error.localizedDescription)
                        }
                        return
                    }
                }
            }

            guard self.materialResolutionGeneration[material.id] == generation else { return }
            self.projectMaterialAvailabilityByID[material.id] = resolution.availability
            self.resolvedProjectMaterialURLs[material.id] = resolution.url
            guard let action else { return }
            guard resolution.availability == .available,let url = resolution.url else {
                self.alert = AppAlert(message:self.materialUnavailableMessage(resolution.availability))
                return
            }
            do {
                switch action {
                case .open:try fileClient.open(url)
                case .reveal:try fileClient.reveal(url)
                }
            } catch {
                // NSWorkspace and file access errors do not indicate database
                // corruption and therefore never enter recovery mode.
                self.alert = AppAlert(message:error.localizedDescription)
            }
        }
        materialResolutionTasks[material.id] = operation
    }
    private struct PreparedProjectMaterials:Sendable {
        var inputs:[ProjectMaterialInput]
        var failures:[String]
    }
    private enum PreparedProjectMaterial:Sendable {
        case success(ProjectMaterialInput)
        case failure(String)
    }
    private nonisolated static func prepareProjectMaterials(_ urls:[URL],
                                                            using client:ProjectMaterialFileClient) -> PreparedProjectMaterials {
        var inputs:[ProjectMaterialInput] = []
        var failures:[String] = []
        var identities = Set<String>()
        for url in urls {
            do {
                let input = try client.prepare(url)
                guard identities.insert(input.file_identity).inserted else { continue }
                inputs.append(input)
            } catch {
                let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
                failures.append("\(name): \(error.localizedDescription)")
            }
        }
        return PreparedProjectMaterials(inputs:inputs,failures:failures)
    }
    private func partialFileFailureMessage(_ failures:[String],successCount:Int) -> String {
        let prefix = successCount > 0 ? "Добавлено или обновлено: \(successCount).\n" : ""
        let shown = failures.prefix(5).joined(separator:"\n")
        let remainder = failures.count > 5 ? "\nИ ещё: \(failures.count-5)." : ""
        return prefix + "Не удалось обработать: \(failures.count).\n" + shown + remainder
    }
    func chooseProjectMaterials(for project:String) {
        guard dataReady,let projectRecord = projectRecord(named:project),!projectRecord.isArchived else { return }
        if let reason = authorizationReason(for:.editProjectContent,projectID:projectRecord.id) {
            alert = AppAlert(message:reason)
            return
        }
        guard !isProjectMaterialOperationPending(project:project) else { return }
        let panel = NSOpenPanel()
        panel.title = "Добавить материалы в проект «\(project)»"
        panel.message = "Выбери один или несколько файлов. Исходные файлы останутся на своих местах."
        panel.prompt = "Добавить"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            Task { @MainActor [weak self] in self?.attachProjectFiles(panel.urls,to:project) }
        }
    }
    func attachProjectFiles(_ urls:[URL],to project:String) {
        guard !urls.isEmpty else { return }
        guard dataReady,let store else {
            alert = AppAlert(message:"Данные сейчас доступны только для восстановления.")
            return
        }
        guard let projectRecord = projectRecord(named:project) else {
            alert = AppAlert(message:"Проект больше не найден. Обнови экран и повтори добавление.")
            return
        }
        guard !projectRecord.isArchived else {
            alert = AppAlert(message:"Сначала восстанови проект из архива, затем добавляй материалы.")
            return
        }
        if let reason = authorizationReason(for:.editProjectContent,projectID:projectRecord.id) {
            alert = AppAlert(message:reason)
            return
        }
        guard !pendingProjectMaterialProjects.contains(projectRecord.id) else { return }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        let client = materialFileClient
        pendingProjectMaterialProjects.insert(projectRecord.id)
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingProjectMaterialProjects.remove(projectRecord.id)
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
            }
            let prepared = await Task.detached(priority:.userInitiated) {
                AppModel.prepareProjectMaterials(urls,using:client)
            }.value
            guard !Task.isCancelled,self.storeSession == session,self.store === store else { return }
            guard !prepared.inputs.isEmpty else {
                if !prepared.failures.isEmpty {
                    self.alert = AppAlert(message:self.partialFileFailureMessage(prepared.failures,successCount:0))
                }
                return
            }
            // Adding an already linked file is an intentional metadata refresh.
            // Cancel any older availability pass for that identity before the
            // new bookmark is queued, otherwise its stale result could overwrite
            // the user-selected URL immediately after this operation.
            let preparedIdentities = Set(prepared.inputs.map(\.file_identity))
            let existingMaterials = self.projectMaterials.filter {
                $0.project_id == projectRecord.id && preparedIdentities.contains($0.file_identity)
            }
            for material in existingMaterials {
                self.materialResolutionTasks[material.id]?.cancel()
                self.materialResolutionTasks[material.id] = nil
                self.materialResolutionGeneration[material.id,default:0] += 1
                self.resolvedProjectMaterialURLs[material.id] = nil
                self.projectMaterialAvailabilityByID[material.id] = .checking
            }
            do {
                let saved = try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) {
                    try store.addProjectMaterials(prepared.inputs,to:projectRecord.id)
                }
                guard self.storeSession == session,self.store === store else { return }
                self.mergeProjectMaterials(saved)
                for material in saved {
                    self.startProjectMaterialResolution(material,action:nil,countsAsFileOperation:false)
                }
                let count = Set(saved.map(\.id)).count
                self.notify(count == 1 ? "Материал добавлен в проект" : "Материалы добавлены: \(count)")
                if !prepared.failures.isEmpty {
                    self.alert = AppAlert(message:self.partialFileFailureMessage(prepared.failures,successCount:count))
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session,self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                    for material in existingMaterials {
                        self.startProjectMaterialResolution(material,action:nil,countsAsFileOperation:false)
                    }
                }
            }
        }
    }
    func openProjectMaterial(_ material:ProjectMaterial) {
        startProjectMaterialResolution(material,action:.open)
    }
    func revealProjectMaterial(_ material:ProjectMaterial) {
        startProjectMaterialResolution(material,action:.reveal)
    }
    func relinkProjectMaterial(_ material:ProjectMaterial) {
        guard let projectRecord = projectRecords.first(where:{ $0.id == material.project_id }),
              !projectRecord.isArchived else {
            alert = AppAlert(message:"Сначала восстанови проект из архива.")
            return
        }
        if let reason = authorizationReason(for:.editProjectContent,projectID:projectRecord.id) {
            alert = AppAlert(message:reason)
            return
        }
        guard dataReady,!pendingProjectMaterialIDs.contains(material.id) else { return }
        let panel = NSOpenPanel()
        panel.title = "Найти «\(material.display_name)» заново"
        panel.message = "Выбери этот же файл в новом месте или укажи замену для сохранённой связи."
        panel.prompt = "Связать"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        let knownURL = URL(fileURLWithPath:material.last_known_path)
        if FileManager.default.fileExists(atPath:knownURL.deletingLastPathComponent().path) {
            panel.directoryURL = knownURL.deletingLastPathComponent()
        }
        panel.begin { [weak self] response in
            guard response == .OK,let url = panel.url else { return }
            Task { @MainActor [weak self] in self?.relinkProjectMaterial(material,to:url) }
        }
    }
    func relinkProjectMaterial(_ material:ProjectMaterial,to url:URL) {
        guard projectRecords.first(where:{ $0.id == material.project_id })?.isArchived == false else {
            alert = AppAlert(message:"Сначала восстанови проект из архива.")
            return
        }
        guard dataReady,let store else { return }
        if let reason = authorizationReason(for:.editProjectContent,projectID:material.project_id) {
            alert = AppAlert(message:reason)
            return
        }
        guard projectMaterials.contains(where:{ $0.id == material.id }),
              !pendingProjectMaterialIDs.contains(material.id) else { return }
        // A background availability refresh may still hold metadata from the
        // previous bookmark. Invalidate it before the user-selected relink can
        // enter the store queue, so stale metadata can never win that race.
        materialResolutionTasks[material.id]?.cancel()
        materialResolutionTasks[material.id] = nil
        materialResolutionGeneration[material.id,default:0] += 1
        resolvedProjectMaterialURLs[material.id] = nil
        projectMaterialAvailabilityByID[material.id] = .checking
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        let client = materialFileClient
        let managedRoot = importedProjectMaterialsDirectory
        pendingProjectMaterialIDs.insert(material.id)
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingProjectMaterialIDs.remove(material.id)
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
            }
            let prepared:PreparedProjectMaterial = await Task.detached(priority:.userInitiated) {
                do { return .success(try client.prepare(url)) }
                catch { return .failure(error.localizedDescription) }
            }.value
            guard !Task.isCancelled,self.storeSession == session,self.store === store else { return }
            guard case .success(let input) = prepared else {
                if case .failure(let message) = prepared { self.alert = AppAlert(message:message) }
                self.startProjectMaterialResolution(material,action:nil,countsAsFileOperation:false)
                return
            }
            do {
                let saved = try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) {
                    let saved = try store.refreshProjectMaterial(id:material.id,input:input)
                    let oldURL = URL(fileURLWithPath:material.last_known_path).standardizedFileURL
                    let moved = saved.file_identity != material.file_identity ||
                        URL(fileURLWithPath:saved.last_known_path).standardizedFileURL != oldURL
                    if moved {
                        PortableProjectArchiveFiles.removeManagedMaterialCopy(
                            material,from:managedRoot,
                            unlessReferencedBy:try store.allProjectMaterials()
                        )
                    }
                    return saved
                }
                guard self.storeSession == session,self.store === store else { return }
                self.mergeProjectMaterials([saved])
                self.startProjectMaterialResolution(saved,action:nil,countsAsFileOperation:false)
                self.notify("Связь с файлом обновлена")
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session,self.store === store else { return }
                // File-system preparation errors returned above never reach
                // StoreWorker, so this catch only handles the Core mutation.
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                    self.startProjectMaterialResolution(material,action:nil,countsAsFileOperation:false)
                }
            }
        }
    }
    func removeProjectMaterial(_ material:ProjectMaterial) {
        guard projectRecords.first(where:{ $0.id == material.project_id })?.isArchived == false else {
            alert = AppAlert(message:"Сначала восстанови проект из архива.")
            return
        }
        guard dataReady,let store else { return }
        if let reason = authorizationReason(for:.editProjectContent,projectID:material.project_id) {
            alert = AppAlert(message:reason)
            return
        }
        guard projectMaterials.contains(where:{ $0.id == material.id }),
              !pendingProjectMaterialIDs.contains(material.id) else { return }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        let managedRoot = importedProjectMaterialsDirectory
        pendingProjectMaterialIDs.insert(material.id)
        pendingStoreMutations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingProjectMaterialIDs.remove(material.id)
                self.pendingStoreMutations = max(0,self.pendingStoreMutations-1)
            }
            do {
                let discussion:DiscussionMutationOutput<Bool> = try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) {
                    try store.removeProjectMaterial(id:material.id)
                    PortableProjectArchiveFiles.removeManagedMaterialCopy(
                        material,from:managedRoot,
                        unlessReferencedBy:try store.allProjectMaterials()
                    )
                    let comments = try store.projectComments(
                        projectID:material.project_id,includeDeleted:true
                    )
                    let state = try store.projectDiscussionState(
                        scope:ProjectDiscussionScope(projectID:material.project_id)
                    )
                    let project = try store.projectPlanning(projectID:material.project_id).project
                    return DiscussionMutationOutput(
                        value:true,comments:comments,states:[state],project:project
                    )
                }
                guard self.storeSession == session,self.store === store else { return }
                self.materialResolutionTasks[material.id]?.cancel()
                self.materialResolutionTasks[material.id] = nil
                self.materialResolutionGeneration[material.id,default:0] += 1
                self.projectMaterials.removeAll { $0.id == material.id }
                self.projectMaterialAvailabilityByID[material.id] = nil
                self.resolvedProjectMaterialURLs[material.id] = nil
                self.mergeProjectDiscussion(
                    comments:discussion.comments,
                    states:discussion.states,
                    project:discussion.project
                )
                self.notify("Материал удалён из проекта. Исходный файл сохранён")
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session,self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    func reconcileProjectPath() {
        guard !projectPath.isEmpty else { return }
        if case .task(let id) = projectPath.last {
            guard let task = tasks.first(where:{ $0.id == id }) else { projectPath = []; return }
            var corrected:[ProjectRoute] = [.project(task.project)]
            if let parent = parent(of:task) { corrected.append(.task(parent.id)) }
            corrected.append(.task(task.id))
            if projectPath != corrected { projectPath = corrected }
            return
        }
        if case .project(let project) = projectPath.last, projectRecord(named:project) == nil {
            projectPath = []
        }
    }
    func selectDate(_ date:Date) {
        selectedDate = date
        plan = nil
        planSettings.day = selectedDay
        perform { try reload(resetForm:true) }
    }
    func shiftDate(_ days:Int) {
        if let date = Calendar.current.date(byAdding:.day,value:days,to:selectedDate) { selectDate(date) }
    }
    func perform(_ body:() throws -> Void) {
        do { try body() } catch { alert = AppAlert(message:error.localizedDescription) }
    }
    func notify(_ message:String) {
        toastTask?.cancel(); toast = message
        NSAccessibility.post(element:NSApp as Any,notification:.announcementRequested,
                             userInfo:[.announcement:message,.priority:NSAccessibilityPriorityLevel.medium.rawValue])
        toastTask = Task {
            do { try await Task.sleep(nanoseconds:4_500_000_000) } catch { return }
            toast = nil
        }
    }
    func newTask(project:String? = nil) {
        guard dataReady else { return }
        let preferredProject = project ?? suggestedProjectForNewTask
        if let record = projectRecord(named:preferredProject),
           let reason = authorizationReason(for:.editProjectTasks,projectID:record.id) {
            alert = AppAlert(message:reason)
            return
        } else if projectRecord(named:preferredProject) == nil,
                  let reason = authorizationReason(for:.createProject) {
            alert = AppAlert(message:reason)
            return
        }
        guard projectRecord(named:preferredProject)?.isArchived != true else {
            alert = AppAlert(message:"Сначала восстанови проект из архива, затем добавляй в него задачи.")
            return
        }
        editor = TaskEditorItem(input:TaskInput(project:preferredProject))
    }
    @discardableResult func saveProject(
        project:PlannerProject?,input:ProjectInput,initialStages:[ProjectStageInput] = []
    ) async throws -> PlannerProject {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        if let project,projectRecords.contains(where:{ $0.id == project.id }) == false {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let project,project.isArchived {
            throw PlannerError.invalid("Сначала восстанови проект из архива, затем меняй его настройки.")
        }
        let action:ProjectAuthorizationAction = project == nil ? .createProject : .editProjectSettings
        if let reason = authorizationReason(for:action,projectID:project?.id) {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:project?.id,
                role:project.flatMap { authorizationRole(in:$0.id) },isAllowed:false,
                reason:reason
            ))
        }
        guard !isSavingProject else {
            throw PlannerError.invalid("Другой проект уже сохраняется.")
        }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        isSavingProject = true
        pendingStoreMutations += 1
        defer {
            isSavingProject = false
            pendingStoreMutations = max(0,pendingStoreMutations-1)
        }
        do {
            let changed = try await storeWorker.write(
                session:session,store:store,principal:principal
            ) {
                if let project { return try store.updateProject(id:project.id,input:input) }
                return try store.createProject(input:input,initialStages:initialStages)
            }
            guard storeSession == session,self.store === store else { throw CancellationError() }
            mergeProjectPlanning(changed)
            reconcileProjectReferences(previous:project,current:changed.project)
            showProject(changed.project.name)
            notify(project == nil ? "Проект создан" : "Настройки проекта сохранены")
            return changed.project
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    @discardableResult func setProjectArchived(_ project:PlannerProject,
                                                isArchived:Bool) async throws -> PlannerProject {
        guard dataReady,projectRecords.contains(where:{ $0.id == project.id }) else {
            throw PlannerError.invalid("Проект больше не найден.")
        }
        guard project.isArchived != isArchived else { return project }
        if let reason = authorizationReason(for:.manageProjectLifecycle,projectID:project.id) {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:.manageProjectLifecycle,principal:currentAuthorizationPrincipal,
                projectID:project.id,role:authorizationRole(in:project.id),
                isAllowed:false,reason:reason
            ))
        }
        let changed = try await mutateProjectSlice(projectID:project.id) { store in
            try store.setProjectArchived(id:project.id,isArchived:isArchived)
        }
        reconcileProjectReferences(previous:project,current:changed.project)
        if isArchived,currentProjectName == changed.project.name { showProjects() }
        notify(isArchived ? "Проект перемещён в архив" : "Проект восстановлен из архива")
        return changed.project
    }
    @discardableResult func duplicateProject(_ project:PlannerProject) async throws -> PlannerProject {
        guard dataReady,let store,
              projectRecords.contains(where:{ $0.id == project.id }) else {
            throw PlannerError.invalid("Проект больше не найден.")
        }
        guard !isSavingProject else {
            throw PlannerError.invalid("Другой проект уже сохраняется.")
        }
        if let reason = authorizationReason(for:.duplicateProject,projectID:project.id) {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:.duplicateProject,principal:currentAuthorizationPrincipal,
                projectID:project.id,role:authorizationRole(in:project.id),
                isAllowed:false,reason:reason
            ))
        }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        isSavingProject = true
        pendingStoreMutations += 1
        defer {
            isSavingProject = false
            pendingStoreMutations = max(0,pendingStoreMutations-1)
        }
        do {
            let output:ProjectDuplicateMutationOutput = try await storeWorker.write(
                session:session,store:store,principal:principal
            ) {
                let copied = try store.duplicateProject(projectID:project.id)
                let copiedProjectID = copied.planning.project.id
                return ProjectDuplicateMutationOutput(
                    value:copied,
                    directory:try store.teamDirectory(),
                    comments:try store.projectComments(
                        projectID:copiedProjectID,includeDeleted:true
                    ),
                    state:try store.projectDiscussionState(
                        scope:ProjectDiscussionScope(projectID:copiedProjectID)
                    )
                )
            }
            guard storeSession == session,self.store === store else { throw CancellationError() }
            let copied = output.value
            teamDirectory = output.directory
            reconcileTaskTeamFilters()
            mergeProjectPlanning(copied.planning)
            mergeProjectMaterials(copied.materials)
            mergeProjectDiscussion(
                comments:output.comments,states:[output.state],project:copied.planning.project
            )
            for material in copied.materials {
                startProjectMaterialResolution(
                    material,action:nil,countsAsFileOperation:false
                )
            }
            showProject(copied.importedName)
            notify("Копия проекта «\(copied.importedName)» создана")
            return copied.planning.project
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    func newSubtask(for parent:PlannerTask) {
        guard dataReady,projectRecord(named:parent.project)?.isArchived != true,
              parent.parent_task_id == nil,parent.status == "todo" else { return }
        if let projectID = projectRecord(named:parent.project)?.id,
           let reason = authorizationReason(for:.editProjectTasks,projectID:projectID) {
            alert = AppAlert(message:reason)
            return
        }
        editor = TaskEditorItem(
            parentTaskID:parent.id,
            input:TaskInput(
                project:parent.project,
                minutes:min(parent.minutes,30),
                priority:parent.priority,
                due_date:""
            )
        )
    }
    func edit(_ task:PlannerTask) {
        guard dataReady else { return }
        if let projectID = projectRecord(named:task.project)?.id,
           let reason = authorizationReason(for:.editProjectTasks,projectID:projectID) {
            alert = AppAlert(message:reason)
            return
        }
        guard projectRecord(named:task.project)?.isArchived != true else {
            alert = AppAlert(message:"Задачи архивного проекта доступны только для просмотра. Сначала восстанови проект.")
            return
        }
        let taskPlanning = planning(for:task)
        let blockingPredecessors = predecessors(of:task).filter { $0.status != "done" }
        let isBlocked = !(taskPlanning?.manual_block_reason.trimmingCharacters(in:.whitespacesAndNewlines) ?? "").isEmpty ||
            !blockingPredecessors.isEmpty
        editor = TaskEditorItem(
            taskID:task.id,parentTaskID:task.parent_task_id,input:task.input,
            executionStatus:taskExecutionStatus(
                taskStatus:task.status,
                workflowState:taskPlanning?.state ?? .automatic,
                isBlocked:isBlocked
            ),
            workflowState:taskPlanning?.state ?? .automatic,
            manualBlockReason:taskPlanning?.manual_block_reason ?? "",
            unfinishedPredecessorTitles:blockingPredecessors.map(\.title),
            activeSubtaskCount:subtasks(of:task).filter { $0.status == "todo" }.count,
            parentArchived:parent(of:task)?.status == "archived"
        )
    }
    func review(_ draft:Draft) {
        guard dataReady else { return }
        editor = TaskEditorItem(draftID:draft.id,input:draft.task)
    }
    func save(_ input:TaskInput,editor item:TaskEditorItem,
              stateChange:TaskStateChange? = nil) async throws {
        guard dataReady, let store else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        if let current = item.taskID.flatMap({ task(id:$0) }),
           projectRecord(named:current.project)?.isArchived == true {
            throw PlannerError.invalid("Сначала восстанови проект из архива, затем меняй задачу.")
        }
        if let parent = item.parentTaskID.flatMap({ task(id:$0) }),
           projectRecord(named:parent.project)?.isArchived == true {
            throw PlannerError.invalid("Сначала восстанови проект из архива, затем добавляй подзадачи.")
        }
        if projectRecord(named:input.project)?.isArchived == true {
            throw PlannerError.invalid("Нельзя сохранить задачу в архивный проект.")
        }
        if let current = item.taskID.flatMap({ task(id:$0) }),
           let sourceProjectID = projectRecord(named:current.project)?.id,
           let reason = authorizationReason(for:.editProjectTasks,projectID:sourceProjectID) {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:.editProjectTasks,principal:currentAuthorizationPrincipal,
                projectID:sourceProjectID,role:authorizationRole(in:sourceProjectID),
                isAllowed:false,reason:reason
            ))
        }
        if let projectID = projectRecord(named:input.project)?.id,
           let reason = authorizationReason(for:.editProjectTasks,projectID:projectID) {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:.editProjectTasks,principal:currentAuthorizationPrincipal,
                projectID:projectID,role:authorizationRole(in:projectID),
                isAllowed:false,reason:reason
            ))
        } else if projectRecord(named:input.project) == nil,
                  let reason = authorizationReason(for:.createProject) {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:.createProject,principal:currentAuthorizationPrincipal,
                projectID:nil,isAllowed:false,reason:reason
            ))
        }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        guard !isSavingTask else { return }
        isSavingTask = true
        defer { isSavingTask = false }
        do {
            try await storeWorker.write(session:session,store:store,principal:principal) {
                if let id = item.taskID {
                    try store.updateTask(id:id,input:input,stateChange:stateChange)
                }
                else if let parentID = item.parentTaskID { try store.addSubtask(input,to:parentID) }
                else { try store.addTask(input,draftID:item.draftID) }
            }
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
        guard self.storeSession == session, self.store === store else {
            throw PlannerError.storage("Хранилище было переоткрыто. Обнови данные и проверь задачу.")
        }
        if item.taskID == nil, item.parentTaskID == nil {
            resetTaskFilters()
        }
        editor = nil
        do { try reload() } catch { alert = AppAlert(message:"Задача сохранена, но обновить экран не удалось: \(error.localizedDescription)") }
        notify(item.parentTaskID == nil ? "Задача сохранена на этом Mac" : "Подзадача сохранена на этом Mac")
    }
    private func mutateTeam<Value:Sendable>(
        _ operation:@escaping @Sendable (PlannerStore) throws -> Value
    ) async throws -> Value {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        pendingStoreMutations += 1
        defer { pendingStoreMutations = max(0,pendingStoreMutations-1) }
        do {
            let output = try await storeWorker.write(
                session:session,store:store,principal:principal
            ) {
                let value = try operation(store)
                return TeamMutationOutput(value:value,directory:try store.teamDirectory())
            }
            guard storeSession == session,self.store === store else { throw CancellationError() }
            teamDirectory = output.directory
            reconcileTaskTeamFilters()
            return output.value
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    @discardableResult func saveTeamMember(
        existing:TeamMember?,workspaceID:TeamEntityID? = nil,input:TeamMemberInput
    ) async throws -> TeamMember {
        let saved:TeamMember = try await mutateTeam { store in
            if let existing { return try store.updateTeamMember(id:existing.id,input:input) }
            return try store.createTeamMember(workspaceID:workspaceID,input:input)
        }
        notify(existing == nil ? "Участник добавлен" : "Карточка участника сохранена")
        return saved
    }
    func setTeamMemberActive(_ member:TeamMember,isActive:Bool) async throws {
        let _:TeamMember = try await mutateTeam { store in
            try store.setTeamMemberActive(id:member.id,isActive:isActive)
        }
        notify(isActive ? "Участник восстановлен" : "Участник деактивирован")
    }
    @discardableResult func removeTeamMember(_ member:TeamMember) async throws -> TeamRemovalDecision {
        let decision:TeamRemovalDecision = try await mutateTeam { store in
            try store.removeTeamMember(id:member.id)
        }
        notify(decision == .hardDelete ? "Участник удалён" : "Участник деактивирован; история сохранена")
        return decision
    }
    @discardableResult func addProjectMember(
        projectID:Int64,memberID:TeamEntityID,role:ProjectMembershipRole = .member
    ) async throws -> ProjectMembership {
        let membership:ProjectMembership = try await mutateTeam { store in
            try store.addProjectMember(projectID:projectID,memberID:memberID,role:role)
        }
        notify("Участник добавлен в проект")
        return membership
    }
    @discardableResult func createProjectMember(
        projectID:Int64,input:TeamMemberInput,
        role:ProjectMembershipRole = .member
    ) async throws -> TeamMember {
        let output:(member:TeamMember,membership:ProjectMembership) = try await mutateTeam { store in
            try store.createProjectMember(projectID:projectID,input:input,role:role)
        }
        notify("Участник создан и добавлен в проект")
        return output.member
    }
    @discardableResult func updateProjectMembershipRole(
        projectID:Int64,memberID:TeamEntityID,role:ProjectMembershipRole
    ) async throws -> ProjectMembership {
        let membership:ProjectMembership = try await mutateTeam { store in
            try store.updateProjectMembershipRole(
                projectID:projectID,memberID:memberID,role:role
            )
        }
        notify(role == .owner ? "Руководитель проекта назначен" : "Роль участника изменена")
        return membership
    }
    @discardableResult func removeProjectMember(
        projectID:Int64,memberID:TeamEntityID
    ) async throws -> ProjectMembership {
        let membership:ProjectMembership = try await mutateTeam { store in
            try store.removeProjectMember(projectID:projectID,memberID:memberID)
        }
        notify("Участник исключён из проекта; история сохранена")
        return membership
    }
    func transferTeamMemberAssignments(
        from sourceID:TeamEntityID,to destinationID:TeamEntityID
    ) async throws {
        let _:TeamDirectory = try await mutateTeam { store in
            try store.transferTeamMemberAssignments(from:sourceID,to:destinationID)
        }
        notify("Активные назначения переданы")
    }
    @discardableResult func mergeTeamMembers(
        from sourceID:TeamEntityID,into survivorID:TeamEntityID
    ) async throws -> TeamMemberMergeResult {
        let remapAssignee = taskAssigneeFilter == .member(sourceID)
        let remapWatcher = taskWatcherFilter == .member(sourceID)
        let result:TeamMemberMergeResult = try await mutateTeam { store in
            try store.mergeTeamMembers(from:sourceID,into:survivorID)
        }
        if remapAssignee { taskAssigneeFilter = .member(survivorID) }
        if remapWatcher { taskWatcherFilter = .member(survivorID) }
        notify("Дубликат объединён; исходная карточка сохранена в истории")
        return result
    }
    func setStageTeamOwner(projectID:Int64,stageID:Int64,memberID:TeamEntityID?) async throws {
        let _:ProjectTeamAssignment? = try await mutateTeam { store in
            try store.setTeamAssignment(
                projectID:projectID,targetKind:.stage,targetID:stageID,
                responsibility:.stageOwner,memberID:memberID
            )
        }
        try reload()
        notify(memberID == nil ? "Ответственный за этап снят" : "Ответственный за этап назначен")
    }
    func setTaskTeamAssignment(
        projectID:Int64,taskID:Int64,assignment:TaskTeamAssignment
    ) async throws {
        let _:TeamDirectory = try await mutateTeam { store in
            try store.setTaskTeamAssignment(
                projectID:projectID,taskID:taskID,assignment:assignment
            )
        }
        try reload()
        notify("Команда задачи сохранена")
    }
    func setNoteTeamOwner(projectID:Int64,noteID:Int64,memberID:TeamEntityID?) async throws {
        let _:ProjectTeamAssignment? = try await mutateTeam { store in
            try store.setTeamAssignment(
                projectID:projectID,targetKind:.note,targetID:noteID,
                responsibility:.noteOwner,memberID:memberID
            )
        }
        try reload()
        notify(memberID == nil ? "Владелец заметки снят" : "Владелец заметки назначен")
    }
    func setMeetingTeamParticipants(
        projectID:Int64,noteID:Int64,memberIDs:[TeamEntityID]
    ) async throws {
        let _:[ProjectTeamAssignment] = try await mutateTeam { store in
            try store.setTeamParticipants(
                projectID:projectID,targetKind:.note,targetID:noteID,
                responsibility:.meetingParticipant,memberIDs:memberIDs
            )
        }
        try reload()
        notify("Участники встречи сохранены")
    }
    private func mutate(taskIDs:Set<Int64> = [],_ operation:@escaping @Sendable (PlannerStore) throws -> Void,successMessage:String? = nil) {
        guard dataReady, let store else { alert = AppAlert(message:"Данные сейчас доступны только для восстановления."); return }
        guard taskIDs.isDisjoint(with:pendingTaskMutationIDs),
              taskIDs.isDisjoint(with:pendingPlanningTaskIDs) else { return }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        pendingStoreMutations += 1
        pendingTaskMutationIDs.formUnion(taskIDs)
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingStoreMutations -= 1
                self.pendingTaskMutationIDs.subtract(taskIDs)
            }
            do {
                try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) { try operation(store) }
                guard self.storeSession == session, self.store === store else { return }
                try self.reload()
                if let successMessage { self.notify(successMessage) }
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session, self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    private func mergeProjectPlanning(_ changed:ProjectPlanning) {
        projectPlannings.removeAll { $0.project.id == changed.project.id }
        projectPlannings.append(changed)
        projectPlannings.sort { $0.project.id < $1.project.id }
        if let index = projectRecords.firstIndex(where:{ $0.id == changed.project.id }) {
            projectRecords[index] = changed.project
        } else {
            projectRecords.append(changed.project)
            projectRecords.sort { projectNameComesBefore($0.name,$1.name) }
        }
        let changedTasks = Dictionary(uniqueKeysWithValues:changed.tasks.map { ($0.id,$0) })
        for index in tasks.indices {
            if let updated = changedTasks[tasks[index].id] { tasks[index] = updated }
        }
        let known = Set(tasks.map(\.id))
        tasks.append(contentsOf:changed.tasks.filter { !known.contains($0.id) })
        reconcileProjectPath()
    }
    private func reconcileProjectReferences(previous:PlannerProject?,current:PlannerProject) {
        guard let previous else { return }
        let renamed = previous.name != current.name
        let schedulingChanged = previous.state != current.state || previous.isArchived != current.isArchived
        guard renamed || schedulingChanged else { return }
        if renamed {
            if projectFilter == previous.name { projectFilter = current.name }
            if planSettings.project == previous.name { planSettings.project = current.name }
        }
        if (current.state != .active || current.isArchived),planSettings.project == current.name {
            planSettings.project = ""
        }
        if let plan,
           plan.settings.project.isEmpty || plan.settings.project == previous.name ||
            plan.settings.project == current.name {
            self.plan = nil
        }
    }
    private func mergeProjectDiscussion(comments:[ProjectComment],
                                        states:[ProjectDiscussionState],
                                        project:PlannerProject) {
        for state in states { projectDiscussionStates[state.scope] = state }
        let projectScope = ProjectDiscussionScope(projectID:project.id)
        guard let projectState = projectDiscussionStates[projectScope] else { return }
        projectDiscussionSnapshots[project.id] = ProjectDiscussionSnapshot(
            projectID:project.id,comments:comments,state:projectState
        )
        if let index = projectRecords.firstIndex(where:{ $0.id == project.id }) {
            projectRecords[index] = project
        }
    }
    private func pruneProjectDiscussionStates(projectID:Int64,validTaskIDs:Set<Int64>) {
        projectDiscussionStates = projectDiscussionStates.filter { scope,_ in
            guard scope.projectID == projectID,let taskID = scope.taskID else { return true }
            return validTaskIDs.contains(taskID)
        }
    }
    @discardableResult private func mutateProjectDiscussion<Value:Sendable>(
        scope:ProjectDiscussionScope,commentIDs:Set<TeamEntityID> = [],
        _ operation:@escaping @Sendable (PlannerStore) throws -> Value
    ) async throws -> Value {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        guard projectRecords.contains(where:{ $0.id == scope.projectID }) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        guard !pendingDiscussionScopes.contains(where:{ $0.projectID == scope.projectID }),
              commentIDs.isDisjoint(with:pendingDiscussionCommentIDs) else {
            throw PlannerError.invalid("Изменение обсуждения этого проекта уже сохраняется.")
        }
        let token = UUID(),session = storeSession,principal = currentAuthorizationPrincipal
        discussionMutationTokens.insert(token)
        pendingDiscussionScopes.insert(scope)
        pendingDiscussionCommentIDs.formUnion(commentIDs)
        pendingStoreMutations += 1
        defer {
            if discussionMutationTokens.remove(token) != nil {
                pendingDiscussionScopes.remove(scope)
                pendingDiscussionCommentIDs.subtract(commentIDs)
                pendingStoreMutations = max(0,pendingStoreMutations-1)
            }
        }
        do {
            let output:DiscussionMutationOutput<Value> = try await storeWorker.write(
                session:session,store:store,principal:principal
            ) {
                let value = try operation(store)
                let comments = try store.projectComments(
                    projectID:scope.projectID,includeDeleted:true
                )
                var states = [try store.projectDiscussionState(scope:scope)]
                let projectScope = ProjectDiscussionScope(projectID:scope.projectID)
                if scope != projectScope {
                    states.append(try store.projectDiscussionState(scope:projectScope))
                }
                let project = try store.projectPlanning(projectID:scope.projectID).project
                return DiscussionMutationOutput(
                    value:value,comments:comments,states:states,project:project
                )
            }
            guard storeSession == session,self.store === store,
                  discussionMutationTokens.contains(token) else { throw CancellationError() }
            mergeProjectDiscussion(
                comments:output.comments,states:output.states,project:output.project
            )
            return output.value
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    @discardableResult private func mutateProjectSlice(
        projectID:Int64,
        taskIDs:Set<Int64> = [],
        noteIDs:Set<Int64> = [],
        _ operation:@escaping @Sendable (PlannerStore) throws -> ProjectPlanning
    ) async throws -> ProjectPlanning {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        guard projectRecords.contains(where:{ $0.id == projectID }) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        guard !pendingPlanningProjectIDs.contains(projectID),
              taskIDs.isDisjoint(with:pendingPlanningTaskIDs),
              taskIDs.isDisjoint(with:pendingTaskMutationIDs),
              noteIDs.isDisjoint(with:pendingProjectNoteIDs) else {
            throw PlannerError.invalid("Изменение этого проекта уже сохраняется.")
        }
        let token = UUID()
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        planningMutationTokens.insert(token)
        pendingPlanningProjectIDs.insert(projectID)
        pendingPlanningTaskIDs.formUnion(taskIDs)
        pendingProjectNoteIDs.formUnion(noteIDs)
        pendingStoreMutations += 1
        defer {
            if planningMutationTokens.remove(token) != nil {
                pendingPlanningProjectIDs.remove(projectID)
                pendingPlanningTaskIDs.subtract(taskIDs)
                pendingProjectNoteIDs.subtract(noteIDs)
                pendingStoreMutations = max(0,pendingStoreMutations-1)
            }
        }
        do {
            let output:DiscussionMutationOutput<ProjectPlanning> = try await storeWorker.write(
                session:session,store:store,principal:principal
            ) {
                let planning = try operation(store)
                let comments = try store.projectComments(projectID:projectID,includeDeleted:true)
                let state = try store.projectDiscussionState(
                    scope:ProjectDiscussionScope(projectID:projectID)
                )
                return DiscussionMutationOutput(
                    value:planning,comments:comments,states:[state],project:planning.project
                )
            }
            guard storeSession == session,self.store === store,
                  planningMutationTokens.contains(token) else { throw CancellationError() }
            mergeProjectPlanning(output.value)
            pruneProjectDiscussionStates(
                projectID:projectID,validTaskIDs:Set(output.value.tasks.map(\.id))
            )
            mergeProjectDiscussion(
                comments:output.comments,states:output.states,project:output.project
            )
            return output.value
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    @discardableResult private func mutateProjectTeamSlice(
        projectID:Int64,
        taskIDs:Set<Int64> = [],
        noteIDs:Set<Int64> = [],
        _ operation:@escaping @Sendable (PlannerStore) throws -> ProjectTeamEditorMutation
    ) async throws -> ProjectTeamEditorMutation {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        guard projectRecords.contains(where:{ $0.id == projectID }) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        guard !pendingPlanningProjectIDs.contains(projectID),
              taskIDs.isDisjoint(with:pendingPlanningTaskIDs),
              taskIDs.isDisjoint(with:pendingTaskMutationIDs),
              noteIDs.isDisjoint(with:pendingProjectNoteIDs) else {
            throw PlannerError.invalid("Изменение этого проекта уже сохраняется.")
        }
        let token = UUID()
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        planningMutationTokens.insert(token)
        pendingPlanningProjectIDs.insert(projectID)
        pendingPlanningTaskIDs.formUnion(taskIDs)
        pendingProjectNoteIDs.formUnion(noteIDs)
        pendingStoreMutations += 1
        defer {
            if planningMutationTokens.remove(token) != nil {
                pendingPlanningProjectIDs.remove(projectID)
                pendingPlanningTaskIDs.subtract(taskIDs)
                pendingProjectNoteIDs.subtract(noteIDs)
                pendingStoreMutations = max(0,pendingStoreMutations-1)
            }
        }
        do {
            let changed = try await storeWorker.write(
                session:session,store:store,principal:principal
            ) { try operation(store) }
            guard storeSession == session,self.store === store,
                  planningMutationTokens.contains(token) else { throw CancellationError() }
            mergeProjectPlanning(changed.planning)
            teamDirectory = changed.teamDirectory
            reconcileTaskTeamFilters()
            return changed
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    private func mutatePlanning(
        projectID:Int64,
        taskIDs:Set<Int64> = [],
        _ operation:@escaping @Sendable (PlannerStore) throws -> ProjectPlanning,
        successMessage:String? = nil
    ) {
        guard dataReady,let store else {
            alert = AppAlert(message:"Данные сейчас доступны только для восстановления.")
            return
        }
        guard projectRecords.contains(where:{ $0.id == projectID }) else {
            alert = AppAlert(message:"Проект не найден.")
            return
        }
        guard !pendingPlanningProjectIDs.contains(projectID),
              taskIDs.isDisjoint(with:pendingPlanningTaskIDs),
              taskIDs.isDisjoint(with:pendingTaskMutationIDs) else { return }
        let token = UUID()
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        planningMutationTokens.insert(token)
        pendingPlanningProjectIDs.insert(projectID)
        pendingPlanningTaskIDs.formUnion(taskIDs)
        pendingStoreMutations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.planningMutationTokens.remove(token) != nil {
                    self.pendingPlanningProjectIDs.remove(projectID)
                    self.pendingPlanningTaskIDs.subtract(taskIDs)
                    self.pendingStoreMutations = max(0,self.pendingStoreMutations-1)
                }
            }
            do {
                let output:DiscussionMutationOutput<ProjectPlanning> = try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) {
                    let planning = try operation(store)
                    let comments = try store.projectComments(projectID:projectID,includeDeleted:true)
                    let state = try store.projectDiscussionState(
                        scope:ProjectDiscussionScope(projectID:projectID)
                    )
                    return DiscussionMutationOutput(
                        value:planning,comments:comments,states:[state],project:planning.project
                    )
                }
                guard self.storeSession == session,self.store === store,
                      self.planningMutationTokens.contains(token) else { return }
                self.mergeProjectPlanning(output.value)
                self.pruneProjectDiscussionStates(
                    projectID:projectID,validTaskIDs:Set(output.value.tasks.map(\.id))
                )
                self.mergeProjectDiscussion(
                    comments:output.comments,states:output.states,project:output.project
                )
                if let successMessage { self.notify(successMessage) }
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session,self.store === store,
                      self.planningMutationTokens.contains(token) else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    @discardableResult func saveProjectStage(
        in project:String,stage:ProjectStage?,input:ProjectStageInput,at position:Int? = nil
    ) async throws -> ProjectStage {
        guard let projectRecord = projectRecord(named:project) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let stage,stage.project_id != projectRecord.id {
            throw PlannerError.invalid("Этап относится к другому проекту.")
        }
        let knownIDs = Set(stages(in:project).map(\.id))
        let changed = try await mutateProjectSlice(projectID:projectRecord.id) { store in
            if let stage {
                _ = try store.updateProjectStage(id:stage.id,input:input,position:position)
            } else {
                _ = try store.createProjectStage(input:input,to:projectRecord.id,at:position)
            }
            return try store.projectPlanning(projectID:projectRecord.id)
        }
        notify(stage == nil ? "Этап добавлен" : "Этап сохранён")
        if let stage,let saved = changed.stages.first(where:{ $0.id == stage.id }) { return saved }
        guard let saved = changed.stages.first(where:{ !knownIDs.contains($0.id) }) else {
            throw PlannerError.storage("Этап сохранён, но его не удалось найти в обновлённом плане.")
        }
        return saved
    }
    @discardableResult func saveProjectStageWithTeam(
        in project:String,stage:ProjectStage?,input:ProjectStageInput,
        at position:Int? = nil,ownerID:TeamEntityID?
    ) async throws -> ProjectStage {
        guard let projectRecord = projectRecord(named:project) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let stage,stage.project_id != projectRecord.id {
            throw PlannerError.invalid("Этап относится к другому проекту.")
        }
        let knownIDs = Set(stages(in:project).map(\.id))
        let changed = try await mutateProjectTeamSlice(projectID:projectRecord.id) { store in
            try store.saveProjectStageAndTeam(
                projectID:projectRecord.id,stageID:stage?.id,input:input,
                position:position,ownerID:ownerID
            )
        }
        notify(stage == nil ? "Этап добавлен" : "Этап сохранён")
        if let stage,let saved = changed.planning.stages.first(where:{ $0.id == stage.id }) {
            return saved
        }
        guard let saved = changed.planning.stages.first(where:{ !knownIDs.contains($0.id) }) else {
            throw PlannerError.storage("Этап сохранён, но его не удалось найти в обновлённом плане.")
        }
        return saved
    }
    func createProjectStage(in project:String,name:String,at position:Int? = nil) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.saveProjectStage(
                    in:project,stage:nil,input:ProjectStageInput(name:name),at:position
                )
            } catch is CancellationError {
                return
            } catch {
                if self.startupError == nil { self.alert = AppAlert(message:error.localizedDescription) }
            }
        }
    }
    func renameProjectStage(_ stage:ProjectStage,to name:String) {
        guard let project = projectRecords.first(where:{ $0.id == stage.project_id })?.name else {
            alert = AppAlert(message:"Проект не найден.")
            return
        }
        var input = stage.input
        input.name = name
        Task { [weak self] in
            guard let self else { return }
            do { try await self.saveProjectStage(in:project,stage:stage,input:input,at:nil) }
            catch is CancellationError { return }
            catch {
                if self.startupError == nil { self.alert = AppAlert(message:error.localizedDescription) }
            }
        }
    }
    func reorderProjectStages(in project:String,orderedIDs:[Int64]) {
        guard let project = projectRecord(named:project) else {
            alert = AppAlert(message:"Проект не найден.")
            return
        }
        mutatePlanning(projectID:project.id,{ store in
            try store.reorderProjectStages(projectID:project.id,orderedIDs:orderedIDs)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:"Порядок этапов сохранён")
    }
    func moveProjectStage(_ stage:ProjectStage,direction:Int) {
        guard direction == -1 || direction == 1,
              let project = projectRecords.first(where:{ $0.id == stage.project_id }) else { return }
        let current = stages(in:project.name)
        guard let index = current.firstIndex(where:{ $0.id == stage.id }),
              current.indices.contains(index+direction) else { return }
        var ordered = current.map(\.id)
        ordered.swapAt(index,index+direction)
        reorderProjectStages(in:project.name,orderedIDs:ordered)
    }
    func deleteProjectStage(_ stage:ProjectStage) {
        mutatePlanning(projectID:stage.project_id,{ store in
            try store.deleteProjectStage(id:stage.id)
            return try store.projectPlanning(projectID:stage.project_id)
        },successMessage:"Этап удалён. Задачи остались в проекте")
    }

    // MARK: - Project discussions

    @discardableResult func loadProjectDiscussion(
        projectID:Int64,taskID:Int64? = nil
    ) async throws -> ProjectDiscussionSnapshot {
        let scope = ProjectDiscussionScope(projectID:projectID,taskID:taskID)
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        guard let project = projectRecords.first(where:{ $0.id == projectID }) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        guard !pendingDiscussionScopes.contains(where:{ $0.projectID == projectID }) else {
            throw PlannerError.invalid("Обсуждение этого проекта уже обновляется.")
        }
        let token = UUID(),session = storeSession
        discussionMutationTokens.insert(token)
        pendingDiscussionScopes.insert(scope)
        pendingStoreMutations += 1
        defer {
            if discussionMutationTokens.remove(token) != nil {
                pendingDiscussionScopes.remove(scope)
                pendingStoreMutations = max(0,pendingStoreMutations-1)
            }
        }
        do {
            let output = try await storeWorker.read(session:session) {
                let comments = try store.projectComments(projectID:projectID,includeDeleted:true)
                var states = [try store.projectDiscussionState(scope:scope)]
                let projectScope = ProjectDiscussionScope(projectID:projectID)
                if scope != projectScope {
                    states.append(try store.projectDiscussionState(scope:projectScope))
                }
                return (comments,states)
            }
            guard storeSession == session,self.store === store,
                  discussionMutationTokens.contains(token) else { throw CancellationError() }
            mergeProjectDiscussion(comments:output.0,states:output.1,project:project)
            guard let snapshot = projectDiscussionSnapshots[projectID] else {
                throw PlannerError.storage("Не удалось обновить обсуждение проекта.")
            }
            return snapshot
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }
    @discardableResult func refreshProjectDiscussion(
        projectID:Int64,taskID:Int64? = nil
    ) async throws -> ProjectDiscussionSnapshot {
        try await loadProjectDiscussion(projectID:projectID,taskID:taskID)
    }
    @discardableResult func addProjectComment(
        projectID:Int64,input:ProjectCommentInput
    ) async throws -> ProjectComment {
        let scope = ProjectDiscussionScope(projectID:projectID,taskID:input.taskID)
        let saved:ProjectComment = try await mutateProjectDiscussion(scope:scope) { store in
            try store.addProjectComment(projectID:projectID,input:input)
        }
        notify(input.parentCommentID == nil ? "Комментарий добавлен" : "Ответ добавлен")
        return saved
    }
    @discardableResult func updateProjectComment(
        _ comment:ProjectComment,input:ProjectCommentInput
    ) async throws -> ProjectComment {
        guard input.taskID == comment.taskID,input.parentCommentID == comment.parentCommentID else {
            throw PlannerError.invalid("Область и родитель комментария не изменяются при редактировании.")
        }
        if let reason = projectCommentEditReason(comment) { throw PlannerError.invalid(reason) }
        let scope = ProjectDiscussionScope(projectID:comment.projectID,taskID:comment.taskID)
        let saved:ProjectComment = try await mutateProjectDiscussion(
            scope:scope,commentIDs:[comment.id]
        ) { store in
            try store.updateProjectComment(
                id:comment.id,body:input.body,
                mentionedMemberIDs:input.mentionedMemberIDs,
                memberLinkIDs:input.memberLinkIDs,taskLinkIDs:input.taskLinkIDs,
                stageLinkIDs:input.stageLinkIDs,materialLinkIDs:input.materialLinkIDs
            )
        }
        notify("Комментарий изменён")
        return saved
    }
    func deleteProjectComment(_ comment:ProjectComment) async throws {
        if let reason = projectCommentEditReason(comment) { throw PlannerError.invalid(reason) }
        let scope = ProjectDiscussionScope(projectID:comment.projectID,taskID:comment.taskID)
        let _:ProjectComment = try await mutateProjectDiscussion(
            scope:scope,commentIDs:[comment.id]
        ) { store in
            try store.deleteProjectComment(id:comment.id)
        }
        notify("Комментарий удалён")
    }
    func restoreProjectComment(_ comment:ProjectComment) async throws {
        guard comment.isDeleted else { return }
        guard let project = projectRecords.first(where:{ $0.id == comment.projectID }) else {
            throw PlannerError.invalid("Проект больше не найден.")
        }
        guard !project.isArchived else {
            throw PlannerError.invalid("Архивный проект доступен только для чтения.")
        }
        switch currentAuthorizationPrincipal {
        case .localAdministrator where comment.authorMemberID != nil:
            throw PlannerError.invalid("Восстанавливать можно только собственные комментарии.")
        case .member(let memberID) where comment.authorMemberID != memberID:
            throw PlannerError.invalid("Восстанавливать можно только собственные комментарии.")
        default:break
        }
        let scope = ProjectDiscussionScope(projectID:comment.projectID,taskID:comment.taskID)
        let _:ProjectComment = try await mutateProjectDiscussion(
            scope:scope,commentIDs:[comment.id]
        ) { store in
            try store.restoreProjectComment(id:comment.id)
        }
        notify("Комментарий восстановлен")
    }
    func setProjectDiscussionWatching(
        projectID:Int64,taskID:Int64? = nil,isWatching:Bool
    ) async throws {
        let scope = ProjectDiscussionScope(projectID:projectID,taskID:taskID)
        let _:ProjectDiscussionState = try await mutateProjectDiscussion(scope:scope) { store in
            try store.setProjectDiscussionWatching(scope:scope,isWatching:isWatching)
        }
        notify(isWatching ? "Наблюдение за обсуждением включено" : "Наблюдение отключено")
    }
    func markProjectDiscussionRead(
        projectID:Int64,taskID:Int64? = nil,throughCommentID:TeamEntityID? = nil
    ) async throws {
        let scope = ProjectDiscussionScope(projectID:projectID,taskID:taskID)
        let _:ProjectDiscussionState = try await mutateProjectDiscussion(scope:scope) { store in
            try store.markProjectDiscussionRead(scope:scope,throughCommentID:throughCommentID)
        }
    }
    func searchProjectComments(
        projectID:Int64,query:String,taskID:Int64? = nil
    ) async throws -> [ProjectCommentSearchResult] {
        guard dataReady,let store else {
            throw PlannerError.storage("Данные сейчас доступны только для восстановления.")
        }
        guard projectRecords.contains(where:{ $0.id == projectID }) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        let session = storeSession
        do {
            let results = try await storeWorker.read(session:session) {
                try store.searchProjectComments(
                    projectID:projectID,query:query,taskID:taskID,limit:100
                )
            }
            guard storeSession == session,self.store === store else { throw CancellationError() }
            return results
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
    }

    @discardableResult func saveProjectNote(
        in project:String,note:ProjectNote?,input:ProjectNoteInput,at position:Int? = nil
    ) async throws -> ProjectNote {
        guard let projectRecord = projectRecord(named:project) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let note,note.project_id != projectRecord.id {
            throw PlannerError.invalid("Заметка относится к другому проекту.")
        }
        let noteIDs = note.map { Set([$0.id]) } ?? []
        let knownIDs = Set(notes(in:project).map(\.id))
        let changed = try await mutateProjectSlice(projectID:projectRecord.id,noteIDs:noteIDs) { store in
            if let note {
                _ = try store.updateProjectNote(id:note.id,input:input,position:position)
            } else {
                _ = try store.addProjectNote(input:input,to:projectRecord.id,at:position)
            }
            return try store.projectPlanning(projectID:projectRecord.id)
        }
        notify(note == nil ? "Заметка добавлена" : "Заметка сохранена")
        if let note,let saved = changed.notes.first(where:{ $0.id == note.id }) { return saved }
        guard let saved = changed.notes.first(where:{ !knownIDs.contains($0.id) }) else {
            throw PlannerError.storage("Заметка сохранена, но её не удалось найти в обновлённом проекте.")
        }
        return saved
    }
    @discardableResult func saveProjectNoteWithTeam(
        in project:String,note:ProjectNote?,input:ProjectNoteInput,at position:Int? = nil,
        ownerID:TeamEntityID?,meetingParticipantIDs:[TeamEntityID]
    ) async throws -> ProjectNote {
        guard let projectRecord = projectRecord(named:project) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let note,note.project_id != projectRecord.id {
            throw PlannerError.invalid("Заметка относится к другому проекту.")
        }
        let noteIDs = note.map { Set([$0.id]) } ?? []
        let knownIDs = Set(notes(in:project).map(\.id))
        let changed = try await mutateProjectTeamSlice(
            projectID:projectRecord.id,noteIDs:noteIDs
        ) { store in
            try store.saveProjectNoteAndTeam(
                projectID:projectRecord.id,noteID:note?.id,input:input,position:position,
                ownerID:ownerID,meetingParticipantIDs:meetingParticipantIDs
            )
        }
        notify(note == nil ? "Заметка добавлена" : "Заметка сохранена")
        if let note,let saved = changed.planning.notes.first(where:{ $0.id == note.id }) {
            return saved
        }
        guard let saved = changed.planning.notes.first(where:{ !knownIDs.contains($0.id) }) else {
            throw PlannerError.storage("Заметка сохранена, но её не удалось найти в обновлённом проекте.")
        }
        return saved
    }
    func setProjectNotePinned(_ note:ProjectNote,_ pinned:Bool) async throws {
        guard projectPlannings.contains(where:{ planning in
            planning.project.id == note.project_id && planning.notes.contains(where:{ $0.id == note.id })
        }) else { throw PlannerError.invalid("Заметка не найдена.") }
        _ = try await mutateProjectSlice(projectID:note.project_id,noteIDs:[note.id]) { store in
            _ = try store.setProjectNotePinned(id:note.id,isPinned:pinned)
            return try store.projectPlanning(projectID:note.project_id)
        }
        notify(pinned ? "Заметка закреплена" : "Заметка откреплена")
    }
    func setProjectNoteArchived(_ note:ProjectNote,_ archived:Bool) async throws {
        guard projectPlannings.contains(where:{ planning in
            planning.project.id == note.project_id && planning.notes.contains(where:{ $0.id == note.id })
        }) else { throw PlannerError.invalid("Заметка не найдена.") }
        _ = try await mutateProjectSlice(projectID:note.project_id,noteIDs:[note.id]) { store in
            _ = try store.setProjectNoteArchived(id:note.id,isArchived:archived)
            return try store.projectPlanning(projectID:note.project_id)
        }
        notify(archived ? "Заметка перенесена в архив" : "Заметка восстановлена")
    }
    func deleteProjectNote(_ note:ProjectNote) async throws {
        guard projectPlannings.contains(where:{ planning in
            planning.project.id == note.project_id && planning.notes.contains(where:{ $0.id == note.id })
        }) else { throw PlannerError.invalid("Заметка не найдена.") }
        _ = try await mutateProjectSlice(projectID:note.project_id,noteIDs:[note.id]) { store in
            try store.deleteProjectNote(id:note.id)
            return try store.projectPlanning(projectID:note.project_id)
        }
        notify("Заметка удалена")
    }
    func toggleProjectNotePinned(_ note:ProjectNote) {
        Task { [weak self] in
            guard let self else { return }
            do { try await self.setProjectNotePinned(note,!note.is_pinned) }
            catch is CancellationError { return }
            catch {
                if self.startupError == nil { self.alert = AppAlert(message:error.localizedDescription) }
            }
        }
    }
    func removeProjectNote(_ note:ProjectNote) {
        Task { [weak self] in
            guard let self else { return }
            do { try await self.deleteProjectNote(note) }
            catch is CancellationError { return }
            catch {
                if self.startupError == nil { self.alert = AppAlert(message:error.localizedDescription) }
            }
        }
    }
    func reorderProjectNotes(in project:String,orderedIDs:[Int64]) {
        guard let projectRecord = projectRecord(named:project) else {
            alert = AppAlert(message:"Проект не найден.")
            return
        }
        mutatePlanning(projectID:projectRecord.id,{ store in
            try store.reorderProjectNotes(projectID:projectRecord.id,orderedIDs:orderedIDs)
            return try store.projectPlanning(projectID:projectRecord.id)
        },successMessage:"Порядок заметок сохранён")
    }
    func assignTask(_ task:PlannerTask,to stage:ProjectStage?) {
        guard let current = self.task(id:task.id),let project = projectRecord(named:current.project) else {
            alert = AppAlert(message:"Задача или проект не найдены.")
            return
        }
        if let stage,stage.project_id != project.id {
            alert = AppAlert(message:"Нельзя назначить задаче этап другого проекта.")
            return
        }
        mutatePlanning(projectID:project.id,taskIDs:[current.id],{ store in
            _ = try store.setTaskStage(taskID:current.id,stageID:stage?.id)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:stage == nil ? "Задача убрана из этапа" : "Этап задачи сохранён")
    }
    func setTaskSchedule(_ task:PlannerTask,startDate:String,dueDate:String) {
        guard let current = self.task(id:task.id),let project = projectRecord(named:current.project) else {
            alert = AppAlert(message:"Задача или проект не найдены.")
            return
        }
        let interval = ProjectTaskInterval(taskID:current.id,startDate:startDate,dueDate:dueDate)
        guard interval.kind != .invalid else {
            alert = AppAlert(message:"Проверь даты: начало требует дату окончания и не может быть позже неё.")
            return
        }
        mutatePlanning(projectID:project.id,taskIDs:[current.id],{ store in
            _ = try store.setTaskSchedule(taskID:current.id,startDate:startDate,dueDate:dueDate)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:interval.kind == .unscheduled ? "Срок задачи очищен" : "Срок задачи сохранён")
    }
    func setTaskBlockedReason(_ task:PlannerTask,reason:String) {
        guard let current = self.task(id:task.id),let project = projectRecord(named:current.project) else {
            alert = AppAlert(message:"Задача или проект не найдены.")
            return
        }
        mutatePlanning(projectID:project.id,taskIDs:[current.id],{ store in
            _ = try store.setTaskManualBlockReason(taskID:current.id,reason:reason)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:reason.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
          ? "Ручная блокировка снята" : "Причина блокировки сохранена")
    }
    func addTaskDependency(predecessor:PlannerTask,successor:PlannerTask) {
        guard let currentPredecessor = task(id:predecessor.id),let currentSuccessor = task(id:successor.id),
              let project = projectRecord(named:currentSuccessor.project) else {
            alert = AppAlert(message:"Задача или проект не найдены.")
            return
        }
        guard canAddDependency(predecessor:currentPredecessor,successor:currentSuccessor) else {
            alert = AppAlert(message:
                "Эта зависимость относится к другому проекту, связывает родителя с подзадачей, повторяется или создаёт цикл."
            )
            return
        }
        mutatePlanning(projectID:project.id,taskIDs:[currentPredecessor.id,currentSuccessor.id],{ store in
            _ = try store.addTaskDependency(taskID:currentSuccessor.id,predecessorID:currentPredecessor.id)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:"Зависимость добавлена")
    }
    func removeTaskDependency(predecessor:PlannerTask,successor:PlannerTask) {
        guard let currentPredecessor = task(id:predecessor.id),let currentSuccessor = task(id:successor.id),
              currentPredecessor.project == currentSuccessor.project,
              let project = projectRecord(named:currentSuccessor.project) else {
            alert = AppAlert(message:"Задача или проект не найдены.")
            return
        }
        mutatePlanning(projectID:project.id,taskIDs:[currentPredecessor.id,currentSuccessor.id],{ store in
            try store.removeTaskDependency(taskID:currentSuccessor.id,predecessorID:currentPredecessor.id)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:"Зависимость удалена")
    }
    @discardableResult func saveTaskPlanning(
        _ task:PlannerTask,stageID:Int64?,startDate:String,dueDate:String,
        manualBlockReason:String,predecessorIDs:[Int64],details:TaskPlanningDetailsInput,
        remainingMinutes:Int,priority:Int,teamAssignment:TaskTeamAssignment? = nil
    ) async throws -> ProjectPlanning {
        guard let current = self.task(id:task.id),let project = projectRecord(named:current.project) else {
            throw PlannerError.invalid("Задача или проект не найдены.")
        }
        if let stageID,!stages(in:current.project).contains(where:{ $0.id == stageID }) {
            throw PlannerError.invalid("Выбранный этап больше не существует в этом проекте.")
        }
        let normalizedStart = try Validation.day(startDate,optional:true)
        let normalizedDue = try Validation.day(dueDate,optional:true)
        let normalizedDetails = try details.validated()
        if normalizedDetails.schedule_mode == .milestone {
            guard normalizedStart.isEmpty else {
                throw PlannerError.invalid("Контрольная точка не может иметь дату начала.")
            }
            guard !normalizedDue.isEmpty else {
                throw PlannerError.invalid("Для контрольной точки укажи дату.")
            }
        }
        let interval = ProjectTaskInterval(
            taskID:current.id,startDate:normalizedStart,dueDate:normalizedDue,
            scheduleMode:normalizedDetails.schedule_mode
        )
        guard interval.kind != .invalid else {
            throw PlannerError.invalid(
                "Проверь даты: начало требует дату окончания и не может быть позже неё."
            )
        }
        let normalizedReason = try Validation.text(
            manualBlockReason,name:"Причина блокировки",limit:600
        )
        try Validation.integer(remainingMinutes,name:"Осталось работы",range:5...480)
        try Validation.integer(priority,name:"Приоритет",range:1...3)
        guard let snapshot = projectPlanning(named:current.project) else {
            throw PlannerError.invalid("Планирование проекта ещё не загружено.")
        }
        guard Set(predecessorIDs).count == predecessorIDs.count else {
            throw PlannerError.invalid("Список зависимостей содержит повторяющиеся задачи.")
        }
        for predecessorID in predecessorIDs {
            guard let predecessor = self.task(id:predecessorID),
                  predecessor.id != current.id,predecessor.project == current.project else {
                throw PlannerError.invalid(
                    "Зависимость может ссылаться только на другую задачу этого проекта."
                )
            }
            guard !tasksAreInSameHierarchyBranch(current,predecessor) else {
                throw PlannerError.invalid(
                    "Родительская задача и её подзадача не могут блокировать друг друга."
                )
            }
            guard !projectDependencyWouldCreateCycle(
                taskID:current.id,predecessorID:predecessor.id,
                dependencies:snapshot.dependencies
            ) else {
                throw PlannerError.invalid("Зависимости задач образуют цикл.")
            }
        }
        let normalizedPredecessors = predecessorIDs.sorted()
        let changed:ProjectPlanning
        if let teamAssignment {
            let mutation = try await mutateProjectTeamSlice(
                projectID:project.id,taskIDs:Set(normalizedPredecessors+[current.id])
            ) { store in
                try store.updateTaskPlanningAndTeam(
                    projectID:project.id,taskID:current.id,stageID:stageID,
                    startDate:normalizedStart,dueDate:normalizedDue,
                    manualBlockReason:normalizedReason,predecessorIDs:normalizedPredecessors,
                    details:normalizedDetails,remainingMinutes:remainingMinutes,priority:priority,
                    teamAssignment:teamAssignment
                )
            }
            changed = mutation.planning
        } else {
            changed = try await mutateProjectSlice(
                projectID:project.id,taskIDs:Set(normalizedPredecessors+[current.id])
            ) { store in
                try store.updateTaskPlanning(
                    taskID:current.id,stageID:stageID,startDate:normalizedStart,dueDate:normalizedDue,
                    manualBlockReason:normalizedReason,predecessorIDs:normalizedPredecessors,
                    details:normalizedDetails,remainingMinutes:remainingMinutes,priority:priority
                )
            }
        }
        notify("Планирование задачи сохранено")
        return changed
    }
    func updateTaskPlanning(_ task:PlannerTask,stageID:Int64?,startDate:String,dueDate:String,
                            manualBlockReason:String,predecessorIDs:[Int64]) {
        Task { [weak self] in
            guard let self else { return }
            let current = self.task(id:task.id) ?? task
            let details = self.planning(for:current)?.detailsInput ?? TaskPlanningDetailsInput()
            do {
                _ = try await self.saveTaskPlanning(
                    current,stageID:stageID,startDate:startDate,dueDate:dueDate,
                    manualBlockReason:manualBlockReason,predecessorIDs:predecessorIDs,
                    details:details,remainingMinutes:current.minutes,priority:current.priority
                )
            } catch is CancellationError {
                return
            } catch {
                if self.startupError == nil { self.alert = AppAlert(message:error.localizedDescription) }
            }
        }
    }
    func rescheduleTask(_ task:PlannerTask,byDays days:Int) {
        guard days != 0 else { return }
        let current = self.task(id:task.id) ?? task
        guard requireActiveProject(for:current) else { return }
        guard planningInterval(for:current).shifted(byDays:days) != nil,
              let project = projectRecord(named:current.project) else {
            alert = AppAlert(message:"Перенести можно только задачу с корректным сроком или интервалом.")
            return
        }
        mutatePlanning(projectID:project.id,taskIDs:[current.id],{ store in
            _ = try store.shiftTaskSchedule(taskID:current.id,byDays:days)
            return try store.projectPlanning(projectID:project.id)
        },successMessage:days > 0 ? "Задача перенесена позже" : "Задача перенесена раньше")
    }
    func toggle(_ task:PlannerTask) {
        guard requireActiveProject(for:task) else { return }
        if task.parent_task_id == nil, task.status == "todo" {
            let unfinished = subtasks(of:task).filter { $0.status == "todo" }
            if !unfinished.isEmpty {
                alert = AppAlert(message:"Сначала заверши подзадачи: осталось \(unfinished.count). Родительская задача закрывается отдельно после проверки результата.")
                return
            }
        }
        let affected = familyTaskIDs(for:task)
        let reopensParent = task.status == "done" && parent(of:task)?.status == "done"
        let stateChange:TaskStateChange = task.status == "done" ? .inProgress : .completed
        mutate(taskIDs:affected,{ store in
            try store.changeTaskState(id:task.id,change:stateChange)
        },successMessage:reopensParent ? "Подзадача и родительская задача снова в работе"
          : task.status == "done" ? (task.parent_task_id == nil ? "Задача снова в работе" : "Подзадача снова в работе")
          : task.parent_task_id == nil ? "Готово. Результат отмечен" : "Подзадача выполнена")
    }
    func archive(_ task:PlannerTask) {
        guard requireActiveProject(for:task) else { return }
        mutate(taskIDs:familyTaskIDs(for:task),{
            try $0.changeTaskState(id:task.id,change:.archived)
        },
               successMessage:task.parent_task_id == nil ? "Задача перемещена в архив" : "Подзадача перемещена в архив")
    }
    func restore(_ task:PlannerTask) {
        guard requireActiveProject(for:task) else { return }
        let affected = familyTaskIDs(for:task)
        mutate(taskIDs:affected,{
            try $0.changeTaskState(id:task.id,change:.restored)
        },
               successMessage:task.parent_task_id == nil ? "Задача восстановлена из архива" : "Подзадача восстановлена из архива")
    }
    func moveSubtask(_ task:PlannerTask,direction:Int) {
        guard requireActiveProject(for:task) else { return }
        guard let parentID = task.parent_task_id else { return }
        let siblings = subtasks(of:task)
        guard let current = siblings.firstIndex(where:{ $0.id == task.id }) else { return }
        let destination = current+direction
        guard siblings.indices.contains(destination) else { return }
        var reordered = siblings.map(\.id)
        reordered.swapAt(current,destination)
        let orderedIDs = reordered
        mutate(taskIDs:familyTaskIDs(for:task),{ try $0.reorderSubtasks(parentID:parentID,orderedIDs:orderedIDs) },
               successMessage:direction < 0 ? "Подзадача перемещена выше" : "Подзадача перемещена ниже")
    }
    func discard(_ draft:Draft) {
        if let reason = authorizationReason(for:.manageWorkspaceData) {
            alert = AppAlert(message:reason)
            return
        }
        mutate { try $0.discardDraft(id:draft.id) }
    }
    func savePlan() {
        guard dataReady, !isSavingPlan, let store else { return }
        var proposedSettings = planSettings; proposedSettings.day = selectedDay
        let settings = proposedSettings
        let day = settings.day
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        isSavingPlan = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPlan = false }
            do {
                let saved = try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) { try store.savePlan(settings) }
                guard self.storeSession == session, self.store === store else { return }
                if self.selectedDay == day {
                    self.plan = saved; self.planSettings = saved.settings
                }
                self.notify("План дня сохранён")
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session, self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    func clearPlan() {
        guard dataReady, !isSavingPlan, let store else { return }
        let day = selectedDay, session = storeSession
        let principal = currentAuthorizationPrincipal
        isSavingPlan = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPlan = false }
            do {
                try await self.storeWorker.write(
                    session:session,store:store,principal:principal
                ) { try store.deletePlan(day:day) }
                guard self.storeSession == session, self.store === store else { return }
                if self.selectedDay == day { self.plan = nil }
                self.notify("План очищен. Задачи остались")
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session, self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    func checkHealth() async {
        guard !checkingHealth else { return }
        checkingHealth = true; health = await client.health(); checkingHealth = false
    }
    func openOllama() {
        let paths = ["/Applications/Ollama.app",FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ollama.app").path]
        guard let path = paths.first(where:{FileManager.default.fileExists(atPath:$0)}) else {
            alert = AppAlert(message:"Ollama не найдена в папке приложений. Открой установленную Ollama вручную. Программа не устанавливает и не скачивает модели автоматически.")
            return
        }
        NSWorkspace.shared.openApplication(at:URL(fileURLWithPath:path),configuration:NSWorkspace.OpenConfiguration()) { _,error in
            if let error { Task { @MainActor in self.alert = AppAlert(message:error.localizedDescription) } }
        }
    }
    func sendMessage() {
        guard dataReady, !isChatBusy, let store else { return }
        if let reason = authorizationReason(for:.manageWorkspaceData) {
            alert = AppAlert(message:reason)
            return
        }
        let session = storeSession
        let principal = currentAuthorizationPrincipal
        let message = composer.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        do {
            _ = try Validation.text(message,name:"Сообщение",limit:4000,required:true)
            composer = ""; isChatBusy = true
            generation = Task { [weak self] in
                guard let self else { return }
                var userMessageStored = false
                var databaseOperation = true
                defer { self.isChatBusy = false; self.generation = nil }
                do {
                    let start = try await self.storeWorker.write(
                        session:session,store:store,principal:principal
                    ) {
                        let history = try store.messages(limit:8)
                        let currentTasks = try store.rootTasks()
                        try store.addMessage(role:"user",content:message)
                        return ChatStart(history:history,tasks:currentTasks)
                    }
                    userMessageStored = true
                    databaseOperation = false
                    try Task.checkCancellation()
                    try self.reload()
                    let answer = try await self.client.chat(message,start.history,start.tasks,
                                                            PlannerClock.day(),PlannerClock.time())
                    try Task.checkCancellation()
                    databaseOperation = true
                    _ = try await self.storeWorker.write(
                        session:session,store:store,principal:principal
                    ) {
                        try store.addMessage(role:"assistant",content:answer.reply,drafts:answer.tasks)
                    }
                    databaseOperation = false
                } catch {
                    if !userMessageStored { self.restoreComposer(message) }
                    guard self.storeSession == session, self.store === store else { return }
                    if databaseOperation, self.enterRecoveryIfNeeded(error,store:store,session:session) { return }
                    if userMessageStored {
                        let text = error is CancellationError ? "Запрос отменён. Сообщение сохранено; новых черновиков не добавлено." : error.localizedDescription
                        do {
                            _ = try await self.storeWorker.writeEvenIfCancelled(
                                session:session,store:store,principal:principal
                            ) {
                                try store.addMessage(role:"notice",content:text)
                            }
                        } catch {
                            if self.enterRecoveryIfNeeded(error,store:store,session:session) { return }
                            self.alert = AppAlert(message:"Не удалось сохранить сообщение об ошибке: \(error.localizedDescription)")
                        }
                        if !(error is CancellationError) { self.alert = AppAlert(message:text) }
                    } else {
                        if !(error is CancellationError) { self.alert = AppAlert(message:error.localizedDescription) }
                    }
                }
                if self.storeSession == session, self.store === store {
                    self.perform { try self.reload() }
                }
            }
        } catch { isChatBusy = false; alert = AppAlert(message:error.localizedDescription) }
    }
    private func restoreComposer(_ message:String) {
        let current = composer.trimmingCharacters(in:.whitespacesAndNewlines)
        if current.isEmpty {
            composer = message
        } else if current != message {
            composer = message + "\n\n" + composer
        }
    }
    func cancelGeneration() { generation?.cancel() }

    func chooseSQLiteRestore() {
        guard beginRecoverySelection(kind:.sqliteRestore) else { return }
        let panel = NSOpenPanel()
        panel.title = "Выбери резервную копию SQLite"
        panel.message = "Сначала Планировщик проверит копию и покажет, какие данные будут восстановлены."
        panel.prompt = "Проверить копию"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.allowedContentTypes = [UTType(filenameExtension:"sqlite3") ?? .data]
        panel.begin { [weak self] response in
            guard response == .OK,let url = panel.url else { return }
            Task { @MainActor [weak self] in self?.inspectSQLiteRestore(at:url) }
        }
    }

    func chooseJSONImport() {
        guard beginRecoverySelection(kind:.jsonImport) else { return }
        let panel = NSOpenPanel()
        panel.title = "Выбери экспорт Планировщика"
        panel.message = "JSON заменит текущие данные после проверки и отдельного подтверждения."
        panel.prompt = "Проверить JSON"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.allowedContentTypes = [.json]
        panel.begin { [weak self] response in
            guard response == .OK,let url = panel.url else { return }
            Task { @MainActor [weak self] in self?.inspectJSONImport(at:url) }
        }
    }

    private func beginRecoverySelection(kind:AppRecoveryKind) -> Bool {
        if let reason = authorizationReason(for:.manageWorkspaceData) {
            alert = AppAlert(message:reason)
            return false
        }
        if let blocker = recoveryBlockerMessage(for:kind) {
            alert = AppAlert(message:blocker)
            return false
        }
        recoveryReport = nil
        return true
    }

    func inspectSQLiteRestore(at url:URL) {
        guard beginRecoverySelection(kind:.sqliteRestore) else { return }
        guard url.standardizedFileURL != storeURL.standardizedFileURL else {
            alert = AppAlert(message:"Рабочую базу нельзя использовать как собственную резервную копию.")
            return
        }
        recoveryRequest += 1
        let request = recoveryRequest
        let client = recoveryClient,sourceClient = recoverySourceClient
        let candidateDirectory = recoveryCandidateDirectory
        let sourceName = url.lastPathComponent
        recoveryActivity = .inspecting(.sqliteRestore)
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.recoveryRequest == request {
                    if self.recoveryActivity == .inspecting(.sqliteRestore) { self.recoveryActivity = .idle }
                }
            }
            var stagedSource:StagedSQLiteRecoverySource?
            do {
                let result = try await Task.detached(priority:.userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let staged = try sourceClient.stageSQLite(url,candidateDirectory)
                    do {
                        _ = try sourceClient.verifySQLite(staged)
                        return (staged,try client.inspectSQLite(staged))
                    }
                    catch { sourceClient.discardSQLite(staged); throw error }
                }.value
                stagedSource = result.0
                guard self.recoveryRequest == request else {
                    sourceClient.discardSQLite(result.0)
                    return
                }
                let inspected = result.1
                var warnings = [
                    "Текущая база будет сохранена в аварийную копию перед заменой.",
                    "Копия SQLite восстанавливает защищённые ссылки на материалы, но не копирует сами исходные файлы."
                ]
                if inspected.requiresMigration {
                    warnings.insert(
                        "Копия будет безопасно обновлена со схемы v\(inspected.sourceVersion) до v\(inspected.finalVersion).",
                        at:0
                    )
                }
                self.pendingSQLiteRestoreSource = result.0
                self.pendingJSONImportData = nil
                self.recoveryPreview = AppRecoveryPreview(
                    kind:.sqliteRestore,sourceName:sourceName,summary:inspected.summary,
                    versionText:"SQLite v\(inspected.sourceVersion) → v\(inspected.finalVersion)",
                    warnings:warnings
                )
            } catch is CancellationError {
                if let stagedSource { sourceClient.discardSQLite(stagedSource) }
                return
            } catch {
                if let stagedSource { sourceClient.discardSQLite(stagedSource) }
                guard self.recoveryRequest == request else { return }
                self.alert = AppAlert(message:"Копия не прошла проверку. Текущие данные не изменены.\n\n\(error.localizedDescription)")
            }
        }
    }

    func inspectJSONImport(at url:URL) {
        guard beginRecoverySelection(kind:.jsonImport),let store else { return }
        recoveryRequest += 1
        let request = recoveryRequest, session = storeSession
        let client = recoveryClient, worker = storeWorker
        recoveryActivity = .inspecting(.jsonImport)
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.recoveryRequest == request {
                    if self.recoveryActivity == .inspecting(.jsonImport) { self.recoveryActivity = .idle }
                }
            }
            do {
                let data = try await Task.detached(priority:.userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let values = try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
                    guard values.isRegularFile == true else {
                        throw PlannerError.invalid("Можно импортировать только обычный JSON-файл.")
                    }
                    if let size = values.fileSize,size > 100 * 1024 * 1024 {
                        throw PlannerError.invalid("JSON больше 100 МБ. Импорт безопасно остановлен.")
                    }
                    return try Data(contentsOf:url,options:.mappedIfSafe)
                }.value
                let inspected = try await worker.read(session:session) {
                    try client.inspectJSON(store,data)
                }
                guard self.recoveryRequest == request,self.storeSession == session,self.store === store else { return }
                var warnings = inspected.warnings
                warnings.insert("Импорт полностью заменит текущую базу после создания аварийной копии.",at:0)
                if inspected.omittedMaterialLinks > 0 {
                    warnings.append(
                        "\(inspected.omittedMaterialLinks) ссылок на материалы не будут восстановлены: безопасный JSON не содержит локальные пути и закладки."
                    )
                }
                self.pendingSQLiteRestoreSource = nil
                self.pendingJSONImportData = data
                self.recoveryPreview = AppRecoveryPreview(
                    kind:.jsonImport,sourceName:url.lastPathComponent,summary:inspected.summary,
                    versionText:"Формат JSON v\(inspected.formatVersion)",warnings:warnings
                )
            } catch is CancellationError {
                return
            } catch {
                guard self.recoveryRequest == request else { return }
                self.alert = AppAlert(message:"JSON не прошёл проверку. Текущие данные не изменены.\n\n\(error.localizedDescription)")
            }
        }
    }

    func cancelRecoveryPreview() {
        guard recoveryActivity == .idle else { return }
        recoveryRequest += 1
        if let staged = pendingSQLiteRestoreSource { recoverySourceClient.discardSQLite(staged) }
        recoveryPreview = nil
        pendingSQLiteRestoreSource = nil
        pendingJSONImportData = nil
    }

    func dismissRecoveryReport() {
        recoveryReport = nil
        createAutomaticBackupIfNeeded()
    }

    func confirmRecoveryPreview() {
        guard let preview = recoveryPreview else { return }
        if let blocker = recoveryBlockerMessage(for:preview.kind,allowingCurrentPreview:true) {
            alert = AppAlert(message:blocker)
            return
        }
        switch preview.kind {
        case .sqliteRestore:
            guard let source = pendingSQLiteRestoreSource else {
                alert = AppAlert(message:"Выбранная копия больше недоступна. Выбери её заново.")
                cancelRecoveryPreview()
                return
            }
            applySQLiteRestore(from:source,preview:preview)
        case .jsonImport:
            guard let data = pendingJSONImportData,let store else {
                alert = AppAlert(message:"Проверенные данные импорта больше недоступны. Выбери JSON заново.")
                cancelRecoveryPreview()
                return
            }
            applyJSONImport(data,store:store,preview:preview)
        }
    }

    private func beginDataReplacement(kind:AppRecoveryKind) -> (request:Int,session:Int) {
        recoveryRequest += 1
        openRequest += 1
        reloadRequest += 1
        storeSession += 1
        let request = recoveryRequest, session = storeSession
        recoveryPreview = nil
        pendingSQLiteRestoreSource = nil
        pendingJSONImportData = nil
        recoveryActivity = .applying(kind)
        pendingFileOperations += 1
        openTask?.cancel()
        reloadTask?.cancel()
        generation?.cancel()
        cancelMaterialResolutions()
        cancelPendingPlanningMutations()
        cancelPendingDiscussionMutations()
        isReloading = false
        return (request,session)
    }

    private func applySQLiteRestore(from source:StagedSQLiteRecoverySource,
                                    preview:AppRecoveryPreview) {
        let currentStore = store
        let state = beginDataReplacement(kind:.sqliteRestore)
        let client = recoveryClient,sourceClient = recoverySourceClient
        let worker = storeWorker,loader = snapshotLoader
        let authorizationSelections = authorizationSelections
        let target = storeURL, emergencyDirectory = recoveryBackupDirectory, day = selectedDay
        Task { [weak self] in
            guard let self else { return }
            defer {
                sourceClient.discardSQLite(source)
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.recoveryRequest == state.request,
                   self.recoveryActivity == .applying(.sqliteRestore) {
                    self.recoveryActivity = .idle
                }
            }
            await worker.beginSession(state.session)
            do {
                let result:SQLiteRestoreResult
                let loaded:StoreSnapshot?
                if let currentStore {
                    let recovered = try await worker.recover(
                        session:state.session,store:currentStore,
                        authorizationSelections:authorizationSelections,
                        operation:{
                            _ = try sourceClient.verifySQLite(source)
                            return try client.restoreSQLite(currentStore,target,source,emergencyDirectory)
                        },
                        snapshot:{ try loader(currentStore,day) }
                    )
                    result = recovered.value
                    loaded = recovered.snapshot
                } else {
                    result = try await Task.detached(priority:.userInitiated) {
                        _ = try sourceClient.verifySQLite(source)
                        return try client.restoreSQLite(nil,target,source,emergencyDirectory)
                    }.value
                    loaded = nil
                }
                guard self.recoveryRequest == state.request,self.storeSession == state.session else { return }
                if let loaded {
                    if let currentStore {
                        self.authorizationDatabaseIdentifier = try? currentStore.databaseIdentifier()
                        self.currentAuthorizationPrincipal = currentStore.authorizationPrincipal()
                    }
                    self.startupError = nil
                    self.recoveryError = nil
                    self.apply(loaded,day:day,resetForm:true)
                }
                self.recoveryReport = AppRecoveryReport(
                    kind:.sqliteRestore,summary:result.restored,
                    emergencyBackupURL:result.emergencyBackupURL,warnings:preview.warnings
                )
                self.notify("Данные восстановлены из копии")
                if currentStore == nil { self.openStore() }
            } catch is CancellationError {
                return
            } catch {
                guard self.recoveryRequest == state.request,self.storeSession == state.session else { return }
                self.alert = AppAlert(message:
                    "Восстановление не завершено. Планировщик сохранил или вернул исходную базу.\n\n\(error.localizedDescription)"
                )
                if currentStore != nil {
                    self.recoveryActivity = .idle
                    self.openStore()
                }
            }
        }
    }

    private func applyJSONImport(_ data:Data,store:PlannerStore,preview:AppRecoveryPreview) {
        let state = beginDataReplacement(kind:.jsonImport)
        let client = recoveryClient, worker = storeWorker, loader = snapshotLoader
        let authorizationSelections = authorizationSelections
        let emergencyDirectory = recoveryBackupDirectory, day = selectedDay
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.recoveryRequest == state.request,
                   self.recoveryActivity == .applying(.jsonImport) {
                    self.recoveryActivity = .idle
                }
            }
            await worker.beginSession(state.session)
            do {
                let recovered = try await worker.recover(
                    session:state.session,store:store,
                    authorizationSelections:authorizationSelections,
                    operation:{ try client.replaceJSON(store,data,emergencyDirectory) },
                    snapshot:{ try loader(store,day) }
                )
                guard self.recoveryRequest == state.request,self.storeSession == state.session,self.store === store else { return }
                self.startupError = nil
                self.recoveryError = nil
                self.authorizationDatabaseIdentifier = recovered.databaseIdentifier
                self.currentAuthorizationPrincipal = recovered.authorizationPrincipal
                self.apply(recovered.snapshot,day:day,resetForm:true)
                var warnings = recovered.value.warnings
                if recovered.value.omittedMaterialLinks > 0,
                   !warnings.contains(where:{ $0.contains("материал") }) {
                    warnings.append("Ссылки на \(recovered.value.omittedMaterialLinks) материалов не импортированы.")
                }
                self.recoveryReport = AppRecoveryReport(
                    kind:.jsonImport,summary:recovered.value.imported,
                    emergencyBackupURL:recovered.value.emergencyBackupURL,warnings:warnings
                )
                self.notify("Данные импортированы из JSON")
            } catch is CancellationError {
                return
            } catch {
                guard self.recoveryRequest == state.request,self.storeSession == state.session,self.store === store else { return }
                self.alert = AppAlert(message:
                    "Импорт не завершён. Планировщик сохранил или вернул исходную базу.\n\n\(error.localizedDescription)"
                )
                self.recoveryActivity = .idle
                self.openStore()
            }
        }
    }

    func createAutomaticBackupNow() { createAutomaticBackupIfNeeded(force:true) }

    func applicationDidBecomeActive() {
        if canReload { perform { try reload() } }
        foregroundBackupTask?.cancel()
        foregroundBackupTask = Task { [weak self] in
            for _ in 0..<120 {
                guard let self,!Task.isCancelled else { return }
                if !self.isOpeningStore,!self.isReloading,
                   self.recoveryActivity == .idle,self.projectArchiveActivity == .idle,
                   self.pendingFileOperations == 0 {
                    self.createAutomaticBackupIfNeeded()
                    return
                }
                try? await Task.sleep(nanoseconds:250_000_000)
            }
        }
    }

    private func startAutomaticBackupLoop() {
        guard automaticBackupLoop == nil else { return }
        automaticBackupLoop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds:3_600_000_000_000) }
                catch { return }
                guard let self else { return }
                self.createAutomaticBackupIfNeeded()
            }
        }
    }

    func createAutomaticBackupIfNeeded(force:Bool = false) {
        guard let store,startupError == nil,!isOpeningStore,!isReloading else {
            if force { alert = AppAlert(message:"База ещё не готова к резервному копированию.") }
            return
        }
        if force,let blocker = recoveryBlockerMessage(for:.sqliteRestore) {
            alert = AppAlert(message:blocker)
            return
        }
        guard recoveryActivity == .idle,recoveryPreview == nil,recoveryReport == nil,
              projectArchiveActivity == .idle,projectArchivePreview == nil,
              projectArchiveReport == nil,
              pendingFileOperations == 0 else { return }
        let session = storeSession, client = recoveryClient, worker = storeWorker
        let directory = automaticBackupDirectory
        let policy = force
            ? AutomaticBackupPolicy(minimumInterval:0,maximumCount:AutomaticBackupPolicy.standard.maximumCount)
            : .standard
        recoveryActivity = .automaticBackup
        automaticBackupStatus.isRunning = true
        automaticBackupStatus.lastError = nil
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                self.automaticBackupStatus.isRunning = false
                if self.recoveryActivity == .automaticBackup { self.recoveryActivity = .idle }
            }
            do {
                let result = try await worker.read(session:session) {
                    try client.automaticBackup(store,directory,policy,Date())
                }
                guard self.storeSession == session,self.store === store else { return }
                switch result {
                case .created(let url,_):
                    self.automaticBackupStatus.lastURL = url
                    self.automaticBackupStatus.lastSuccess = Date()
                    if force { self.notify("Автоматическая копия создана") }
                case .skipped(let latest):
                    self.automaticBackupStatus.lastURL = latest
                    self.automaticBackupStatus.lastSuccess = latest.flatMap(self.fileModificationDate)
                    if force { self.notify("Актуальная резервная копия уже существует") }
                }
                self.automaticBackupStatus.retainedCount = self.automaticBackupCount()
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session,self.store === store else { return }
                self.automaticBackupStatus.lastError = error.localizedDescription
                if force { self.alert = AppAlert(message:error.localizedDescription) }
            }
        }
    }

    private func fileModificationDate(_ url:URL) -> Date? {
        try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
    }

    private func automaticBackupCount() -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at:automaticBackupDirectory,
            includingPropertiesForKeys:[.isRegularFileKey],options:[.skipsHiddenFiles]
        ) else { return 0 }
        return urls.filter {
            $0.lastPathComponent.hasPrefix("automatic-") &&
                $0.pathExtension.lowercased() == "sqlite3" &&
                ((try? $0.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true)
        }.count
    }

    func exportProjectArchive(projectID:Int64) {
        if let blocker = projectArchiveBlockerMessage() {
            alert = AppAlert(message:blocker)
            return
        }
        guard let store,let project = projectRecords.first(where:{ $0.id == projectID }) else {
            alert = AppAlert(message:"Проект для экспорта больше не найден.")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Экспорт проекта"
        panel.message = "Архив включает структуру проекта и отдельные копии его материалов."
        panel.prompt = "Экспортировать"
        panel.nameFieldStringValue = safeProjectArchiveFileName(project.name) + ".andreyproject"
        panel.allowedContentTypes = [.andreyPlannerProjectArchive]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK,let url = panel.url else { return }

        projectArchiveRequest += 1
        let request = projectArchiveRequest,session = storeSession
        let worker = storeWorker,fileClient = projectArchiveFileClient
        let materialClient = materialFileClient
        projectArchiveReport = nil
        projectArchiveActivity = .exporting
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.projectArchiveRequest == request,self.projectArchiveActivity == .exporting {
                    self.projectArchiveActivity = .idle
                }
            }
            do {
                let export = try await worker.read(session:session) {
                    try store.portableProjectExport(projectID:projectID)
                }
                _ = try await Task.detached(priority:.userInitiated) {
                    try Task.checkCancellation()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try fileClient.export(
                        export.record,export.sourceMaterials,url,materialClient.resolve
                    )
                }.value
                guard self.projectArchiveRequest == request,self.storeSession == session,
                      self.store === store else { return }
                self.notify("Архив проекта «\(project.name)» сохранён")
            } catch is CancellationError {
                return
            } catch {
                guard self.projectArchiveRequest == request else { return }
                self.alert = AppAlert(message:"Не удалось экспортировать проект.\n\n\(error.localizedDescription)")
            }
        }
    }

    func chooseProjectArchiveImport() {
        if let blocker = projectArchiveBlockerMessage() {
            alert = AppAlert(message:blocker)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Выбери архив проекта"
        panel.message = "Планировщик проверит структуру и материалы до добавления нового проекта."
        panel.prompt = "Проверить архив"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.allowedContentTypes = [.andreyPlannerProjectArchive]
        panel.begin { [weak self] response in
            guard response == .OK,let url = panel.url else { return }
            Task { @MainActor [weak self] in self?.inspectProjectArchive(at:url) }
        }
    }

    /// Finder may send a package while the store is still opening or while a
    /// recovery dialog owns the data. Queue it instead of bypassing those
    /// guards; inspection is read-only and import still requires the normal
    /// explicit confirmation dialog.
    func enqueueExternalProjectArchives(_ urls:[URL]) {
        var rejected = false
        for url in urls {
            guard url.isFileURL,
                  url.pathExtension.caseInsensitiveCompare("andreyproject") == .orderedSame else {
                rejected = true
                continue
            }
            let key = externalProjectArchiveKey(url)
            guard !pendingExternalProjectArchiveKeys.contains(key),
                  activeExternalProjectArchiveURL.map(externalProjectArchiveKey) != key else { continue }
            pendingExternalProjectArchiveKeys.insert(key)
            pendingExternalProjectArchiveURLs.append(url)
        }
        if rejected {
            alert = AppAlert(message:
                "Планировщик может открыть из Finder только архив проекта с расширением .andreyproject."
            )
        }
        if !pendingExternalProjectArchiveURLs.isEmpty,showOnboarding {
            showOnboarding = false
        }
        scheduleExternalProjectArchiveDrain()
    }

    private func externalProjectArchiveKey(_ url:URL) -> String {
        url.standardizedFileURL.path
    }

    private func scheduleExternalProjectArchiveDrain() {
        guard externalProjectArchiveDrainTask == nil,!pendingExternalProjectArchiveURLs.isEmpty else { return }
        externalProjectArchiveDrainTask = Task { [weak self] in
            while !Task.isCancelled {
                if self?.drainNextExternalProjectArchiveIfPossible() != false { return }
                try? await Task.sleep(nanoseconds:200_000_000)
            }
            self?.externalProjectArchiveDrainTask = nil
        }
    }

    /// Returns true when this drain task has either consumed its next URL or
    /// has no work left. Returning false keeps it parked behind the active
    /// startup/recovery/editor state without retaining AppModel across sleep.
    private func drainNextExternalProjectArchiveIfPossible() -> Bool {
        guard !pendingExternalProjectArchiveURLs.isEmpty else {
            externalProjectArchiveDrainTask = nil
            return true
        }
        guard alert == nil,projectArchiveBlockerMessage() == nil else { return false }
        let url = pendingExternalProjectArchiveURLs.removeFirst()
        pendingExternalProjectArchiveKeys.remove(externalProjectArchiveKey(url))
        activeExternalProjectArchiveURL = url
        externalProjectArchiveDrainTask = nil
        inspectProjectArchive(at:url)
        return true
    }

    private func finishExternalProjectArchive(_ url:URL? = nil) {
        guard let active = activeExternalProjectArchiveURL else { return }
        if let url,externalProjectArchiveKey(active) != externalProjectArchiveKey(url) { return }
        activeExternalProjectArchiveURL = nil
        scheduleExternalProjectArchiveDrain()
    }

    func inspectProjectArchive(at url:URL) {
        if let blocker = projectArchiveBlockerMessage() {
            alert = AppAlert(message:blocker)
            return
        }
        projectArchiveRequest += 1
        let request = projectArchiveRequest,fileClient = projectArchiveFileClient
        projectArchiveReport = nil
        resetProjectArchiveTeamImportState()
        projectArchiveActivity = .inspecting
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.projectArchiveRequest == request,self.projectArchiveActivity == .inspecting {
                    self.projectArchiveActivity = .idle
                }
            }
            do {
                let inspected = try await Task.detached(priority:.userInitiated) {
                    try Task.checkCancellation()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try fileClient.inspect(url)
                }.value
                guard self.projectArchiveRequest == request else {
                    self.finishExternalProjectArchive(url)
                    return
                }
                self.pendingProjectArchiveManifest = inspected.manifest
                self.projectArchiveImportName = self.defaultImportedProjectName(
                    inspected.manifest.record.project.input.name
                )
                self.configureProjectArchiveTeamImport(for:inspected.manifest)
                self.projectArchivePreview = AppProjectArchivePreview(
                    sourceURL:url,manifest:inspected.manifest
                )
            } catch is CancellationError {
                self.finishExternalProjectArchive(url)
                return
            } catch {
                self.finishExternalProjectArchive(url)
                guard self.projectArchiveRequest == request else { return }
                self.alert = AppAlert(message:
                    "Архив проекта не прошёл проверку. Текущие данные не изменены.\n\n\(error.localizedDescription)"
                )
            }
        }
    }

    func cancelProjectArchivePreview() {
        guard projectArchiveActivity == .idle else { return }
        let sourceURL = projectArchivePreview?.sourceURL
        projectArchiveRequest += 1
        projectArchivePreview = nil
        projectArchiveImportName = ""
        pendingProjectArchiveManifest = nil
        resetProjectArchiveTeamImportState()
        if let sourceURL { finishExternalProjectArchive(sourceURL) }
    }

    var projectArchiveTeamWorkspaces:[TeamWorkspace] {
        teamDirectory.workspaces.filter { !$0.metadata.isArchived }.sorted {
            if $0.name != $1.name {
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return $0.id < $1.id
        }
    }

    var projectArchiveTeamDestinationMembers:[TeamMember] {
        guard let workspaceID = projectArchiveTeamWorkspaceID else { return [] }
        return teamDirectory.members.filter {
            $0.workspaceID == workspaceID && $0.isActive
        }.sorted {
            if $0.displayName != $1.displayName {
                return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            return $0.id < $1.id
        }
    }

    func selectProjectArchiveTeamWorkspace(_ workspaceID:TeamEntityID) {
        guard projectArchiveTeamWorkspaces.contains(where:{ $0.id == workspaceID }),
              projectArchiveTeamWorkspaceID != workspaceID else { return }
        projectArchiveTeamWorkspaceID = workspaceID
        resetProjectArchiveMemberChoicesToCreateNew()
    }

    func projectArchiveTeamMemberChoice(for ref:Int) -> AppProjectArchiveTeamMemberChoice {
        projectArchiveTeamMemberChoices[ref] ?? .createNew
    }

    func setProjectArchiveTeamMemberChoice(
        _ choice:AppProjectArchiveTeamMemberChoice,for ref:Int
    ) {
        guard projectArchivePreview?.teamMembers.contains(where:{ $0.ref == ref }) == true else { return }
        if case .existing(let memberID) = choice {
            guard projectArchiveTeamDestinationMembers.contains(where:{ $0.id == memberID }) else { return }
            for (otherRef,otherChoice) in projectArchiveTeamMemberChoices
                where otherRef != ref && otherChoice == .existing(memberID) {
                projectArchiveTeamMemberChoices[otherRef] = .createNew
            }
        }
        projectArchiveTeamMemberChoices[ref] = choice
    }

    func confirmProjectArchiveImport() {
        guard let preview = projectArchivePreview,
              let expectedManifest = pendingProjectArchiveManifest,
              let store else { return }
        if let blocker = projectArchiveBlockerMessage(allowingCurrentPreview:true) {
            alert = AppAlert(message:blocker)
            return
        }
        let requestedName = projectArchiveImportName.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !requestedName.isEmpty else {
            alert = AppAlert(message:"Укажи название нового проекта.")
            return
        }
        let teamResolution:PortableProjectTeamImportResolution?
        do {
            teamResolution = try projectArchiveTeamImportResolution(for:expectedManifest)
        } catch {
            alert = AppAlert(message:error.localizedDescription)
            return
        }

        projectArchiveRequest += 1
        let request = projectArchiveRequest,session = storeSession,day = selectedDay
        let principal = currentAuthorizationPrincipal
        let sourceURL = preview.sourceURL
        let fileClient = projectArchiveFileClient,materialClient = materialFileClient
        let worker = storeWorker,loader = snapshotLoader,managedRoot = importedProjectMaterialsDirectory
        projectArchivePreview = nil
        pendingProjectArchiveManifest = nil
        resetProjectArchiveTeamImportState()
        projectArchiveActivity = .importing
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            var prepared:PreparedPortableProjectImport?
            var databaseCommitted = false
            defer {
                if !databaseCommitted,let prepared { fileClient.discardImport(prepared) }
                self.pendingFileOperations = max(0,self.pendingFileOperations-1)
                if self.projectArchiveRequest == request,self.projectArchiveActivity == .importing {
                    self.projectArchiveActivity = .idle
                }
            }
            do {
                let candidate = try await Task.detached(priority:.userInitiated) {
                    try Task.checkCancellation()
                    let scoped = sourceURL.startAccessingSecurityScopedResource()
                    defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
                    return try fileClient.prepareImport(sourceURL,managedRoot,materialClient.prepare)
                }.value
                prepared = candidate
                guard candidate.manifest == expectedManifest else {
                    throw PlannerError.invalid("Архив изменился после предварительной проверки. Выбери его заново.")
                }
                let imported = try await worker.write(
                    session:session,store:store,principal:principal
                ) {
                    try store.importPortableProject(
                        candidate.manifest.record,materialInputs:candidate.materialInputs,
                        proposedName:requestedName,teamResolution:teamResolution
                    )
                }
                databaseCommitted = true
                fileClient.finalizeImport(candidate)
                let snapshot = try await worker.reload(session:session) {
                    try loader(store,day)
                }
                guard self.projectArchiveRequest == request,self.storeSession == session,
                      self.store === store else {
                    self.finishExternalProjectArchive(sourceURL)
                    return
                }
                self.apply(snapshot,day:day,resetForm:false)
                self.projectArchiveReport = AppProjectArchiveReport(
                    projectName:imported.importedName,
                    stageCount:candidate.manifest.record.stages.count,
                    taskCount:candidate.manifest.record.tasks.count,
                    noteCount:candidate.manifest.record.notes.count,
                    materialCount:imported.materials.count
                )
                self.notify("Проект «\(imported.importedName)» импортирован")
            } catch is CancellationError {
                self.finishExternalProjectArchive(sourceURL)
                return
            } catch {
                self.finishExternalProjectArchive(sourceURL)
                guard self.projectArchiveRequest == request,self.storeSession == session,
                      self.store === store else { return }
                if databaseCommitted {
                    self.enterRecovery(error.localizedDescription,store:store)
                } else {
                    self.alert = AppAlert(message:
                        "Импорт проекта не завершён. Существующие данные не изменены.\n\n\(error.localizedDescription)"
                    )
                }
            }
        }
    }

    func dismissProjectArchiveReport() {
        projectArchiveReport = nil
        projectArchiveImportName = ""
        resetProjectArchiveTeamImportState()
        finishExternalProjectArchive()
    }

    private func configureProjectArchiveTeamImport(for manifest:PortableProjectArchiveManifest) {
        guard manifest.record.team?.members.isEmpty == false else {
            resetProjectArchiveTeamImportState()
            return
        }
        let workspaces = projectArchiveTeamWorkspaces
        if let sourceWorkspaceID = manifest.record.team?.source_workspace_id,
           workspaces.contains(where:{ $0.id == sourceWorkspaceID }) {
            projectArchiveTeamWorkspaceID = sourceWorkspaceID
        } else {
            projectArchiveTeamWorkspaceID = workspaces.first?.id
        }
        projectArchiveTeamMemberChoices = Dictionary(uniqueKeysWithValues:
            (manifest.record.team?.members ?? []).map {
                ($0.ref,AppProjectArchiveTeamMemberChoice.createNew)
            }
        )
    }

    private func resetProjectArchiveMemberChoicesToCreateNew() {
        projectArchiveTeamMemberChoices = Dictionary(uniqueKeysWithValues:
            (projectArchivePreview?.teamMembers ?? []).map {
                ($0.ref,AppProjectArchiveTeamMemberChoice.createNew)
            }
        )
    }

    private func resetProjectArchiveTeamImportState() {
        projectArchiveTeamWorkspaceID = nil
        projectArchiveTeamMemberChoices = [:]
    }

    private func projectArchiveTeamImportResolution(
        for manifest:PortableProjectArchiveManifest
    ) throws -> PortableProjectTeamImportResolution? {
        guard let team = manifest.record.team,!team.members.isEmpty else { return nil }
        guard let workspaceID = projectArchiveTeamWorkspaceID,
              projectArchiveTeamWorkspaces.contains(where:{ $0.id == workspaceID }) else {
            throw PlannerError.invalid("Выбери рабочее пространство для команды проекта.")
        }
        let expectedRefs = Set(team.members.map(\.ref))
        guard Set(projectArchiveTeamMemberChoices.keys) == expectedRefs else {
            throw PlannerError.invalid("Выбери способ импорта для каждого участника команды.")
        }
        let availableMembers = Dictionary(uniqueKeysWithValues:
            projectArchiveTeamDestinationMembers.map { ($0.id,$0) }
        )
        var selectedExistingIDs:Set<TeamEntityID> = []
        let choices = try Dictionary(uniqueKeysWithValues:team.members.map { member in
            guard let choice = projectArchiveTeamMemberChoices[member.ref] else {
                throw PlannerError.invalid("Выбери способ импорта для каждого участника команды.")
            }
            let portableChoice:PortableProjectTeamMemberImportChoice
            switch choice {
            case .createNew:
                portableChoice = .createNew
            case .existing(let memberID):
                guard availableMembers[memberID] != nil,selectedExistingIDs.insert(memberID).inserted else {
                    throw PlannerError.invalid(
                        "Каждого участника из архива нужно сопоставить с отдельным активным участником."
                    )
                }
                portableChoice = .existing(memberID)
            }
            return (member.ref,portableChoice)
        })
        return PortableProjectTeamImportResolution(
            destination_workspace_id:workspaceID,member_choices:choices
        )
    }

    func revealImportedProjectMaterials() {
        if FileManager.default.fileExists(atPath:importedProjectMaterialsDirectory.path) {
            NSWorkspace.shared.open(importedProjectMaterialsDirectory)
        } else {
            NSWorkspace.shared.open(dataDirectory)
        }
    }

    private func defaultImportedProjectName(_ original:String) -> String {
        let existing = Set(projectRecords.map { $0.name.folding(
            options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"ru_RU")
        ) })
        func isFree(_ value:String) -> Bool {
            !existing.contains(value.folding(
                options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"ru_RU")
            ))
        }
        if isFree(original) { return original }
        for number in 1...100_000 {
            let suffix = number == 1 ? " (импорт)" : " (импорт \(number))"
            var stem = original
            while stem.unicodeScalars.count + suffix.unicodeScalars.count > 60,!stem.isEmpty {
                stem.removeLast()
            }
            let candidate = stem + suffix
            if isFree(candidate) { return candidate }
        }
        return "Импортированный проект"
    }

    private func safeProjectArchiveFileName(_ name:String) -> String {
        let forbidden = CharacterSet(charactersIn:"/:\\")
        let components = name.unicodeScalars.map { forbidden.contains($0) ? "-" : String($0) }
        let cleaned = components.joined().trimmingCharacters(in:.whitespacesAndNewlines)
        return cleaned.isEmpty ? "Проект" : cleaned
    }

    func revealAutomaticBackups() {
        if FileManager.default.fileExists(atPath:automaticBackupDirectory.path) {
            NSWorkspace.shared.open(automaticBackupDirectory)
        } else {
            NSWorkspace.shared.open(dataDirectory)
        }
    }

    func revealRecoveryBackup(_ url:URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealData() { NSWorkspace.shared.selectFile(storeURL.path,inFileViewerRootedAtPath:dataDirectory.path) }
    func exportData() {
        guard store != nil else { return }
        let panel = NSSavePanel(); panel.title = "Экспорт данных"
        panel.nameFieldStringValue = "planner-\(PlannerClock.day())-\(Int(Date().timeIntervalSince1970)).json"
        panel.allowedContentTypes = [.json]; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url, let store else { return }
        let session = storeSession
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.pendingFileOperations -= 1 }
            do {
                let worker = self.storeWorker
                try await worker.read(session:session) {
                    try store.exportJSON(to:url)
                }
                self.notify("Экспорт данных сохранён")
            } catch {
                self.alert = AppAlert(message:error.localizedDescription)
            }
        }
    }
    func backupData() {
        guard store != nil else { return }
        let panel = NSSavePanel(); panel.title = "Резервная копия базы"
        panel.nameFieldStringValue = "planner-backup-\(PlannerClock.day())-\(Int(Date().timeIntervalSince1970)).sqlite3"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url, let store else { return }
        let session = storeSession
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.pendingFileOperations -= 1 }
            do {
                let worker = self.storeWorker
                try await worker.read(session:session) { try store.backup(to:url) }
                self.notify("Резервная копия сохранена")
            } catch {
                self.alert = AppAlert(message:error.localizedDescription)
            }
        }
    }
}
