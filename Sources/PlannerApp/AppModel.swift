import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Darwin
#if canImport(PlannerCore)
import PlannerCore
#endif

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
/// project entity. The store does not currently expose an activity journal in
/// its snapshot, so the overview deliberately reports only what its timestamps
/// can prove instead of inventing an author or a detailed event description.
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
    case assigned(String)
    case unassigned
}

/// Remaining executable work grouped by the task-level assignee. A missing
/// assignee stays explicit so the overview can expose work that still needs an
/// owner instead of silently hiding it from a team summary.
struct ProjectOverviewWorkload:Identifiable,Equatable,Sendable {
    let assignee:String?
    let taskCount:Int
    let remainingMinutes:Int

    var id:String {
        if let assignee { return "assigned:\(canonicalProjectPersonName(assignee))" }
        return "unassigned"
    }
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
         actionableTasks:[PlannerTask],readyTasks:[PlannerTask]) {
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
            notes:self.notes
        )

        self.actionableTasks = Self.orderedTasks(actionableTasks.filter {
            $0.project == projectName && $0.status == "todo"
        })
        workloads = Self.workloads(tasks:self.actionableTasks,taskPlanning:matchingPlanning)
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
                                         taskPlanning:[TaskPlanning],notes:[ProjectNote]) -> [String] {
        var result:[String] = []
        var canonical:Set<String> = []
        let candidates = [projectOwner] + stages.map(\.owner) + taskPlanning.map(\.assignee) + notes.map(\.owner)
        for candidate in candidates {
            let display = candidate.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            let key = canonicalProjectPersonName(display)
            guard canonical.insert(key).inserted else { continue }
            result.append(display)
        }
        return result
    }

    private static func workloads(tasks:[PlannerTask],taskPlanning:[TaskPlanning])
        -> [ProjectOverviewWorkload] {
        var planningByTask:[Int64:TaskPlanning] = [:]
        for planning in taskPlanning { planningByTask[planning.task_id] = planning }
        var grouped:[ProjectOverviewWorkloadKey:(
            assignee:String?,taskCount:Int,remainingMinutes:Int
        )] = [:]
        for task in tasks {
            let rawAssignee = planningByTask[task.id]?.assignee ?? ""
            let display = rawAssignee.trimmingCharacters(in:.whitespacesAndNewlines)
            let assignee:String? = display.isEmpty ? nil : display
            let key:ProjectOverviewWorkloadKey = assignee.map {
                .assigned(canonicalProjectPersonName($0))
            } ?? .unassigned
            let current = grouped[key] ?? (assignee,0,0)
            grouped[key] = (
                current.assignee,current.taskCount+1,current.remainingMinutes+task.minutes
            )
        }
        return grouped.values.map {
            ProjectOverviewWorkload(
                assignee:$0.assignee,taskCount:$0.taskCount,remainingMinutes:$0.remainingMinutes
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
struct AppAlert:Identifiable { let id = UUID(); var message:String }

struct StoreSnapshot:Sendable {
    let projects:[PlannerProject]
    let materials:[ProjectMaterial]
    let projectPlanning:[ProjectPlanning]
    let tasks:[PlannerTask]
    let messages:[ChatMessage]
    let plan:DayPlan?
}
private struct OpenedStore:Sendable {
    let store:PlannerStore
    let backupURL:URL?
    let snapshot:StoreSnapshot?
    let snapshotError:String?
}
private struct ChatStart:Sendable {
    let history:[ChatMessage]
    let tasks:[PlannerTask]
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

    var decision:PlannerTerminationDecision {
        hasUnsavedTaskEditorChanges || hasUnsavedProjectEditorChanges || hasUnsentChatText || isOpeningStore || isSavingTask ||
            isSavingPlan || isChatBusy || hasPendingStoreMutation || hasPendingFileOperation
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
    func open(session:Int,url:URL,day:String,factory:AppStoreFactory,loader:AppSnapshotLoader) throws -> OpenedStore {
        try requireSession(session)
        try Task.checkCancellation()
        do {
            let candidate = try factory(url)
            do {
                let snapshot = try loader(candidate,day)
                try Task.checkCancellation()
                try requireSession(session)
                writesAllowed = true
                return OpenedStore(store:candidate,backupURL:candidate.initialBackupURL,snapshot:snapshot,snapshotError:nil)
            } catch is CancellationError {
                if session == activeSession { writesAllowed = false }
                throw CancellationError()
            } catch {
                try requireSession(session)
                writesAllowed = false
                return OpenedStore(store:candidate,backupURL:candidate.initialBackupURL,
                                   snapshot:nil,snapshotError:error.localizedDescription)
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
    func write<T:Sendable>(session:Int,_ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        guard writesAllowed else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        try Task.checkCancellation()
        do { return try operation() }
        catch {
            if session == activeSession, isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
    func writeEvenIfCancelled<T:Sendable>(session:Int,_ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        guard writesAllowed else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        do { return try operation() }
        catch {
            if session == activeSession, isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
}

@MainActor final class AppModel:ObservableObject {
    @Published var page:PlannerPage = .today
    @Published var projectRecords:[PlannerProject] = []
    @Published var projectMaterials:[ProjectMaterial] = []
    @Published private(set) var projectPlannings:[ProjectPlanning] = []
    @Published private(set) var projectMaterialAvailabilityByID:[Int64:ProjectMaterialAvailability] = [:]
    @Published var tasks:[PlannerTask] = []
    @Published var messages:[ChatMessage] = []
    @Published var plan:DayPlan?
    @Published var selectedDate = Date()
    @Published var planSettings:PlanSettings
    @Published var taskStatus = "todo"
    @Published var projectFilter = ""
    @Published var projectPath:[ProjectRoute] = []
    @Published var search = ""
    @Published var editor:TaskEditorItem?
    @Published var showSettings = false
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
    @Published private(set) var pendingFileOperations = 0
    private let storeURL:URL
    private let storeFactory:AppStoreFactory
    private let snapshotLoader:AppSnapshotLoader
    private let client:AppModelClient
    private let materialFileClient:ProjectMaterialFileClient
    private let storeWorker = StoreWorker()
    private var generation:Task<Void,Never>?
    private var toastTask:Task<Void,Never>?
    private var openTask:Task<Void,Never>?
    private var reloadTask:Task<Void,Never>?
    private var materialResolutionTasks:[Int64:Task<Void,Never>] = [:]
    private var materialResolutionGeneration:[Int64:Int] = [:]
    private var resolvedProjectMaterialURLs:[Int64:URL] = [:]
    private var openRequest = 0
    private var reloadRequest = 0
    private var storeSession = 0
    private var planningMutationTokens:Set<UUID> = []
    private var dirtyTaskEditorID:UUID?
    private var dirtyProjectEditorIDs:Set<UUID> = []
    private var hasLoadedSuccessfulSnapshot = false
    init(storeURL:URL = PlannerStore.defaultURL,
         client:AppModelClient = .live(),
         storeFactory:@escaping AppStoreFactory = { try PlannerStore(url:$0) },
         snapshotLoader:@escaping AppSnapshotLoader = { try AppModel.loadSnapshot(from:$0,day:$1) },
         materialFileClient:ProjectMaterialFileClient = .live,
         automaticallyOpen:Bool = true) {
        self.storeURL = storeURL
        self.client = client
        self.storeFactory = storeFactory
        self.snapshotLoader = snapshotLoader
        self.materialFileClient = materialFileClient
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
            guard task.status == "todo", !hasArchivedAncestor(task) else { return false }
            if task.parent_task_id != nil { return true }
            return subtasks(of:task,includeArchived:false).isEmpty
        }
    }
    var projects:[String] {
        Array(Set(projectRecords.map(\.name)).union(rootTasks.map(\.project)))
            .sorted(by:projectNameComesBefore)
    }
    var projectSummaries:[ProjectSummary] {
        projects.map { project in
            let projectTasks = rootTasks.filter { $0.project == project }
            return ProjectSummary(
                name:project,
                activeCount:projectTasks.filter { $0.status == "todo" }.count,
                completedCount:projectTasks.filter { $0.status == "done" }.count,
                archivedCount:projectTasks.filter { $0.status == "archived" }.count,
                remainingMinutes:activeTasks.filter { $0.project == project }.reduce(0) { $0 + $1.minutes }
            )
        }.sorted { projectNameComesBefore($0.name,$1.name) }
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
        if let currentProjectName { return currentProjectName }
        if page == .tasks, !projectFilter.isEmpty { return projectFilter }
        return "Личное"
    }
    var filteredTasks:[PlannerTask] {
        rootTasks.filter { t in
            let matchingChild = subtasks(of:t,includeArchived:taskStatus == "archived").contains { child in
                [child.title,child.result].contains { $0.localizedCaseInsensitiveContains(search) }
            }
            return t.status == taskStatus && (projectFilter.isEmpty || t.project == projectFilter) &&
            (search.isEmpty || [t.title,t.project,t.result].contains{$0.localizedCaseInsensitiveContains(search)} || matchingChild)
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
    var dataReady:Bool { store != nil && startupError == nil && !isOpeningStore && !isReloading }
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
    func projectOverviewState(named project:String,
                              today:String = PlannerClock.day()) -> ProjectOverviewState {
        let record = projectRecord(named:project)
        let summary = projectSummaries.first { $0.name == project } ?? ProjectSummary(
            name:project,activeCount:0,completedCount:0,archivedCount:0,remainingMinutes:0
        )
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
            readyTasks:readyTasks
        )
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
        dataReady && projectRecord(named:project) != nil && !isPlanningPending(project:project)
    }
    func canMutatePlanning(project:String,taskIDs:Set<Int64>) -> Bool {
        canMutatePlanning(project:project) && taskIDs.isDisjoint(with:pendingPlanningTaskIDs)
    }
    func canMutatePlanning(task:PlannerTask) -> Bool {
        self.task(id:task.id) != nil && canMutatePlanning(project:task.project)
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
    func isTaskMutationPending(_ task:PlannerTask) -> Bool { pendingTaskMutationIDs.contains(task.id) }
    func isTaskFamilyMutationPending(_ task:PlannerTask) -> Bool {
        !familyTaskIDs(for:task).isDisjoint(with:pendingTaskMutationIDs)
    }
    private func familyTaskIDs(for task:PlannerTask) -> Set<Int64> {
        let root = parent(of:task) ?? task
        return Set([root.id] + tasks.filter { $0.parent_task_id == root.id }.map(\.id))
    }
    private func hasArchivedAncestor(_ task:PlannerTask) -> Bool {
        guard let parent = parent(of:task) else { return false }
        return parent.status == "archived"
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
            hasPendingFileOperation:pendingFileOperations > 0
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
        if dirty { dirtyProjectEditorIDs.insert(editorID) }
        else { dirtyProjectEditorIDs.remove(editorID) }
        hasUnsavedProjectEditorChanges = !dirtyProjectEditorIDs.isEmpty
    }
    func projectEditorDidDisappear(editorID:UUID) {
        dirtyProjectEditorIDs.remove(editorID)
        hasUnsavedProjectEditorChanges = !dirtyProjectEditorIDs.isEmpty
    }
    func showTasks() {
        projectFilter = ""
        search = ""
        taskStatus = "todo"
        page = .tasks
    }
    func showProjects() {
        projectPath = []
        page = .projects
    }
    func showProject(_ project:String) {
        guard projects.contains(project) else { return }
        projectPath = [.project(project)]
        page = .projects
    }
    func showTaskDetails(_ task:PlannerTask) {
        guard let current = tasks.first(where:{ $0.id == task.id }) else { return }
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
        guard projects.contains(project) else { return }
        projectFilter = project
        taskStatus = "archived"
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
        openTask?.cancel(); reloadTask?.cancel(); generation?.cancel(); cancelMaterialResolutions(); reloadRequest += 1
        cancelPendingPlanningMutations()
        isOpeningStore = true; isReloading = false; startupError = nil; recoveryError = nil
        openTask = Task { [weak self] in
            do {
                guard let worker = self?.storeWorker else { return }
                await worker.beginSession(session)
                let opened = try await worker.open(session:session,url:url,day:day,factory:factory,loader:loader)
                try Task.checkCancellation()
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.isOpeningStore = false
                self.store = opened.store
                self.backupPath = opened.backupURL?.path
                if let snapshot = opened.snapshot {
                    self.startupError = nil; self.recoveryError = nil
                    if self.selectedDay == day { self.apply(snapshot,day:day,resetForm:true) }
                    else { try self.reload(resetForm:true) }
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
        return StoreSnapshot(
            projects:snapshot.projects,
            materials:snapshot.project_materials,
            projectPlanning:snapshot.project_planning,
            tasks:snapshot.tasks,
            messages:snapshot.messages,
            plan:snapshot.day_plan
        )
    }
    private func enterRecovery(_ message:String,store:PlannerStore) {
        generation?.cancel()
        reloadTask?.cancel()
        cancelMaterialResolutions()
        cancelPendingPlanningMutations()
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
            clearInMemorySnapshot()
            recoveryError = nil
        }
        startupError = message
    }
    private func clearInMemorySnapshot() {
        projectRecords = []; projectMaterials = []; projectPlannings = []
        projectMaterialAvailabilityByID = [:]; resolvedProjectMaterialURLs = [:]
        tasks = []; messages = []; plan = nil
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
        tasks = snapshot.tasks; messages = snapshot.messages; plan = snapshot.plan
        if resetForm, let plan = snapshot.plan { planSettings = plan.settings }
        planSettings.day = day
        if !projectFilter.isEmpty && !projects.contains(projectFilter) { projectFilter = "" }
        reconcileProjectPath()
        beginMaterialAvailabilityRefresh()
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

            if let input = resolution.refreshedInput {
                do {
                    let refreshed = try await self.storeWorker.write(session:session) {
                        try store.refreshProjectMaterial(id:material.id,input:input)
                    }
                    guard !Task.isCancelled,self.materialResolutionGeneration[material.id] == generation,
                          self.storeSession == session,self.store === store else { return }
                    self.mergeProjectMaterials([refreshed])
                } catch is CancellationError {
                    return
                } catch {
                    guard self.storeSession == session,self.store === store else { return }
                    if !self.enterRecoveryIfNeeded(error,store:store,session:session),action != nil {
                        self.alert = AppAlert(message:error.localizedDescription)
                    }
                    return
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
        guard dataReady,projectRecord(named:project) != nil else { return }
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
        guard !pendingProjectMaterialProjects.contains(projectRecord.id) else { return }
        let session = storeSession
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
                let saved = try await self.storeWorker.write(session:session) {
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
        guard dataReady,let store else { return }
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
        let client = materialFileClient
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
                let saved = try await self.storeWorker.write(session:session) {
                    try store.refreshProjectMaterial(id:material.id,input:input)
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
        guard dataReady,let store else { return }
        guard projectMaterials.contains(where:{ $0.id == material.id }),
              !pendingProjectMaterialIDs.contains(material.id) else { return }
        let session = storeSession
        pendingProjectMaterialIDs.insert(material.id)
        pendingStoreMutations += 1
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingProjectMaterialIDs.remove(material.id)
                self.pendingStoreMutations = max(0,self.pendingStoreMutations-1)
            }
            do {
                try await self.storeWorker.write(session:session) {
                    try store.removeProjectMaterial(id:material.id)
                }
                guard self.storeSession == session,self.store === store else { return }
                self.materialResolutionTasks[material.id]?.cancel()
                self.materialResolutionTasks[material.id] = nil
                self.materialResolutionGeneration[material.id,default:0] += 1
                self.projectMaterials.removeAll { $0.id == material.id }
                self.projectMaterialAvailabilityByID[material.id] = nil
                self.resolvedProjectMaterialURLs[material.id] = nil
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
        if case .project(let project) = projectPath.last, !projects.contains(project) { projectPath = [] }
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
        guard !isSavingProject else {
            throw PlannerError.invalid("Другой проект уже сохраняется.")
        }
        let session = storeSession
        isSavingProject = true
        pendingStoreMutations += 1
        defer {
            isSavingProject = false
            pendingStoreMutations = max(0,pendingStoreMutations-1)
        }
        do {
            let changed = try await storeWorker.write(session:session) {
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
    func newSubtask(for parent:PlannerTask) {
        guard dataReady, parent.parent_task_id == nil, parent.status == "todo" else { return }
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
        let session = storeSession
        guard !isSavingTask else { return }
        isSavingTask = true
        defer { isSavingTask = false }
        do {
            try await storeWorker.write(session:session) {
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
            taskStatus = "todo"
            projectFilter = ""
            search = ""
        }
        editor = nil
        do { try reload() } catch { alert = AppAlert(message:"Задача сохранена, но обновить экран не удалось: \(error.localizedDescription)") }
        notify(item.parentTaskID == nil ? "Задача сохранена на этом Mac" : "Подзадача сохранена на этом Mac")
    }
    private func mutate(taskIDs:Set<Int64> = [],_ operation:@escaping @Sendable (PlannerStore) throws -> Void,successMessage:String? = nil) {
        guard dataReady, let store else { alert = AppAlert(message:"Данные сейчас доступны только для восстановления."); return }
        guard taskIDs.isDisjoint(with:pendingTaskMutationIDs) else { return }
        let session = storeSession
        pendingStoreMutations += 1
        pendingTaskMutationIDs.formUnion(taskIDs)
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingStoreMutations -= 1
                self.pendingTaskMutationIDs.subtract(taskIDs)
            }
            do {
                try await self.storeWorker.write(session:session) { try operation(store) }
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
        let schedulingChanged = previous.state != current.state
        guard renamed || schedulingChanged else { return }
        if renamed {
            if projectFilter == previous.name { projectFilter = current.name }
            if planSettings.project == previous.name { planSettings.project = current.name }
        }
        if current.state != .active,planSettings.project == current.name {
            planSettings.project = ""
        }
        if let plan,
           plan.settings.project.isEmpty || plan.settings.project == previous.name ||
            plan.settings.project == current.name {
            self.plan = nil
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
              noteIDs.isDisjoint(with:pendingProjectNoteIDs) else {
            throw PlannerError.invalid("Изменение этого проекта уже сохраняется.")
        }
        let token = UUID()
        let session = storeSession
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
            let changed = try await storeWorker.write(session:session) { try operation(store) }
            guard storeSession == session,self.store === store,
                  planningMutationTokens.contains(token) else { throw CancellationError() }
            mergeProjectPlanning(changed)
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
              taskIDs.isDisjoint(with:pendingPlanningTaskIDs) else { return }
        let token = UUID()
        let session = storeSession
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
                let changed = try await self.storeWorker.write(session:session) { try operation(store) }
                guard self.storeSession == session,self.store === store,
                      self.planningMutationTokens.contains(token) else { return }
                self.mergeProjectPlanning(changed)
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
    func saveProjectStage(in project:String,stage:ProjectStage?,input:ProjectStageInput,
                          at position:Int? = nil) async throws {
        guard let projectRecord = projectRecord(named:project) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let stage,stage.project_id != projectRecord.id {
            throw PlannerError.invalid("Этап относится к другому проекту.")
        }
        _ = try await mutateProjectSlice(projectID:projectRecord.id) { store in
            if let stage {
                _ = try store.updateProjectStage(id:stage.id,input:input,position:position)
            } else {
                _ = try store.createProjectStage(input:input,to:projectRecord.id,at:position)
            }
            return try store.projectPlanning(projectID:projectRecord.id)
        }
        notify(stage == nil ? "Этап добавлен" : "Этап сохранён")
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
    func saveProjectNote(in project:String,note:ProjectNote?,input:ProjectNoteInput,
                         at position:Int? = nil) async throws {
        guard let projectRecord = projectRecord(named:project) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        if let note,note.project_id != projectRecord.id {
            throw PlannerError.invalid("Заметка относится к другому проекту.")
        }
        let noteIDs = note.map { Set([$0.id]) } ?? []
        _ = try await mutateProjectSlice(projectID:projectRecord.id,noteIDs:noteIDs) { store in
            if let note {
                _ = try store.updateProjectNote(id:note.id,input:input,position:position)
            } else {
                _ = try store.addProjectNote(input:input,to:projectRecord.id,at:position)
            }
            return try store.projectPlanning(projectID:projectRecord.id)
        }
        notify(note == nil ? "Заметка добавлена" : "Заметка сохранена")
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
        remainingMinutes:Int,priority:Int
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
        let changed = try await mutateProjectSlice(
            projectID:project.id,taskIDs:Set(normalizedPredecessors+[current.id])
        ) { store in
            try store.updateTaskPlanning(
                taskID:current.id,stageID:stageID,startDate:normalizedStart,dueDate:normalizedDue,
                manualBlockReason:normalizedReason,predecessorIDs:normalizedPredecessors,
                details:normalizedDetails,remainingMinutes:remainingMinutes,priority:priority
            )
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
            try store.updateTask(id:task.id,input:task.input,stateChange:stateChange)
        },successMessage:reopensParent ? "Подзадача и родительская задача снова в работе"
          : task.status == "done" ? (task.parent_task_id == nil ? "Задача снова в работе" : "Подзадача снова в работе")
          : task.parent_task_id == nil ? "Готово. Результат отмечен" : "Подзадача выполнена")
    }
    func archive(_ task:PlannerTask) {
        mutate(taskIDs:familyTaskIDs(for:task),{
            try $0.updateTask(id:task.id,input:task.input,stateChange:.archived)
        },
               successMessage:task.parent_task_id == nil ? "Задача перемещена в архив" : "Подзадача перемещена в архив")
    }
    func restore(_ task:PlannerTask) {
        let affected = familyTaskIDs(for:task)
        mutate(taskIDs:affected,{
            try $0.updateTask(id:task.id,input:task.input,stateChange:.inProgress)
        },
               successMessage:task.parent_task_id == nil ? "Задача возвращена в работу" : "Подзадача возвращена в работу")
    }
    func moveSubtask(_ task:PlannerTask,direction:Int) {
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
        mutate { try $0.discardDraft(id:draft.id) }
    }
    func savePlan() {
        guard dataReady, !isSavingPlan, let store else { return }
        var proposedSettings = planSettings; proposedSettings.day = selectedDay
        let settings = proposedSettings
        let day = settings.day
        let session = storeSession
        isSavingPlan = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPlan = false }
            do {
                let saved = try await self.storeWorker.write(session:session) { try store.savePlan(settings) }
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
        isSavingPlan = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPlan = false }
            do {
                try await self.storeWorker.write(session:session) { try store.deletePlan(day:day) }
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
        let session = storeSession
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
                    let start = try await self.storeWorker.write(session:session) {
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
                    _ = try await self.storeWorker.write(session:session) {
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
                            _ = try await self.storeWorker.writeEvenIfCancelled(session:session) {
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
    func revealData() { NSWorkspace.shared.selectFile(storeURL.path,inFileViewerRootedAtPath:dataDirectory.path) }
    func exportData() {
        guard store != nil else { return }
        let panel = NSSavePanel(); panel.title = "Экспорт данных"
        panel.nameFieldStringValue = "andrey-planner-\(PlannerClock.day())-\(Int(Date().timeIntervalSince1970)).json"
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
