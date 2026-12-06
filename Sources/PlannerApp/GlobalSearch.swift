import Foundation
import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

/// The searchable entity families exposed by the workspace-wide search.
enum GlobalSearchKind:String,CaseIterable,Identifiable,Sendable {
    case project
    case task
    case discussion
    case note
    case material

    var id:String { rawValue }
    var title:String {
        switch self {
        case .project:return "Проекты"
        case .task:return "Задачи"
        case .discussion:return "Обсуждения"
        case .note:return "Заметки"
        case .material:return "Материалы"
        }
    }
    var resultTitle:String {
        switch self {
        case .project:return "Проект"
        case .task:return "Задача"
        case .discussion:return "Комментарий"
        case .note:return "Заметка"
        case .material:return "Материал"
        }
    }
    fileprivate var rank:Int {
        switch self {
        case .project:return 0
        case .task:return 1
        case .discussion:return 2
        case .note:return 3
        case .material:return 4
        }
    }
}

enum GlobalSearchScope:String,CaseIterable,Identifiable,Sendable {
    case all
    case projects
    case tasks
    case discussions
    case notes
    case materials

    var id:String { rawValue }
    var title:String {
        switch self {
        case .all:return "Везде"
        case .projects:return "Проекты"
        case .tasks:return "Задачи"
        case .discussions:return "Обсуждения"
        case .notes:return "Заметки"
        case .materials:return "Материалы"
        }
    }
    fileprivate var kind:GlobalSearchKind? {
        switch self {
        case .all:return nil
        case .projects:return .project
        case .tasks:return .task
        case .discussions:return .discussion
        case .notes:return .note
        case .materials:return .material
        }
    }
}

/// Stable, persistence-backed identifiers are kept in the action instead of
/// view indices. Callers can therefore resolve the latest entity immediately
/// before navigation, even if a reload happened while the sheet was open.
enum GlobalSearchActionID:Hashable,Sendable {
    case project(projectID:Int64,name:String)
    case task(taskID:Int64,projectID:Int64?,projectName:String)
    case comment(commentID:TeamEntityID,projectID:Int64,taskID:Int64?,projectName:String)
    case note(noteID:Int64,projectID:Int64,projectName:String)
    case material(materialID:Int64,projectID:Int64,projectName:String)
}

struct GlobalSearchItem:Identifiable,Equatable,Sendable {
    let id:String
    let kind:GlobalSearchKind
    let title:String
    let subtitle:String
    let projectName:String
    let isProjectArchived:Bool
    let action:GlobalSearchActionID
}

struct GlobalSearchHit:Identifiable,Equatable,Sendable {
    let item:GlobalSearchItem
    let score:Int
    var id:String { item.id }
}

enum GlobalSearchNormalizer {
    private static let locale = Locale(identifier:"ru_RU")

    /// Case, width and diacritic insensitive normalization with punctuation
    /// collapsed to spaces. It keeps both Cyrillic and Latin letters intact.
    static func normalize(_ value:String) -> String {
        let folded = value.folding(
            options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
            locale:locale
        ).lowercased(with:locale)
        var scalars = String.UnicodeScalarView()
        var needsSpace = false
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if needsSpace,!scalars.isEmpty { scalars.append(" ") }
                scalars.append(scalar)
                needsSpace = false
            } else if !scalars.isEmpty {
                needsSpace = true
            }
        }
        return String(scalars)
    }
}

private struct GlobalSearchTeamTarget:Hashable {
    let kind:TeamAssignmentTargetKind
    let id:Int64
}

/// Immutable local index. No database or file access happens during search.
/// Rebuild it from the current AppModel snapshot whenever the sheet is opened.
struct GlobalSearchIndex:Sendable {
    private struct Entry:Sendable {
        let item:GlobalSearchItem
        let normalizedTitle:String
        let titleWords:Set<String>
        let normalizedProject:String
        let projectWords:Set<String>
        let normalizedDetails:String
        let allText:String
    }

    private let entries:[Entry]
    let items:[GlobalSearchItem]

    init(projects:[PlannerProject],tasks:[PlannerTask],planning:[ProjectPlanning],
         materials:[ProjectMaterial],comments:[ProjectComment] = [],
         teamDirectory:TeamDirectory = TeamDirectory()) {
        var projectsByID:[Int64:PlannerProject] = [:]
        for project in planning.map(\.project) { projectsByID[project.id] = project }
        for project in projects { projectsByID[project.id] = project }
        let orderedProjects = projectsByID.values.sorted {
            if $0.name != $1.name { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.id < $1.id
        }
        var projectByName:[String:PlannerProject] = [:]
        for project in orderedProjects {
            projectByName[GlobalSearchNormalizer.normalize(project.name)] = project
        }

        var taskPlanningByTaskID:[Int64:TaskPlanning] = [:]
        var stageNameByID:[Int64:String] = [:]
        var stagesByProjectID:[Int64:[ProjectStage]] = [:]
        for snapshot in planning {
            for taskPlanning in snapshot.task_planning {
                taskPlanningByTaskID[taskPlanning.task_id] = taskPlanning
            }
            for stage in snapshot.stages {
                stageNameByID[stage.id] = stage.name
                stagesByProjectID[stage.project_id,default:[]].append(stage)
            }
        }

        let memberByID = Dictionary(uniqueKeysWithValues:teamDirectory.members.map { ($0.id,$0) })
        let activeMembershipsByProject = Dictionary(grouping:teamDirectory.memberships.filter {
            !$0.metadata.isArchived
        },by:\.projectID)
        let assignmentsByTarget = Dictionary(grouping:teamDirectory.assignments) {
            GlobalSearchTeamTarget(kind:$0.targetKind,id:$0.targetID)
        }
        func assignments(_ kind:TeamAssignmentTargetKind,_ id:Int64) -> [ProjectTeamAssignment] {
            assignmentsByTarget[GlobalSearchTeamTarget(kind:kind,id:id),default:[]]
                .filter(\.isActive)
                .sorted { $0.id < $1.id }
        }
        func hasTypedHistory(_ kind:TeamAssignmentTargetKind,_ id:Int64,
                             _ responsibilities:Set<TeamResponsibilityKind>) -> Bool {
            assignmentsByTarget[GlobalSearchTeamTarget(kind:kind,id:id),default:[]].contains {
                responsibilities.contains($0.responsibility)
            }
        }
        func memberText(_ assignment:ProjectTeamAssignment) -> String {
            guard let member = memberByID[assignment.memberID] else { return "" }
            // The workspace-wide index must not reveal private contact data
            // through either result matching or query probing.
            return [
                member.displayName,member.jobTitle,
                Self.responsibilitySearchTitle(assignment.responsibility),
                member.isActive ? "активен" : "неактивен деактивирован"
            ].joined(separator:" ")
        }
        func assignmentText(_ values:[ProjectTeamAssignment]) -> String {
            values.map(memberText).joined(separator:" ")
        }
        func membershipText(_ projectID:Int64) -> String {
            activeMembershipsByProject[projectID,default:[]].compactMap { membership in
                guard let member = memberByID[membership.memberID] else { return nil }
                return [
                    member.displayName,member.jobTitle,
                    Self.membershipRoleSearchTitle(membership.role),
                    member.isActive ? "активен" : "неактивен деактивирован"
                ].joined(separator:" ")
            }.joined(separator:" ")
        }

        var result:[Entry] = []
        for project in orderedProjects {
            let ownerAssignments = assignments(.project,project.id).filter {
                $0.responsibility == .projectOwner
            }
            let hasTypedOwner = hasTypedHistory(.project,project.id,[.projectOwner])
            let typedOwner = ownerAssignments.compactMap { memberByID[$0.memberID]?.displayName }.first
            let stageTeamText = stagesByProjectID[project.id,default:[]].map { stage in
                let typed = assignments(.stage,stage.id).filter { $0.responsibility == .stageOwner }
                let people = hasTypedHistory(.stage,stage.id,[.stageOwner]) ?
                    assignmentText(typed) : stage.owner
                return "\(stage.name) \(people)"
            }.joined(separator:" ")
            result.append(Self.entry(
                item:GlobalSearchItem(
                    id:"project:\(project.id)",kind:.project,title:project.name,
                    subtitle:Self.projectSubtitle(
                        project,typedOwner:typedOwner,useTypedOwner:hasTypedOwner
                    ),projectName:project.name,
                    isProjectArchived:project.isArchived,
                    action:.project(projectID:project.id,name:project.name)
                ),
                details:[project.goal,project.definition_of_done,
                         hasTypedOwner ? assignmentText(ownerAssignments) : project.owner,
                         membershipText(project.id),stageTeamText,
                         Self.projectStateTitle(project.state),Self.archiveSearchText(project)]
            ))
        }

        var tasksByID:[Int64:PlannerTask] = [:]
        for snapshot in planning {
            for task in snapshot.tasks { tasksByID[task.id] = task }
        }
        // The top-level snapshot is authoritative when the same task appears
        // in ProjectPlanning and the global task collection.
        for task in tasks { tasksByID[task.id] = task }
        for task in tasksByID.values.sorted(by:{ $0.id < $1.id }) {
            let project = projectByName[GlobalSearchNormalizer.normalize(task.project)]
            let hierarchy = task.parent_task_id == nil ? "Основная задача" : "Подзадача"
            let taskPlanning = taskPlanningByTaskID[task.id]
            let teamAssignments = assignments(.task,task.id).filter {
                [.primaryAssignee,.collaborator,.watcher].contains($0.responsibility)
            }
            let hasTypedTeam = hasTypedHistory(
                .task,task.id,[.primaryAssignee,.collaborator,.watcher]
            )
            let status = Self.taskStatusTitle(task,planning:taskPlanning,tasksByID:tasksByID)
            result.append(Self.entry(
                item:GlobalSearchItem(
                    id:"task:\(task.id)",kind:.task,title:task.title,
                    subtitle:[task.project,hierarchy,status].joined(separator:" · "),
                    projectName:task.project,isProjectArchived:project?.isArchived == true,
                    action:.task(taskID:task.id,projectID:project?.id,projectName:task.project)
                ),
                details:[task.result,status,hierarchy,task.due_date,
                         taskPlanning.map { Self.taskPlanningSearchText(
                            $0,stageName:$0.stage_id.flatMap { stageNameByID[$0] },
                            includeLegacyAssignee:!hasTypedTeam
                         ) } ?? "",
                         assignmentText(teamAssignments),
                         project.map(Self.archiveSearchText) ?? ""]
            ))
        }

        let materialByID = Dictionary(uniqueKeysWithValues:materials.map { ($0.id,$0) })
        for comment in comments.sorted(by:{ lhs,rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id.storageValue < rhs.id.storageValue
        }) where !comment.isDeleted {
            guard let project = projectsByID[comment.projectID] else { continue }
            let task = comment.taskID.flatMap { tasksByID[$0] }
            let linkedMembers = (comment.mentionedMemberIDs + comment.memberLinkIDs)
                .compactMap { memberByID[$0]?.displayName }
            let linkedTasks = comment.taskLinkIDs.compactMap { tasksByID[$0]?.title }
            let linkedStages = comment.stageLinkIDs.compactMap { stageNameByID[$0] }
            let linkedMaterials = comment.materialLinkIDs.compactMap { materialByID[$0]?.display_name }
            let title = Self.commentResultTitle(comment.body)
            result.append(Self.entry(
                item:GlobalSearchItem(
                    id:"comment:\(comment.id.storageValue)",kind:.discussion,title:title,
                    subtitle:[project.name,task.map { "Задача: \($0.title)" } ?? "Проектное обсуждение",
                              comment.authorDisplayName].joined(separator:" · "),
                    projectName:project.name,isProjectArchived:project.isArchived,
                    action:.comment(
                        commentID:comment.id,projectID:project.id,taskID:comment.taskID,
                        projectName:project.name
                    )
                ),
                // Deleted comments are excluded above. Only display metadata
                // is indexed for linked materials; private paths/bookmarks and
                // member contact fields never enter the search corpus.
                details:[comment.body,comment.authorDisplayName,
                         linkedMembers.joined(separator:" "),linkedTasks.joined(separator:" "),
                         linkedStages.joined(separator:" "),linkedMaterials.joined(separator:" "),
                         Self.archiveSearchText(project)]
            ))
        }

        var notesByID:[Int64:ProjectNote] = [:]
        for snapshot in planning {
            for note in snapshot.notes { notesByID[note.id] = note }
        }
        for note in notesByID.values.sorted(by:{ $0.id < $1.id }) {
            guard let project = projectsByID[note.project_id] else { continue }
            let kind = Self.noteKindTitle(note.kind)
            let status = Self.noteStatusTitle(note.status)
            let teamAssignments = assignments(.note,note.id).filter {
                $0.responsibility == .noteOwner || $0.responsibility == .meetingParticipant
            }
            let hasTypedTeam = hasTypedHistory(.note,note.id,[.noteOwner,.meetingParticipant])
            result.append(Self.entry(
                item:GlobalSearchItem(
                    id:"note:\(note.id)",kind:.note,title:note.title,
                    subtitle:[project.name,kind,status].joined(separator:" · "),
                    projectName:project.name,isProjectArchived:project.isArchived,
                    action:.note(noteID:note.id,projectID:project.id,projectName:project.name)
                ),
                details:[note.body,hasTypedTeam ? "" : note.owner,
                         note.tags.joined(separator:" "),note.mitigation,
                         note.decision_rationale,
                         hasTypedTeam ? "" : note.participants.joined(separator:" "),
                         assignmentText(teamAssignments),
                         note.action_items.joined(separator:" "),status,kind,
                         Self.archiveSearchText(project)]
            ))
        }

        var materialsByID:[Int64:ProjectMaterial] = [:]
        for material in materials { materialsByID[material.id] = material }
        for material in materialsByID.values.sorted(by:{ $0.id < $1.id }) {
            guard let project = projectsByID[material.project_id] else { continue }
            let type = Self.materialTypeTitle(material)
            result.append(Self.entry(
                item:GlobalSearchItem(
                    id:"material:\(material.id)",kind:.material,title:material.display_name,
                    subtitle:"\(project.name) · \(type)",projectName:project.name,
                    isProjectArchived:project.isArchived,
                    action:.material(materialID:material.id,projectID:project.id,projectName:project.name)
                ),
                // Deliberately do not index last_known_path: a global result
                // must not reveal private folder names in matching behavior.
                details:[material.content_type,Self.archiveSearchText(project)]
            ))
        }

        entries = result
        items = result.map(\.item)
    }

    func search(_ query:String,scope:GlobalSearchScope = .all,limit:Int = 80) -> [GlobalSearchHit] {
        let normalizedQuery = GlobalSearchNormalizer.normalize(String(query.prefix(300)))
        guard !normalizedQuery.isEmpty,limit > 0 else { return [] }
        let queryTokens = normalizedQuery.split(separator:" ").map(String.init)
        return entries.compactMap { entry -> GlobalSearchHit? in
            if let kind = scope.kind,entry.item.kind != kind { return nil }
            guard queryTokens.allSatisfy({ entry.allText.contains($0) }) else { return nil }
            return GlobalSearchHit(item:entry.item,score:Self.score(
                entry,query:normalizedQuery,tokens:queryTokens
            ))
        }.sorted(by:Self.hitComesBefore).prefix(limit).map { $0 }
    }

    func count(for kind:GlobalSearchKind) -> Int { items.lazy.filter { $0.kind == kind }.count }

    private static func entry(item:GlobalSearchItem,details:[String]) -> Entry {
        let title = GlobalSearchNormalizer.normalize(item.title)
        let project = GlobalSearchNormalizer.normalize(item.projectName)
        let normalizedDetails = GlobalSearchNormalizer.normalize(details.joined(separator:" "))
        return Entry(
            item:item,normalizedTitle:title,titleWords:Set(title.split(separator:" ").map(String.init)),
            normalizedProject:project,projectWords:Set(project.split(separator:" ").map(String.init)),
            normalizedDetails:normalizedDetails,
            allText:[title,project,normalizedDetails].filter { !$0.isEmpty }.joined(separator:" ")
        )
    }

    private static func score(_ entry:Entry,query:String,tokens:[String]) -> Int {
        var result = 0
        if entry.normalizedTitle == query { result += 5_000 }
        else if entry.normalizedTitle.hasPrefix(query) { result += 4_000 }
        else if entry.normalizedTitle.contains(query) { result += 3_000 }
        if entry.normalizedProject == query { result += 900 }
        else if entry.normalizedProject.hasPrefix(query) { result += 650 }
        else if entry.normalizedProject.contains(query) { result += 450 }
        if entry.normalizedDetails.contains(query) { result += 320 }
        for token in tokens {
            if entry.titleWords.contains(token) { result += 240 }
            else if entry.titleWords.contains(where:{ $0.hasPrefix(token) }) { result += 170 }
            else if entry.normalizedTitle.contains(token) { result += 120 }
            if entry.projectWords.contains(token) { result += 80 }
            else if entry.normalizedProject.contains(token) { result += 45 }
            if entry.normalizedDetails.contains(token) { result += 25 }
        }
        // Prefer current work only when textual relevance is otherwise equal;
        // archived projects remain fully discoverable and visibly labelled.
        if !entry.item.isProjectArchived { result += 10 }
        return result
    }

    private static func hitComesBefore(_ lhs:GlobalSearchHit,_ rhs:GlobalSearchHit) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        if lhs.item.isProjectArchived != rhs.item.isProjectArchived { return !lhs.item.isProjectArchived }
        if lhs.item.kind.rank != rhs.item.kind.rank { return lhs.item.kind.rank < rhs.item.kind.rank }
        let titleOrder = lhs.item.title.localizedStandardCompare(rhs.item.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return lhs.item.id < rhs.item.id
    }

    private static func projectSubtitle(_ project:PlannerProject,typedOwner:String? = nil,
                                        useTypedOwner:Bool = false) -> String {
        var values = [projectStateTitle(project.state)]
        let owner = useTypedOwner ? (typedOwner ?? "") : project.owner
        if !owner.isEmpty { values.append(owner) }
        return values.joined(separator:" · ")
    }
    private static func archiveSearchText(_ project:PlannerProject) -> String {
        project.isArchived ? "архив архивный проект" : ""
    }
    private static func materialTypeTitle(_ material:ProjectMaterial) -> String {
        let fileExtension = (material.display_name as NSString).pathExtension
        if !fileExtension.isEmpty { return fileExtension.uppercased() }
        return "Файл проекта"
    }
    private static func commentResultTitle(_ body:String) -> String {
        let collapsed = body.split(whereSeparator:\.isWhitespace).joined(separator:" ")
        guard collapsed.count > 96 else { return collapsed }
        return String(collapsed.prefix(95))+"…"
    }
    private static func projectStateTitle(_ state:ProjectState) -> String {
        switch state {
        case .planned:return "Запланирован"
        case .active:return "В работе"
        case .paused:return "На паузе"
        case .completed:return "Завершён"
        }
    }
    private static func taskStatusTitle(_ task:PlannerTask,planning:TaskPlanning?,
                                        tasksByID:[Int64:PlannerTask]) -> String {
        let workflow = planning?.state ?? .automatic
        let blocked = !(planning?.manual_block_reason ?? "").isEmpty ||
            (planning?.predecessor_ids.contains { tasksByID[$0]?.status != "done" } ?? false)
        return taskExecutionStatus(
            taskStatus:task.status,workflowState:workflow,isBlocked:blocked
        ).title
    }
    private static func taskPlanningSearchText(_ planning:TaskPlanning,stageName:String?,
                                               includeLegacyAssignee:Bool = true) -> String {
        [
            workItemKindSearchTitle(planning.kind),planning.kind.rawValue,
            workflowSearchTitle(planning.state),planning.state.rawValue,
            includeLegacyAssignee ? planning.assignee : "",
            planning.labels.joined(separator:" "),planning.description,
            planning.manual_block_reason,stageName ?? "",planning.start_date,planning.due_date,
            scheduleModeSearchTitle(planning.schedule_mode),planning.schedule_mode.rawValue,
            planning.story_points > 0 ? "\(planning.story_points) story points" : ""
        ].joined(separator:" ")
    }
    private static func responsibilitySearchTitle(_ value:TeamResponsibilityKind) -> String {
        switch value {
        case .projectOwner:return "руководитель владелец проекта"
        case .stageOwner:return "ответственный за этап"
        case .primaryAssignee:return "основной исполнитель ответственный"
        case .collaborator:return "соисполнитель"
        case .watcher:return "наблюдатель"
        case .noteOwner:return "владелец автор заметки"
        case .meetingParticipant:return "участник встречи"
        }
    }
    private static func membershipRoleSearchTitle(_ value:ProjectMembershipRole) -> String {
        switch value {
        case .owner:return "владелец руководитель проекта"
        case .manager:return "менеджер проекта"
        case .member:return "участник команды"
        case .viewer:return "наблюдатель просмотр"
        }
    }
    private static func workItemKindSearchTitle(_ kind:ProjectWorkItemKind) -> String {
        switch kind {
        case .task:return "Задача"
        case .feature:return "Функция"
        case .bug:return "Ошибка"
        case .research:return "Исследование"
        case .technical_debt:return "Техдолг технический долг"
        case .documentation:return "Документация"
        case .testing:return "Тестирование"
        }
    }
    private static func workflowSearchTitle(_ state:ProjectWorkflowState) -> String {
        switch state {
        case .automatic:return "По статусу задачи"
        case .backlog:return "Бэклог"
        case .ready:return "Готова к работе"
        case .in_progress:return "В работе выполняется"
        case .review:return "Проверка кода ревью"
        case .testing:return "Тест тестирование"
        case .paused:return "На паузе"
        }
    }
    private static func scheduleModeSearchTitle(_ mode:ProjectScheduleMode) -> String {
        switch mode {
        case .automatic,.task:return "Обычная задача"
        case .milestone:return "Контрольная точка веха"
        }
    }
    private static func noteKindTitle(_ kind:ProjectNoteKind) -> String {
        switch kind {
        case .general:return "Заметка"
        case .requirement:return "Требование"
        case .decision:return "Решение"
        case .risk:return "Риск"
        case .meeting:return "Встреча"
        }
    }
    private static func noteStatusTitle(_ status:ProjectNoteStatus) -> String {
        switch status {
        case .draft:return "Черновик"
        case .active:return "В работе"
        case .resolved:return "Закрыта"
        case .archived:return "Архивная заметка"
        }
    }
}

@MainActor struct GlobalSearchSheet:View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @FocusState private var searchFocused:Bool
    @State private var query:String
    @State private var scope:GlobalSearchScope = .all

    let index:GlobalSearchIndex
    let onSelect:(GlobalSearchActionID)->Void
    let onDismiss:()->Void

    init(index:GlobalSearchIndex,initialQuery:String = "",
         onSelect:@escaping (GlobalSearchActionID)->Void,onDismiss:@escaping ()->Void = {}) {
        self.index = index
        self.onSelect = onSelect
        self.onDismiss = onDismiss
        _query = State(initialValue:initialQuery)
    }

    private var hits:[GlobalSearchHit] { index.search(query,scope:scope) }

    var body:some View {
        VStack(spacing:0) {
            header
            Divider()
            searchControls
            Divider()
            results
        }
        .frame(minWidth:layout.scaled(680),idealWidth:layout.scaled(760),minHeight:layout.scaled(520))
        .background(Color(nsColor:.windowBackgroundColor))
        .accessibilityIdentifier("planner.globalSearch.sheet")
        .onAppear { searchFocused = true }
    }

    private var header:some View {
        HStack(spacing:layout.scaled(13)) {
            IconTile(symbol:"magnifyingglass",tint:PlannerTheme.blue,size:42)
            VStack(alignment:.leading,spacing:layout.scaled(3)) {
                Text("Поиск по всему пространству").plannerFont(size:19,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("Проекты, задачи, обсуждения, заметки и материалы")
                    .plannerFont(size:11).foregroundStyle(.secondary)
            }
            Spacer(minLength:0)
            Button(action:close) {
                Image(systemName:"xmark.circle.fill").plannerFont(size:19).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).accessibilityLabel("Закрыть глобальный поиск").help("Закрыть")
            .keyboardShortcut(.escape,modifiers:[])
        }.padding(layout.scaled(20))
    }

    private var searchControls:some View {
        VStack(spacing:layout.scaled(13)) {
            HStack(spacing:layout.scaled(9)) {
                Image(systemName:"magnifyingglass").plannerFont(size:14).foregroundStyle(.secondary)
                TextField("Название, комментарий, проект или файл",text:$query)
                    .plannerFont(size:14).textFieldStyle(.plain).focused($searchFocused)
                    .accessibilityLabel("Глобальный поиск")
                    .accessibilityIdentifier("planner.globalSearch.query")
                    .onSubmit { if let first = hits.first { select(first.item) } }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName:"xmark.circle.fill").plannerFont(size:14).foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Очистить запрос").help("Очистить")
                }
            }
            .padding(.horizontal,layout.scaled(14)).frame(height:layout.scaled(46))
            .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:layout.scaled(11)))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(11)).strokeBorder(Color.primary.opacity(0.08)))
            Picker("Область поиска",selection:$scope) {
                ForEach(GlobalSearchScope.allCases) { value in Text(value.title).tag(value) }
            }
            .pickerStyle(.segmented).labelsHidden().plannerFont(size:11)
        }.padding(.horizontal,layout.scaled(20)).padding(.vertical,layout.scaled(16))
    }

    @ViewBuilder private var results:some View {
        if GlobalSearchNormalizer.normalize(query).isEmpty {
            VStack(spacing:layout.scaled(18)) {
                EmptyState(
                    symbol:"text.magnifyingglass",title:"Найди нужный контекст",
                    text:"Введи несколько слов. Поиск учитывает заголовки и содержимое, а результат откроется в исходном проекте."
                )
                HStack(spacing:layout.scaled(8)) {
                    ForEach(GlobalSearchKind.allCases) { kind in
                        MetadataBadge(text:"\(kind.title): \(index.count(for:kind))")
                    }
                }.padding(.bottom,layout.scaled(20))
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        } else if hits.isEmpty {
            EmptyState(
                symbol:"magnifyingglass",title:"Ничего не найдено",
                text:"Измени запрос или выбери поиск «Везде»."
            ).frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            VStack(spacing:0) {
                HStack {
                    Text("Найдено: \(hits.count)").plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
                    Spacer()
                    Text("↩ открыть первый результат").plannerFont(size:10).foregroundStyle(.tertiary)
                }.padding(.horizontal,layout.scaled(20)).padding(.vertical,layout.scaled(10))
                ScrollView {
                    LazyVStack(spacing:layout.scaled(7)) {
                        ForEach(hits) { hit in resultRow(hit.item) }
                    }.padding(.horizontal,layout.scaled(14)).padding(.bottom,layout.scaled(16))
                }
            }
        }
    }

    private func resultRow(_ item:GlobalSearchItem) -> some View {
        Button { select(item) } label: {
            HStack(spacing:layout.scaled(12)) {
                IconTile(symbol:symbol(for:item.kind),tint:tint(for:item.kind),size:38)
                VStack(alignment:.leading,spacing:layout.scaled(4)) {
                    HStack(spacing:layout.scaled(7)) {
                        Text(item.title).plannerFont(size:13,weight:.semibold).lineLimit(1)
                        Text(item.kind.resultTitle.uppercased()).plannerFont(size:8,weight:.semibold)
                            .foregroundStyle(.secondary)
                        if item.isProjectArchived {
                            MetadataBadge(text:"Архив проекта",color:.orange)
                        }
                    }
                    Text(item.subtitle).plannerFont(size:10).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength:layout.scaled(8))
                Image(systemName:"chevron.right").plannerFont(size:10,weight:.semibold).foregroundStyle(.tertiary)
            }
            .padding(.horizontal,layout.scaled(12)).padding(.vertical,layout.scaled(10))
            .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(12)))
            .contentShape(RoundedRectangle(cornerRadius:layout.scaled(12)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(item))
        .help("Открыть \(item.kind.resultTitle.lowercased())")
    }

    private func symbol(for kind:GlobalSearchKind) -> String {
        switch kind {
        case .project:return "folder"
        case .task:return "checklist"
        case .discussion:return "bubble.left.and.bubble.right"
        case .note:return "note.text"
        case .material:return "doc"
        }
    }
    private func tint(for kind:GlobalSearchKind) -> Color {
        switch kind {
        case .project,.task:return PlannerTheme.blue
        case .discussion:return .indigo
        case .note:return .teal
        case .material:return .purple
        }
    }
    private func accessibilityLabel(_ item:GlobalSearchItem) -> String {
        [item.kind.resultTitle,item.title,item.subtitle,item.isProjectArchived ? "Проект в архиве" : nil]
            .compactMap { $0 }.joined(separator:", ")
    }
    private func select(_ item:GlobalSearchItem) {
        onSelect(item.action)
        dismiss()
    }
    private func close() {
        onDismiss()
        dismiss()
    }
}
