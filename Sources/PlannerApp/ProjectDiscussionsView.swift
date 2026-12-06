import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

/// Discussion presentation stays independent from project notes and assistant
/// messages. These values only describe which persisted comment scope is
/// visible; no comment content is copied into another feature.
private enum ProjectDiscussionFilter:Hashable {
    case all
    case project
    case task(Int64)

    var taskID:Int64? {
        guard case .task(let id) = self else { return nil }
        return id
    }
}

private enum ProjectDiscussionFocus:Hashable {
    case search
    case composer
}

private struct ProjectDiscussionComposerState:Equatable {
    var body = ""
    var taskID:Int64?
    var parentCommentID:TeamEntityID?
    var mentionedMemberIDs:Set<TeamEntityID> = []
    var memberLinkIDs:Set<TeamEntityID> = []
    var taskLinkIDs:Set<Int64> = []
    var stageLinkIDs:Set<Int64> = []
    var materialLinkIDs:Set<Int64> = []

    init() {}

    init(comment:ProjectComment) {
        body = comment.body
        taskID = comment.taskID
        parentCommentID = comment.parentCommentID
        mentionedMemberIDs = Set(comment.mentionedMemberIDs)
        memberLinkIDs = Set(comment.memberLinkIDs)
        taskLinkIDs = Set(comment.taskLinkIDs)
        stageLinkIDs = Set(comment.stageLinkIDs)
        materialLinkIDs = Set(comment.materialLinkIDs)
    }

    var input:ProjectCommentInput {
        ProjectCommentInput(
            body:body,taskID:taskID,parentCommentID:parentCommentID,
            mentionedMemberIDs:mentionedMemberIDs.sorted(),
            memberLinkIDs:memberLinkIDs.sorted(),taskLinkIDs:taskLinkIDs.sorted(),
            stageLinkIDs:stageLinkIDs.sorted(),materialLinkIDs:materialLinkIDs.sorted()
        )
    }

    var hasMetadata:Bool {
        !mentionedMemberIDs.isEmpty || !memberLinkIDs.isEmpty || !taskLinkIDs.isEmpty ||
            !stageLinkIDs.isEmpty || !materialLinkIDs.isEmpty
    }
}

/// Pure helpers are intentionally testable without launching AppKit. They keep
/// root/reply ordering deterministic and ensure a search hit can reveal its
/// whole thread instead of appearing as an orphaned reply.
enum ProjectDiscussionPresentation {
    static func orderedProjectTasks(_ tasks:[PlannerTask],project:String) -> [PlannerTask] {
        tasks.filter { $0.project == project }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func selectableProjectTasks(_ tasks:[PlannerTask],project:String) -> [PlannerTask] {
        orderedProjectTasks(tasks,project:project).filter { $0.status != "archived" }
    }

    static func historicalDiscussionTasks(
        _ tasks:[PlannerTask],project:String,comments:[ProjectComment]
    ) -> [PlannerTask] {
        let discussedTaskIDs = Set(comments.compactMap(\.taskID))
        return orderedProjectTasks(tasks,project:project).filter {
            $0.status == "archived" && discussedTaskIDs.contains($0.id)
        }
    }

    static func sorted(_ comments:[ProjectComment]) -> [ProjectComment] {
        comments.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.storageValue < $1.id.storageValue
        }
    }

    static func comments(_ comments:[ProjectComment],matching filterTaskID:Int64?,
                         projectOnly:Bool) -> [ProjectComment] {
        sorted(comments.filter { comment in
            if projectOnly { return comment.taskID == nil }
            guard let filterTaskID else { return true }
            return comment.taskID == filterTaskID
        })
    }

    static func rootID(for comment:ProjectComment,in comments:[ProjectComment]) -> TeamEntityID {
        let byID = Dictionary(uniqueKeysWithValues:comments.map { ($0.id,$0) })
        var current = comment
        var visited:Set<TeamEntityID> = [comment.id]
        while let parentID = current.parentCommentID,let parent = byID[parentID] {
            // Core rejects cycles, but presentation must still terminate if it
            // receives a damaged or partially restored snapshot.
            guard visited.insert(parent.id).inserted else { return comment.id }
            current = parent
        }
        return current.id
    }

    static func roots(in comments:[ProjectComment]) -> [ProjectComment] {
        sorted(comments.filter { $0.parentCommentID == nil })
    }

    static func replies(to root:ProjectComment,in comments:[ProjectComment]) -> [ProjectComment] {
        sorted(comments.filter { rootID(for:$0,in:comments) == root.id && $0.id != root.id })
    }

    static func searchThreadIDs(results:[ProjectCommentSearchResult],all:[ProjectComment]) -> Set<TeamEntityID> {
        Set(results.map { rootID(for:$0.comment,in:all) })
    }
}

@MainActor
struct ProjectDiscussionsView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout

    let project:String
    let projectID:Int64
    let availableWidth:CGFloat
    let openProjectTeam:(TeamEntityID?)->Void
    let scrollToComment:(TeamEntityID)->Void

    @State private var filter:ProjectDiscussionFilter = .all
    @State private var query = ""
    @State private var searchResults:[ProjectCommentSearchResult] = []
    @State private var isSearching = false
    @State private var searchError:String?
    @State private var operationError:String?
    @State private var composer = ProjectDiscussionComposerState()
    @State private var editingComment:ProjectComment?
    @State private var replyingTo:ProjectComment?
    @State private var deletingComment:ProjectComment?
    @State private var highlightedCommentID:TeamEntityID?
    @State private var pendingScrollCommentID:TeamEntityID?
    @State private var initialLoadFinished = false
    @FocusState private var focusedField:ProjectDiscussionFocus?

    private var snapshot:ProjectDiscussionSnapshot? {
        model.projectDiscussionSnapshot(projectID:projectID)
    }
    private var allComments:[ProjectComment] { snapshot?.comments ?? [] }
    private var scope:ProjectDiscussionScope {
        ProjectDiscussionScope(projectID:projectID,taskID:filter.taskID)
    }
    private var discussionState:ProjectDiscussionState? {
        if let taskID = filter.taskID {
            return model.projectDiscussionState(projectID:projectID,taskID:taskID)
        }
        return model.projectDiscussionState(projectID:projectID) ?? snapshot?.state
    }
    private var allProjectTasks:[PlannerTask] {
        ProjectDiscussionPresentation.orderedProjectTasks(model.tasks,project:project)
    }
    private var selectableProjectTasks:[PlannerTask] {
        ProjectDiscussionPresentation.selectableProjectTasks(model.tasks,project:project)
    }
    private var historicalDiscussionTasks:[PlannerTask] {
        ProjectDiscussionPresentation.historicalDiscussionTasks(
            model.tasks,project:project,comments:allComments
        )
    }
    private var discussionContextTasks:[PlannerTask] {
        selectableProjectTasks + historicalDiscussionTasks
    }
    private var projectStages:[ProjectStage] { model.stages(in:project) }
    private var projectMembers:[TeamMember] { model.teamMembers(in:project,includeInactive:true) }
    private var activeProjectMembers:[TeamMember] { model.teamMembers(in:project) }
    private var projectMaterials:[ProjectMaterial] { model.materials(in:project) }
    private var scopedComments:[ProjectComment] {
        ProjectDiscussionPresentation.comments(
            allComments,matching:filter.taskID,projectOnly:filter == .project
        )
    }
    private var visibleComments:[ProjectComment] {
        let scoped = scopedComments
        let normalizedQuery = query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else { return scoped }
        let threadIDs = ProjectDiscussionPresentation.searchThreadIDs(results:searchResults,all:scoped)
        return scoped.filter { threadIDs.contains(ProjectDiscussionPresentation.rootID(for:$0,in:scoped)) }
    }
    private var mutationReason:String? {
        guard let record = model.projectRecord(named:project) else { return "Проект больше не найден." }
        if record.isArchived { return "Сначала восстанови проект из архива." }
        if let reason = model.authorizationReason(for:.editProjectContent,projectID:projectID) {
            return reason
        }
        if let taskID = filter.taskID,isArchivedTask(taskID) {
            return "Обсуждение архивной задачи доступно только для чтения."
        }
        return nil
    }
    private var mutationsBlocked:Bool {
        mutationReason != nil || model.isAnyProjectDiscussionPending(projectID:projectID)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:layout.scaled(16)) {
            discussionToolbar
            if availableWidth >= layout.scaled(920) {
                HStack(alignment:.top,spacing:layout.scaled(16)) {
                    scopeSidebar.frame(width:layout.scaled(245))
                    discussionColumn
                }
            } else {
                compactScopePicker
                discussionColumn
            }
        }
        .onChange(of:pendingScrollCommentID) { target in reveal(target) }
        .onChange(of:allComments.map(\.id)) { _ in reveal(pendingScrollCommentID) }
        .task { await loadInitialDiscussion() }
        .task(id:searchTaskID) { await performSearch() }
        .task(id:filter) {
            guard initialLoadFinished else { return }
            await refreshSelectedScopeWhenAvailable(markRead:filter != .project)
        }
        .onChange(of:filter) { _ in
            query = ""
            searchResults = []
            resetComposer(keepTaskContext:true)
        }
        .onAppear(perform:consumePendingRoute)
        .onChange(of:model.pendingProjectContentRoute) { _ in consumePendingRoute() }
        .confirmationDialog(
            "Удалить комментарий?",
            isPresented:Binding(
                get:{ deletingComment != nil },
                set:{ if !$0 { deletingComment = nil } }
            ),titleVisibility:.visible
        ) {
            Button("Удалить",role:.destructive) {
                guard let comment = deletingComment else { return }
                deletingComment = nil
                Task { await delete(comment) }
            }
            Button("Отмена",role:.cancel) { deletingComment = nil }
        } message: {
            Text("В обсуждении останется отметка об удалении. Собственный комментарий можно восстановить позже.")
        }
        .alert("Не удалось изменить обсуждение",isPresented:Binding(
            get:{ operationError != nil },set:{ if !$0 { operationError = nil } }
        )) { Button("Понятно",role:.cancel) {} } message: {
            Text(operationError ?? "Неизвестная ошибка.")
        }
        .accessibilityIdentifier("planner.discussions.screen")
    }

    private var discussionColumn:some View {
        VStack(alignment:.leading,spacing:layout.scaled(14)) {
            composerCard
            feedContent
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var searchTaskID:String {
        "\(query)|\(filter.taskID.map(String.init) ?? (filter == .project ? "project" : "all"))"
    }
}

private extension ProjectDiscussionsView {
    var discussionToolbar:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.center,spacing:layout.scaled(14)) {
                        toolbarIdentity
                        Spacer(minLength:layout.scaled(14))
                        toolbarActions
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        toolbarIdentity
                        toolbarActions
                    }
                }
                searchField
            }
        }
    }

    var toolbarIdentity:some View {
        HStack(spacing:layout.scaled(11)) {
            IconTile(
                symbol:"bubble.left.and.bubble.right.fill",
                tint:model.projectTint(named:project),size:38
            )
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("Обсуждения проекта")
                    .plannerFont(size:16,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(discussionSummary)
                    .plannerFont(size:10).foregroundStyle(.secondary)
            }
            if model.isAnyProjectDiscussionPending(projectID:projectID) {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Обновляю обсуждение")
            }
        }
    }

    var toolbarActions:some View {
        HStack(spacing:layout.scaled(9)) {
            Button {
                focusedField = .search
            } label: {
                Label("Найти",systemImage:"magnifyingglass")
            }
            .buttonStyle(PlannerSecondaryStyle())
            .keyboardShortcut("f",modifiers:[.command,.shift])
            .help("Найти в обсуждениях (Shift-Command-F)")
            .accessibilityHint("Shift-Command-F переводит фокус в поиск по обсуждениям")

            if filter != .project {
                Button {
                    Task { await toggleWatching() }
                } label: {
                    Label(
                        discussionState?.isWatching == true ? "Наблюдаю" : "Наблюдать",
                        systemImage:discussionState?.isWatching == true ? "bell.fill" : "bell"
                    )
                }
                .buttonStyle(PlannerSecondaryStyle())
                .disabled(watchingBlocked)
                .help("Закрепить наблюдение и показывать его в навигации проекта")
                .accessibilityValue(discussionState?.isWatching == true ? "Включено" : "Выключено")
                .accessibilityHint("Переключает наблюдение за выбранным обсуждением")
                .accessibilityIdentifier("planner.discussions.watch")
            }

            if filter != .project,(discussionState?.unreadCount ?? 0) > 0 {
                Button {
                    Task { await markRead() }
                } label: {
                    Label("Прочитано",systemImage:"checkmark.circle")
                }
                .buttonStyle(PlannerSecondaryStyle())
                .accessibilityHint("Отмечает сообщения выбранного обсуждения прочитанными")
                .accessibilityIdentifier("planner.discussions.markRead")
            }

            Button {
                beginNewComment()
            } label: {
                Label("Комментарий",systemImage:"plus")
            }
            .buttonStyle(PlannerPrimaryStyle())
            .keyboardShortcut("n",modifiers:[.command,.shift])
            .disabled(mutationsBlocked)
            .help(mutationReason ?? "Новый комментарий (Shift-Command-N)")
            .accessibilityHint(
                mutationReason ?? "Shift-Command-N переводит фокус в редактор нового комментария"
            )
            .accessibilityIdentifier("planner.discussions.new")
        }
        .fixedSize(horizontal:false,vertical:true)
    }

    var discussionSummary:String {
        let live = scopedComments.count(where:{ !$0.isDeleted })
        let unread = model.projectDiscussionUnreadCount(projectID:projectID,taskID:filter.taskID)
        var parts = ["\(live) \(discussionCommentCountForm(live))"]
        if filter != .project,unread > 0 { parts.append("непрочитанных \(unread)") }
        if filter != .project,discussionState?.isWatching == true {
            parts.append("наблюдение включено")
        }
        return parts.joined(separator:" · ")
    }

    var searchField:some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:"magnifyingglass")
                .foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Найти в обсуждениях",text:$query)
                .textFieldStyle(.plain).plannerFont(size:12)
                .focused($focusedField,equals:.search)
                .accessibilityLabel("Поиск по обсуждениям проекта")
                .accessibilityHint("Поиск выполняется только по комментариям, не по заметкам и чату помощника")
                .accessibilityIdentifier("planner.discussions.search")
            if !query.isEmpty {
                if isSearching {
                    ProgressView().controlSize(.mini).accessibilityLabel("Ищу комментарии")
                }
                Button {
                    query = ""
                    searchResults = []
                } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain).accessibilityLabel("Очистить поиск")
            }
        }
        .padding(.horizontal,layout.scaled(11))
        .frame(minHeight:layout.scaled(38))
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(10)).strokeBorder(Color.primary.opacity(0.08)))
    }

    var scopeSidebar:some View {
        PlannerCard(padding:14) {
            VStack(alignment:.leading,spacing:layout.scaled(6)) {
                Text("Контекст")
                    .plannerFont(size:10,weight:.semibold).foregroundStyle(.secondary)
                    .padding(.horizontal,layout.scaled(8)).padding(.bottom,layout.scaled(4))
                discussionScopeButton(.all,title:"Все обсуждения",symbol:"bubble.left.and.bubble.right")
                discussionScopeButton(.project,title:"Только проект",symbol:"folder")
                if !selectableProjectTasks.isEmpty {
                    Divider().padding(.vertical,layout.scaled(5))
                    Text("Задачи")
                        .plannerFont(size:10,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,layout.scaled(8))
                    ForEach(selectableProjectTasks) { task in
                        discussionScopeButton(
                            .task(task.id),title:task.title,symbol:"checklist",
                            count:model.projectComments(
                                projectID:projectID,taskID:task.id,includeDeleted:false
                            ).count
                        )
                    }
                }
                if !historicalDiscussionTasks.isEmpty {
                    Divider().padding(.vertical,layout.scaled(5))
                    Text("Архивные задачи")
                        .plannerFont(size:10,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,layout.scaled(8))
                    ForEach(historicalDiscussionTasks) { task in
                        discussionScopeButton(
                            .task(task.id),title:task.title,symbol:"archivebox",
                            count:model.projectComments(
                                projectID:projectID,taskID:task.id,includeDeleted:false
                            ).count
                        )
                    }
                }
            }
        }
    }

    func discussionScopeButton(_ value:ProjectDiscussionFilter,title:String,symbol:String,
                               count:Int? = nil) -> some View {
        Button {
            withAnimation(.easeOut(duration:0.16)) { filter = value }
        } label: {
            HStack(spacing:layout.scaled(8)) {
                Image(systemName:symbol).frame(width:layout.scaled(18)).accessibilityHidden(true)
                Text(title).lineLimit(2)
                Spacer(minLength:layout.scaled(4))
                if let count,count > 0 {
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .plannerFont(size:11,weight:filter == value ? .semibold : .regular)
            .foregroundStyle(filter == value ? PlannerTheme.blue : Color.primary)
            .padding(.horizontal,layout.scaled(9)).padding(.vertical,layout.scaled(8))
            .frame(maxWidth:.infinity,alignment:.leading)
            .background(
                filter == value ? PlannerTheme.blue.opacity(0.10) : Color.clear,
                in:RoundedRectangle(cornerRadius:layout.scaled(8))
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)\(count.map { ", \($0) комментариев" } ?? "")")
        .accessibilityValue(filter == value ? "Выбрано" : "")
        .accessibilityAddTraits(filter == value ? .isSelected : [])
    }

    var compactScopePicker:some View {
        PlannerCard(padding:12) {
            Picker("Контекст обсуждения",selection:$filter) {
                Text("Все обсуждения").tag(ProjectDiscussionFilter.all)
                Text("Только проект").tag(ProjectDiscussionFilter.project)
                ForEach(selectableProjectTasks) { task in
                    Text(task.title).tag(ProjectDiscussionFilter.task(task.id))
                }
                ForEach(historicalDiscussionTasks) { task in
                    Text("\(task.title) · архив").tag(ProjectDiscussionFilter.task(task.id))
                }
            }
            .labelsHidden().pickerStyle(.menu)
            .accessibilityLabel("Контекст обсуждения")
            .accessibilityValue(filterTitle)
            .accessibilityIdentifier("planner.discussions.scope")
        }
    }

    var filterTitle:String {
        switch filter {
        case .all:return "Все обсуждения"
        case .project:return "Только проект"
        case .task(let id):
            guard let task = allProjectTasks.first(where:{ $0.id == id }) else { return "Задача" }
            return task.status == "archived" ? "\(task.title) · архив" : task.title
        }
    }
}

private extension ProjectDiscussionsView {
    var composerCard:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(alignment:.center,spacing:layout.scaled(10)) {
                    IconTile(symbol:composerSymbol,tint:composerTint,size:32)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text(composerTitle).plannerFont(size:14,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                        Text(composerSubtitle).plannerFont(size:9).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:layout.scaled(8))
                    if editingComment != nil || replyingTo != nil || composer.hasMetadata ||
                        !composer.body.isEmpty {
                        Button("Отмена") { resetComposer(keepTaskContext:true) }
                            .buttonStyle(PlannerSecondaryStyle())
                            .keyboardShortcut(.cancelAction)
                            .accessibilityHint("Закрывает текущий ответ или редактирование")
                    }
                }

                if let taskID = composer.taskID,
                   let task = allProjectTasks.first(where:{ $0.id == taskID }),
                   task.status == "archived" {
                    Label("Архивная задача: \(task.title)",systemImage:"archivebox")
                        .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
                        .accessibilityHint("Исторический контекст доступен только для чтения")
                } else if editingComment == nil,replyingTo == nil {
                    Picker("Контекст комментария",selection:$composer.taskID) {
                        Text("Весь проект").tag(Optional<Int64>.none)
                        ForEach(selectableProjectTasks) { task in
                            Text("Задача: \(task.title)").tag(Optional(task.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(filter.taskID != nil || filter == .project)
                    .accessibilityHint("Связывает комментарий с проектом или конкретной задачей")
                    .accessibilityIdentifier("planner.discussions.composer.context")
                } else if let taskID = composer.taskID,
                          let task = allProjectTasks.first(where:{ $0.id == taskID }) {
                    Label("Задача: \(task.title)",systemImage:"checklist")
                        .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
                        .accessibilityElement(children:.combine)
                }

                ZStack(alignment:.topLeading) {
                    if composer.body.isEmpty {
                        Text(editingComment == nil ? "Напиши сообщение команде…" : "Измени комментарий…")
                            .plannerFont(size:12).foregroundStyle(.tertiary)
                            .padding(.horizontal,layout.scaled(6)).padding(.vertical,layout.scaled(8))
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    TextEditor(text:$composer.body)
                        .scrollContentBackground(.hidden)
                        .plannerFont(size:12)
                        .focused($focusedField,equals:.composer)
                        .disabled(mutationsBlocked)
                        .frame(minHeight:layout.scaled(84),maxHeight:layout.scaled(150))
                        .padding(layout.scaled(3))
                        .accessibilityLabel(composerTitle)
                        .accessibilityHint(
                            mutationReason ?? "До 4000 знаков. Команда плюс Ввод отправляет сообщение"
                        )
                        .accessibilityIdentifier("planner.discussions.composer.body")
                }
                .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(10)).strokeBorder(Color.primary.opacity(0.10)))

                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.center,spacing:layout.scaled(8)) {
                        composerMetadataMenus.disabled(mutationsBlocked)
                        Spacer(minLength:layout.scaled(8))
                        composerCounter
                        sendButton
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(10)) {
                        ScrollView(.horizontal,showsIndicators:false) {
                            HStack(spacing:layout.scaled(8)) {
                                composerMetadataMenus.disabled(mutationsBlocked)
                            }
                        }
                        HStack {
                            composerCounter
                            Spacer(minLength:layout.scaled(8))
                            sendButton
                        }
                    }
                }

                if composer.hasMetadata { selectedMetadataSummary }
                if let mutationReason {
                    Label(mutationReason,systemImage:"lock.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
        }
    }

    var composerSymbol:String {
        editingComment != nil ? "pencil" : (replyingTo != nil ? "arrowshape.turn.up.left" : "bubble.left")
    }
    var composerTint:Color {
        editingComment != nil ? .orange : model.projectTint(named:project)
    }
    var composerTitle:String {
        if editingComment != nil { return "Редактирование комментария" }
        if let replyingTo { return "Ответ для \(replyingTo.authorDisplayName)" }
        return "Новый комментарий"
    }
    var composerSubtitle:String {
        if editingComment != nil { return "Изменённая версия получит отдельную отметку" }
        if replyingTo != nil { return "Ответ останется в этой ветке обсуждения" }
        return "Обсуждения отделены от заметок и чата помощника"
    }

    @ViewBuilder var composerMetadataMenus:some View {
        Menu {
            if activeProjectMembers.isEmpty {
                Text("В проекте нет участников")
            } else {
                ForEach(activeProjectMembers) { member in
                    Button { toggleMention(member) } label: {
                        Label(
                            member.displayName,
                            systemImage:composer.mentionedMemberIDs.contains(member.id) ? "checkmark" : "at"
                        )
                    }
                }
            }
        } label: {
            Label(
                metadataMenuTitle("Упомянуть",count:composer.mentionedMemberIDs.count),
                systemImage:"at"
            )
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Добавить @упоминание участника проекта")
        .accessibilityLabel("Упоминания участников")
        .accessibilityValue(selectionCountValue(composer.mentionedMemberIDs.count))
        .accessibilityIdentifier("planner.discussions.composer.mentions")

        Menu {
            if activeProjectMembers.isEmpty {
                Text("В проекте нет участников")
            } else {
                ForEach(activeProjectMembers) { member in
                    metadataToggleButton(
                        title:member.displayName,selected:composer.memberLinkIDs.contains(member.id)
                    ) { toggle(member.id,in:&composer.memberLinkIDs) }
                }
            }
        } label: {
            Label(metadataMenuTitle("Участник",count:composer.memberLinkIDs.count),systemImage:"person")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Добавить типизированную ссылку на участника")
        .accessibilityValue(selectionCountValue(composer.memberLinkIDs.count))

        Menu {
            let retainedArchivedTasks = allProjectTasks.filter {
                $0.status == "archived" && composer.taskLinkIDs.contains($0.id)
            }
            if selectableProjectTasks.isEmpty,retainedArchivedTasks.isEmpty {
                Text("В проекте нет задач")
            } else {
                ForEach(selectableProjectTasks) { task in
                    metadataToggleButton(
                        title:task.title,selected:composer.taskLinkIDs.contains(task.id)
                    ) { toggle(task.id,in:&composer.taskLinkIDs) }
                }
                if !retainedArchivedTasks.isEmpty {
                    Divider()
                    Text("Архивные связи — можно удалить")
                    ForEach(retainedArchivedTasks) { task in
                        metadataToggleButton(title:"\(task.title) · архив",selected:true) {
                            composer.taskLinkIDs.remove(task.id)
                        }
                    }
                }
            }
        } label: {
            Label(metadataMenuTitle("Задача",count:composer.taskLinkIDs.count),systemImage:"checklist")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Добавить ссылку на задачу этого проекта")
        .accessibilityValue(selectionCountValue(composer.taskLinkIDs.count))

        Menu {
            if projectStages.isEmpty {
                Text("В проекте нет этапов")
            } else {
                ForEach(projectStages) { stage in
                    metadataToggleButton(
                        title:stage.name,selected:composer.stageLinkIDs.contains(stage.id)
                    ) { toggle(stage.id,in:&composer.stageLinkIDs) }
                }
            }
        } label: {
            Label(metadataMenuTitle("Этап",count:composer.stageLinkIDs.count),systemImage:"square.stack.3d.up")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Добавить ссылку на этап этого проекта")
        .accessibilityValue(selectionCountValue(composer.stageLinkIDs.count))

        Menu {
            if projectMaterials.isEmpty {
                Text("В проекте нет материалов")
            } else {
                ForEach(projectMaterials) { material in
                    metadataToggleButton(
                        title:material.display_name,
                        selected:composer.materialLinkIDs.contains(material.id)
                    ) { toggle(material.id,in:&composer.materialLinkIDs) }
                }
            }
        } label: {
            Label(
                metadataMenuTitle("Материал",count:composer.materialLinkIDs.count),
                systemImage:"paperclip"
            )
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Прикрепить ссылку на существующий материал без копирования файла")
        .accessibilityLabel("Существующие материалы проекта")
        .accessibilityValue(selectionCountValue(composer.materialLinkIDs.count))
        .accessibilityIdentifier("planner.discussions.composer.materials")
    }

    func metadataToggleButton(title:String,selected:Bool,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Label(title,systemImage:selected ? "checkmark" : "plus")
        }
    }

    var composerCounter:some View {
        Text("\(composer.body.count)/4000")
            .plannerFont(size:9,weight:.medium).monospacedDigit()
            .foregroundStyle(composer.body.count > 4_000 ? Color.red : Color.secondary)
            .accessibilityLabel("\(composer.body.count) из 4000 знаков")
    }

    var sendButton:some View {
        Button {
            Task { await submitComposer() }
        } label: {
            Label(editingComment == nil ? "Отправить" : "Сохранить",systemImage:"paperplane.fill")
        }
        .buttonStyle(PlannerPrimaryStyle())
        .keyboardShortcut(.return,modifiers:[.command])
        .disabled(!composerCanSubmit)
        .accessibilityHint("Команда плюс Ввод")
        .accessibilityIdentifier("planner.discussions.composer.send")
    }

    var composerCanSubmit:Bool {
        let trimmed = composer.body.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !mutationsBlocked,!trimmed.isEmpty,trimmed.count <= 4_000 else { return false }
        if let editingComment { return composer.input != editingComment.input }
        return true
    }

    var selectedMetadataSummary:some View {
        let descriptions = selectedMetadataDescriptions
        return ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:layout.scaled(7)) {
                ForEach(descriptions,id:\.self) { description in
                    MetadataBadge(text:description,color:model.projectTint(named:project))
                }
            }
        }
        .accessibilityElement(children:.combine)
        .accessibilityLabel("Связи комментария: \(descriptions.joined(separator:", "))")
    }

    var selectedMetadataDescriptions:[String] {
        var result:[String] = []
        result += projectMembers.filter { composer.mentionedMemberIDs.contains($0.id) }
            .map { "@\($0.displayName)" }
        result += projectMembers.filter { composer.memberLinkIDs.contains($0.id) }
            .map { "Участник: \($0.displayName)" }
        result += allProjectTasks.filter { composer.taskLinkIDs.contains($0.id) }
            .map { "Задача: \($0.title)\($0.status == "archived" ? " · архив" : "")" }
        result += projectStages.filter { composer.stageLinkIDs.contains($0.id) }
            .map { "Этап: \($0.name)" }
        result += projectMaterials.filter { composer.materialLinkIDs.contains($0.id) }
            .map { "Материал: \($0.display_name)" }
        return result
    }

    func metadataMenuTitle(_ title:String,count:Int) -> String {
        count == 0 ? title : "\(title) · \(count)"
    }

    func selectionCountValue(_ count:Int) -> String {
        count == 0 ? "Не выбрано" : "Выбрано: \(count)"
    }

    func toggleMention(_ member:TeamMember) {
        toggle(member.id,in:&composer.mentionedMemberIDs)
        // Mention identity is stored as a typed chip, not inferred from free
        // text. This keeps the visible selection and persisted metadata in sync.
        focusedField = .composer
    }

    func toggle<T:Hashable>(_ value:T,in values:inout Set<T>) {
        if values.contains(value) { values.remove(value) } else { values.insert(value) }
    }
}

private extension ProjectDiscussionsView {
    @ViewBuilder var feedContent:some View {
        if !initialLoadFinished,snapshot == nil {
            PlannerCard {
                HStack(spacing:layout.scaled(12)) {
                    ProgressView().controlSize(.small)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text("Загружаю обсуждение…").plannerFont(size:13,weight:.semibold)
                        Text("Комментарии и состояние прочтения будут показаны здесь.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        } else if let searchError,!query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            PlannerCard {
                VStack(spacing:layout.scaled(14)) {
                    EmptyState(
                        symbol:"exclamationmark.magnifyingglass",title:"Поиск временно недоступен",
                        text:searchError
                    )
                    Button("Повторить") { Task { await performSearch(immediate:true) } }
                        .buttonStyle(PlannerSecondaryStyle())
                }.frame(maxWidth:.infinity)
            }
        } else if allComments.isEmpty {
            PlannerCard {
                VStack(spacing:layout.scaled(15)) {
                    EmptyState(
                        symbol:"bubble.left.and.bubble.right",
                        title:"Обсуждение ещё не началось",
                        text:"Зафиксируй вопрос, решение или обратную связь. Это отдельный рабочий поток — заметки и сообщения помощника сюда не попадают."
                    )
                    Button { beginNewComment() } label: {
                        Label("Написать первый комментарий",systemImage:"plus")
                    }
                    .buttonStyle(PlannerPrimaryStyle()).disabled(mutationsBlocked)
                }.frame(maxWidth:.infinity)
            }
        } else if visibleComments.isEmpty {
            PlannerCard {
                VStack(spacing:layout.scaled(15)) {
                    EmptyState(
                        symbol:query.isEmpty ? "bubble.left" : "magnifyingglass",
                        title:query.isEmpty ? "В этом контексте пока пусто" : "Комментарии не найдены",
                        text:query.isEmpty
                            ? "Выбери другой контекст или оставь новый комментарий."
                            : "Измени запрос или очисти поиск. Остальные обсуждения сохранились."
                    )
                    if !query.isEmpty {
                        Button("Очистить поиск") { query = ""; searchResults = [] }
                            .buttonStyle(PlannerSecondaryStyle())
                    }
                }.frame(maxWidth:.infinity)
            }
        } else {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                HStack {
                    Text(query.isEmpty ? "Лента обсуждения" : "Результаты поиска")
                        .plannerFont(size:14,weight:.semibold).accessibilityAddTraits(.isHeader)
                    Text("\(ProjectDiscussionPresentation.roots(in:visibleComments).count)")
                        .plannerFont(size:10,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,layout.scaled(7)).padding(.vertical,layout.scaled(3))
                        .background(Color.primary.opacity(0.06),in:Capsule())
                    Spacer()
                    if !query.isEmpty {
                        Text("Совпадений: \(searchResults.count)")
                            .plannerFont(size:9).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal,layout.scaled(2))
                LazyVStack(alignment:.leading,spacing:layout.scaled(12)) {
                    ForEach(ProjectDiscussionPresentation.roots(in:visibleComments)) { root in
                        threadCard(root:root,comments:visibleComments)
                    }
                }
            }
        }
    }

    func threadCard(root:ProjectComment,comments:[ProjectComment]) -> some View {
        let replies = ProjectDiscussionPresentation.replies(to:root,in:comments)
        return PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                commentRow(root,isReply:false)
                if !replies.isEmpty {
                    Divider().padding(.leading,layout.scaled(42))
                    VStack(alignment:.leading,spacing:layout.scaled(11)) {
                        ForEach(replies) { reply in
                            commentRow(reply,isReply:true)
                            if reply.id != replies.last?.id {
                                Divider().padding(.leading,layout.scaled(42))
                            }
                        }
                    }.padding(.leading,layout.scaled(24))
                }
            }
        }
        .id(root.id.storageValue)
        .overlay {
            RoundedRectangle(cornerRadius:layout.scaled(21),style:.continuous)
                .strokeBorder(
                    highlightedCommentID.map { target in
                        target == root.id || replies.contains(where:{ $0.id == target })
                    } == true ? PlannerTheme.blue : Color.clear,
                    lineWidth:layout.scaled(2)
                )
                .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration:0.18),value:highlightedCommentID)
        .accessibilityIdentifier("planner.discussions.thread.\(root.id.storageValue)")
    }

    func commentRow(_ comment:ProjectComment,isReply:Bool) -> some View {
        HStack(alignment:.top,spacing:layout.scaled(11)) {
            discussionAvatar(comment,size:isReply ? 30 : 34)
            VStack(alignment:.leading,spacing:layout.scaled(8)) {
                commentHeader(comment,isReply:isReply)
                if comment.isDeleted {
                    Label("Комментарий удалён",systemImage:"trash")
                        .plannerFont(size:11).foregroundStyle(.secondary).italic()
                        .padding(.vertical,layout.scaled(5))
                        .accessibilityLabel("Удалённый комментарий. Текст скрыт")
                        .accessibilityIdentifier(
                            "planner.discussions.comment.tombstone.\(comment.id.storageValue)"
                        )
                } else {
                    Text(comment.body)
                        .plannerFont(size:12).lineSpacing(layout.scaled(3))
                        .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                        .accessibilityLabel("Комментарий: \(comment.body)")
                        .accessibilityIdentifier(
                            "planner.discussions.comment.body.\(comment.id.storageValue)"
                        )
                    commentMentions(comment)
                    commentLinks(comment)
                }
                commentActions(comment)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        .id(comment.id.storageValue)
        .padding(layout.scaled(4))
        .background(
            highlightedCommentID == comment.id ? PlannerTheme.blue.opacity(0.08) : Color.clear,
            in:RoundedRectangle(cornerRadius:layout.scaled(10))
        )
        .accessibilityIdentifier("planner.discussions.comment.\(comment.id.storageValue)")
    }

    func commentHeader(_ comment:ProjectComment,isReply:Bool) -> some View {
        HStack(alignment:.firstTextBaseline,spacing:layout.scaled(7)) {
            Text(comment.authorDisplayName)
                .plannerFont(size:11,weight:.semibold).lineLimit(1)
            if comment.authorMemberID.flatMap({ model.teamMember(id:$0) })?.isActive == false {
                Text("неактивен").plannerFont(size:8,weight:.medium).foregroundStyle(.secondary)
                    .padding(.horizontal,layout.scaled(5)).padding(.vertical,layout.scaled(2))
                    .background(Color.primary.opacity(0.05),in:Capsule())
            }
            if isReply {
                Image(systemName:"arrowshape.turn.up.left.fill")
                    .plannerFont(size:8).foregroundStyle(.secondary).accessibilityLabel("Ответ")
            }
            if let taskID = comment.taskID,
               let task = allProjectTasks.first(where:{ $0.id == taskID }) {
                Text(task.status == "archived" ? "\(task.title) · архив" : task.title)
                    .plannerFont(size:8,weight:.medium)
                    .foregroundStyle(task.status == "archived" ? Color.secondary : PlannerTheme.blue)
                    .lineLimit(1).padding(.horizontal,layout.scaled(6)).padding(.vertical,layout.scaled(2))
                    .background(
                        (task.status == "archived" ? Color.secondary : PlannerTheme.blue).opacity(0.08),
                        in:Capsule()
                    )
                    .accessibilityLabel(
                        task.status == "archived"
                            ? "В архивной задаче \(task.title)"
                            : "В задаче \(task.title)"
                    )
            }
            Spacer(minLength:layout.scaled(4))
            Text(discussionDateText(comment.createdAt))
                .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(1)
                .accessibilityLabel(discussionFullDateText(comment.createdAt))
            if comment.isEdited,!comment.isDeleted {
                Text("изменено").plannerFont(size:8).foregroundStyle(.secondary)
                    .accessibilityLabel("Комментарий изменён")
            }
            commentMenu(comment)
        }
    }

    @ViewBuilder func commentMentions(_ comment:ProjectComment) -> some View {
        let members = projectMembers.filter { comment.mentionedMemberIDs.contains($0.id) }
        if !members.isEmpty {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:layout.scaled(6)) {
                    ForEach(members) { member in
                        MetadataBadge(text:"@\(member.displayName)",color:.teal)
                    }
                }
            }
            .accessibilityElement(children:.combine)
            .accessibilityLabel("Упомянуты: \(members.map(\.displayName).joined(separator:", "))")
        }
    }

    @ViewBuilder func commentLinks(_ comment:ProjectComment) -> some View {
        if !comment.memberLinkIDs.isEmpty || !comment.taskLinkIDs.isEmpty ||
            !comment.stageLinkIDs.isEmpty || !comment.materialLinkIDs.isEmpty {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:layout.scaled(7)) {
                    ForEach(projectMembers.filter { comment.memberLinkIDs.contains($0.id) }) { member in
                        Button { openProjectTeam(member.id) } label: {
                            discussionLinkLabel("Участник: \(member.displayName)",symbol:"person",tint:.teal)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Открыть команду, участник \(member.displayName)")
                    }
                    ForEach(allProjectTasks.filter { comment.taskLinkIDs.contains($0.id) }) { task in
                        Button { model.showTaskDetails(task) } label: {
                            discussionLinkLabel(
                                task.status == "archived" ? "\(task.title) · архив" : task.title,
                                symbol:task.status == "archived" ? "archivebox" : "checklist",
                                tint:task.status == "archived" ? .secondary : PlannerTheme.blue
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            task.status == "archived"
                                ? "Открыть архивную задачу \(task.title)"
                                : "Открыть задачу \(task.title)"
                        )
                    }
                    ForEach(projectStages.filter { comment.stageLinkIDs.contains($0.id) }) { stage in
                        Button { openStage(stage) } label: {
                            discussionLinkLabel(stage.name,symbol:"square.stack.3d.up",tint:.purple)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Открыть этап \(stage.name)")
                    }
                    ForEach(projectMaterials.filter { comment.materialLinkIDs.contains($0.id) }) { material in
                        Button { openMaterial(material) } label: {
                            discussionLinkLabel(material.display_name,symbol:"paperclip",tint:.orange)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Открыть материал \(material.display_name)")
                    }
                }
            }
            .accessibilityLabel("Связанные объекты комментария")
        }
    }

    func discussionLinkLabel(_ title:String,symbol:String,tint:Color) -> some View {
        Label(title,systemImage:symbol)
            .plannerFont(size:9,weight:.medium).lineLimit(1).foregroundStyle(tint)
            .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(5))
            .background(tint.opacity(0.08),in:RoundedRectangle(cornerRadius:layout.scaled(6)))
    }

    func commentActions(_ comment:ProjectComment) -> some View {
        HStack(spacing:layout.scaled(12)) {
            if !comment.isDeleted {
                Button {
                    beginReply(to:comment)
                } label: {
                    Label("Ответить",systemImage:"arrowshape.turn.up.left")
                }
                .buttonStyle(.plain).plannerFont(size:9,weight:.medium).foregroundStyle(PlannerTheme.blue)
                .disabled(mutationsBlocked || isArchivedTask(comment.taskID))
                .accessibilityHint(
                    commentMutationReason(comment) ?? "Открывает редактор ответа в этой ветке"
                )
                .accessibilityIdentifier("planner.discussions.reply.\(comment.id.storageValue)")
            } else if canRestore(comment) {
                Button {
                    Task { await restore(comment) }
                } label: {
                    Label("Восстановить",systemImage:"arrow.uturn.backward")
                }
                .buttonStyle(.plain).plannerFont(size:9,weight:.medium).foregroundStyle(PlannerTheme.blue)
                .disabled(model.isProjectCommentPending(comment.id))
                .accessibilityHint("Возвращает текст и связи собственного комментария")
                .accessibilityIdentifier("planner.discussions.restore.\(comment.id.storageValue)")
            }
            if model.isProjectCommentPending(comment.id) {
                ProgressView().controlSize(.mini).accessibilityLabel("Сохраняю комментарий")
            }
            Spacer(minLength:0)
        }
    }

    @ViewBuilder func commentMenu(_ comment:ProjectComment) -> some View {
        if model.canEditProjectComment(comment) {
            Menu {
                Button("Редактировать",systemImage:"pencil") { beginEditing(comment) }
                Button("Удалить",systemImage:"trash",role:.destructive) { deletingComment = comment }
            } label: {
                Image(systemName:"ellipsis")
                    .frame(width:layout.scaled(24),height:layout.scaled(24))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(
                model.isProjectCommentPending(comment.id) || commentMutationReason(comment) != nil
            )
            .help(commentMutationReason(comment) ?? "Действия с собственным комментарием")
            .accessibilityLabel("Действия с комментарием \(comment.authorDisplayName)")
            .accessibilityIdentifier("planner.discussions.actions.\(comment.id.storageValue)")
        }
    }

    func discussionAvatar(_ comment:ProjectComment,size:CGFloat) -> some View {
        let tint = comment.authorMemberID.flatMap { model.teamMember(id:$0) }
            .map { discussionAccentColor($0.accent,fallbackName:$0.displayName) }
            ?? model.projectTint(named:project)
        return Text(discussionInitials(comment.authorDisplayName))
            .plannerFont(size:max(8,size*0.31),weight:.semibold).foregroundStyle(tint)
            .frame(width:layout.scaled(size),height:layout.scaled(size))
            .background(tint.opacity(0.11),in:Circle())
            .accessibilityLabel("Автор \(comment.authorDisplayName)")
    }

    func discussionAccentColor(_ accent:ProjectAccent,fallbackName:String) -> Color {
        switch accent {
        case .automatic:return PlannerTheme.project(fallbackName)
        case .blue:return .blue
        case .purple:return .purple
        case .teal:return .teal
        case .green:return .green
        case .orange:return .orange
        case .indigo:return .indigo
        case .red:return .red
        }
    }

}

private extension ProjectDiscussionsView {
    var watchingBlocked:Bool {
        model.projectRecord(named:project)?.isArchived != false ||
            model.isAnyProjectDiscussionPending(projectID:projectID)
    }

    func isArchivedTask(_ taskID:Int64?) -> Bool {
        guard let taskID else { return false }
        return allProjectTasks.first(where:{ $0.id == taskID })?.status == "archived"
    }

    func commentMutationReason(_ comment:ProjectComment) -> String? {
        if isArchivedTask(comment.taskID) {
            return "Комментарии архивной задачи доступны только для чтения."
        }
        return mutationReason
    }

    func loadInitialDiscussion() async {
        defer { initialLoadFinished = true }
        do {
            _ = try await model.loadProjectDiscussion(projectID:projectID,taskID:nil)
            try Task.checkCancellation()
            consumePendingRoute()
            await markRead(reportErrors:false)
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func refreshSelectedScope(markRead shouldMarkRead:Bool) async {
        do {
            _ = try await model.loadProjectDiscussion(projectID:projectID,taskID:filter.taskID)
            try Task.checkCancellation()
            if shouldMarkRead { await markRead(reportErrors:false) }
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func refreshSelectedScopeWhenAvailable(markRead shouldMarkRead:Bool) async {
        do {
            while model.isAnyProjectDiscussionPending(projectID:projectID) {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds:20_000_000)
            }
            try Task.checkCancellation()
            await refreshSelectedScope(markRead:shouldMarkRead)
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func performSearch(immediate:Bool = false) async {
        let value = query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {
            searchResults = []
            searchError = nil
            return
        }
        if !immediate {
            do { try await Task.sleep(nanoseconds:250_000_000) }
            catch { return }
        }
        isSearching = true
        defer { isSearching = false }
        do {
            let found = try await model.searchProjectComments(
                projectID:projectID,query:value,taskID:filter.taskID
            )
            try Task.checkCancellation()
            guard query.trimmingCharacters(in:.whitespacesAndNewlines) == value else { return }
            searchResults = filter == .project
                ? found.filter { $0.comment.taskID == nil }
                : found
            searchError = nil
        } catch is CancellationError {
            return
        } catch {
            searchResults = []
            searchError = error.localizedDescription
        }
    }

    func beginNewComment() {
        editingComment = nil
        replyingTo = nil
        composer = ProjectDiscussionComposerState()
        composer.taskID = filter.taskID
        if filter == .project { composer.taskID = nil }
        focusedField = .composer
    }

    func beginReply(to comment:ProjectComment) {
        guard !comment.isDeleted,commentMutationReason(comment) == nil else { return }
        editingComment = nil
        replyingTo = comment
        composer = ProjectDiscussionComposerState()
        composer.taskID = comment.taskID
        composer.parentCommentID = ProjectDiscussionPresentation.rootID(for:comment,in:allComments)
        if let authorID = comment.authorMemberID {
            composer.mentionedMemberIDs = [authorID]
            composer.body = "@\(comment.authorDisplayName) "
        }
        focusedField = .composer
    }

    func beginEditing(_ comment:ProjectComment) {
        guard model.canEditProjectComment(comment),commentMutationReason(comment) == nil else { return }
        replyingTo = nil
        editingComment = comment
        composer = ProjectDiscussionComposerState(comment:comment)
        focusedField = .composer
    }

    func resetComposer(keepTaskContext:Bool) {
        editingComment = nil
        replyingTo = nil
        composer = ProjectDiscussionComposerState()
        if keepTaskContext { composer.taskID = filter.taskID }
        focusedField = nil
    }

    func submitComposer() async {
        guard composerCanSubmit else { return }
        do {
            let saved:ProjectComment
            if let editingComment {
                saved = try await model.updateProjectComment(editingComment,input:composer.input)
            } else {
                saved = try await model.addProjectComment(projectID:projectID,input:composer.input)
            }
            resetComposer(keepTaskContext:true)
            pendingScrollCommentID = saved.id
            await markRead(through:saved.id,reportErrors:false)
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func delete(_ comment:ProjectComment) async {
        guard commentMutationReason(comment) == nil else { return }
        do {
            try await model.deleteProjectComment(comment)
            if editingComment?.id == comment.id { resetComposer(keepTaskContext:true) }
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func restore(_ comment:ProjectComment) async {
        guard !isArchivedTask(comment.taskID) else { return }
        do {
            try await model.restoreProjectComment(comment)
            pendingScrollCommentID = comment.id
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func toggleWatching() async {
        guard !watchingBlocked else { return }
        do {
            try await model.setProjectDiscussionWatching(
                projectID:projectID,taskID:filter.taskID,
                isWatching:discussionState?.isWatching != true
            )
        } catch is CancellationError {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func markRead(through commentID:TeamEntityID? = nil,reportErrors:Bool = true) async {
        guard filter != .project else { return }
        let through = commentID ?? scopedComments.last(where:{ !$0.isDeleted })?.id
        guard through != nil || (discussionState?.unreadCount ?? 0) > 0 else { return }
        do {
            try await model.markProjectDiscussionRead(
                projectID:projectID,taskID:filter.taskID,throughCommentID:through
            )
        } catch is CancellationError {
            return
        } catch where !reportErrors {
            return
        } catch {
            operationError = error.localizedDescription
        }
    }

    func markRead() async { await markRead(reportErrors:true) }

    func canRestore(_ comment:ProjectComment) -> Bool {
        guard comment.isDeleted,mutationReason == nil,!isArchivedTask(comment.taskID) else { return false }
        switch model.currentAuthorizationPrincipal {
        case .localAdministrator:return comment.authorMemberID == nil
        case .member(let memberID):return comment.authorMemberID == memberID
        }
    }

    func consumePendingRoute() {
        guard let route = model.pendingProjectContentRoute,
              route.projectName == project,route.destination == .discussions else { return }
        let commentTaskID = route.commentID.flatMap { target in
            allComments.first(where:{ $0.id == target })?.taskID
        }
        if let taskID = route.taskID ?? commentTaskID,
           discussionContextTasks.contains(where:{ $0.id == taskID }) {
            filter = .task(taskID)
        } else {
            filter = .all
        }
        query = ""
        searchResults = []
        pendingScrollCommentID = route.commentID
        model.pendingProjectContentRoute = nil
    }

    func reveal(_ commentID:TeamEntityID?) {
        guard let commentID,allComments.contains(where:{ $0.id == commentID }) else { return }
        pendingScrollCommentID = nil
        Task { @MainActor in
            await Task.yield()
            scrollToComment(commentID)
            highlightedCommentID = commentID
            await markRead(through:commentID,reportErrors:false)
            try? await Task.sleep(nanoseconds:2_000_000_000)
            if highlightedCommentID == commentID {
                withAnimation(.easeOut(duration:0.2)) { highlightedCommentID = nil }
            }
        }
    }

    func openStage(_ stage:ProjectStage) {
        model.pendingProjectContentRoute = ProjectContentRoute(
            projectName:project,destination:.plan,entityID:stage.id
        )
    }

    func openMaterial(_ material:ProjectMaterial) {
        model.pendingProjectContentRoute = ProjectContentRoute(
            projectName:project,destination:.materials,entityID:material.id
        )
    }
}

private func discussionCommentCountForm(_ count:Int) -> String {
    let value = abs(count)%100
    if (11...14).contains(value) { return "комментариев" }
    switch value%10 {
    case 1:return "комментарий"
    case 2...4:return "комментария"
    default:return "комментариев"
    }
}

private func discussionInitials(_ name:String) -> String {
    let parts = name.split(whereSeparator:\.isWhitespace)
    let value = parts.prefix(2).compactMap(\.first).map(String.init).joined()
    return value.isEmpty ? "?" : value.uppercased()
}

private func discussionDateText(_ timestamp:String) -> String {
    guard let date = PlannerClock.timestampDate(timestamp) else { return "дата неизвестна" }
    let calendar = Calendar.current
    if calendar.isDateInToday(date) {
        return PlannerTheme.dateLabel(date,format:"HH:mm")
    }
    if calendar.isDateInYesterday(date) {
        return "Вчера, \(PlannerTheme.dateLabel(date,format:"HH:mm"))"
    }
    return PlannerTheme.dateLabel(date,format:"d MMM, HH:mm")
}

private func discussionFullDateText(_ timestamp:String) -> String {
    guard let date = PlannerClock.timestampDate(timestamp) else { return "Дата неизвестна" }
    return PlannerTheme.dateLabel(date,format:"d MMMM yyyy, HH:mm")
}
