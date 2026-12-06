import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct TasksView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @FocusState private var searchFocused:Bool
    @State private var archiveCandidate:PlannerTask?
    var body:some View {
        let presentation = model.taskListPresentation
        let statusCounts = presentation.statusCounts
        ScrollView {
            VStack(alignment:.leading,spacing:layout.pageSectionSpacing) {
                PlannerPageHeader(
                    kicker:"От мысли к результату",
                    title:"Твои задачи",
                    subtitle:"Один понятный следующий шаг."
                ) {
                    Button { model.newTask() } label: { Label("Новая задача",systemImage:"plus") }
                        .buttonStyle(PlannerPrimaryStyle())
                        .accessibilityIdentifier("planner.tasks.new")
                        .disabled(!model.dataReady || newTaskAuthorizationReason != nil)
                        .help(newTaskAuthorizationReason ?? "Создать задачу")
                        .accessibilityHint(newTaskAuthorizationReason ?? "Открывает редактор новой задачи")
                }
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(14)) {
                        statusPicker(counts:statusCounts)
                        Spacer(minLength:0)
                        projectPicker.frame(width:layout.scaled(190))
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(10)) {
                        statusPicker(counts:statusCounts)
                        projectPicker.frame(maxWidth:.infinity)
                    }
                }
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(10)) {
                        memberFilterPicker(
                            title:"Исполнитель",selection:$model.taskAssigneeFilter,
                            identifier:"planner.tasks.filters.assignee"
                        )
                        memberFilterPicker(
                            title:"Наблюдатель",selection:$model.taskWatcherFilter,
                            identifier:"planner.tasks.filters.watcher"
                        )
                        if hasTeamFilters {
                            Button("Сбросить") {
                                model.taskAssigneeFilter = .all
                                model.taskWatcherFilter = .all
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("planner.tasks.filters.reset")
                        }
                        Spacer(minLength:0)
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(9)) {
                        memberFilterPicker(
                            title:"Исполнитель",selection:$model.taskAssigneeFilter,
                            identifier:"planner.tasks.filters.assignee"
                        )
                        memberFilterPicker(
                            title:"Наблюдатель",selection:$model.taskWatcherFilter,
                            identifier:"planner.tasks.filters.watcher"
                        )
                    }
                }
                HStack(spacing:layout.scaled(9)) {
                    Image(systemName:"magnifyingglass").plannerFont(size:13).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Название, результат или проект",text:$model.search)
                        .plannerFont(size:13).textFieldStyle(.plain).focused($searchFocused)
                        .accessibilityLabel("Поиск задач")
                        .accessibilityIdentifier("planner.tasks.search")
                    if !model.search.isEmpty {
                        Button { model.search = "" } label: {
                            Image(systemName:"xmark.circle.fill").plannerFont(size:13).foregroundStyle(.tertiary)
                        }
                            .buttonStyle(.plain).accessibilityLabel("Очистить поиск")
                            .accessibilityIdentifier("planner.tasks.search.clear").help("Очистить поиск")
                    }
                }.padding(layout.scaled(13))
                    .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:layout.scaled(11)))
                    .overlay(RoundedRectangle(cornerRadius:layout.scaled(11)).strokeBorder(Color.primary.opacity(0.06)))
                if model.isReloading {
                    HStack(spacing:layout.scaled(9)) {
                        ProgressView().controlSize(layout.controlSize)
                        Text("Обновляю список задач…").plannerFont(size:11).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children:.combine)
                    .accessibilityLabel("Обновляю список задач")
                }
                Text("Найдено: \(presentation.rows.count) задач")
                    .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
                    .accessibilityIdentifier("planner.tasks.resultsCount")
                if presentation.rows.isEmpty {
                    PlannerCard {
                        if !model.search.isEmpty || !model.projectFilter.isEmpty || hasTeamFilters {
                            EmptyState(symbol:"magnifyingglass",title:"Ничего не найдено",text:"Измени запрос или выбери все проекты.")
                            Button("Сбросить фильтры") { model.resetTaskFilters() }.frame(maxWidth:.infinity)
                        } else {
                            EmptyState(
                                symbol:emptyStatusState.symbol,
                                title:emptyStatusState.title,
                                text:emptyStatusState.text
                            )
                        }
                    }
                } else {
                    LazyVStack(spacing:layout.scaled(12)) {
                        ForEach(presentation.rows) { row in
                            TaskRowView(
                                task:row.task,executionStatus:row.executionStatus,
                                subtaskProgress:row.subtaskProgress,
                                matchingSubtask:row.matchingSubtask,
                                onArchive:{ archiveCandidate = row.task }
                            )
                        }
                    }
                }
                Text(selectedStatusHint)
                    .plannerFont(size:11).foregroundStyle(.secondary).padding(.vertical,layout.scaled(10))
            }.plannerPageLayout(layout)
        }
        .onReceive(NotificationCenter.default.publisher(for:.focusTaskSearch)) { _ in searchFocused = true }
        .confirmationDialog("Переместить задачу в архив?",isPresented:Binding(get:{archiveCandidate != nil},set:{if !$0 {archiveCandidate = nil}}),titleVisibility:.visible) {
            if let task = archiveCandidate {
                Button("Переместить в архив",role:.destructive) { model.archive(task); archiveCandidate = nil }
                    .disabled(model.taskMutationAuthorizationReason(task) != nil)
            }
            Button("Отмена",role:.cancel) { archiveCandidate = nil }
        } message: {
            if let task = archiveCandidate, model.subtasks(of:task,includeArchived:true).count > 0 {
                Text("Задача и все её подзадачи исчезнут из рабочих экранов. Состояния подзадач сохранятся и вернутся после восстановления родителя.")
            } else {
                Text("Запись останется в экспорте данных. Связанные планы потребуется пересобрать.")
            }
        }
    }
    @ViewBuilder private func statusPicker(counts:[TaskExecutionStatus:Int]) -> some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(6)) {
                ForEach(TaskExecutionStatus.allCases) { status in
                    statusButton(status,count:counts[status,default:0])
                }
            }
            .fixedSize(horizontal:true,vertical:false)
            statusMenu(counts:counts)
        }
    }
    private func statusButton(_ status:TaskExecutionStatus,count:Int) -> some View {
        let selected = model.taskStatus == status
        let tint = status.projectDisplayColor
        return Button { model.selectTaskStatus(status) } label: {
            HStack(spacing:layout.scaled(6)) {
                Image(systemName:status.symbol).plannerFont(size:11,weight:.semibold)
                if selected && differentiateWithoutColor {
                    Image(systemName:"checkmark")
                        .plannerFont(size:9,weight:.bold)
                        .accessibilityHidden(true)
                }
                Text(status.title).plannerFont(size:10,weight:selected ? .semibold : .medium).lineLimit(1)
                Text("\(count)")
                    .plannerFont(size:9,weight:.semibold).monospacedDigit()
                    .padding(.horizontal,layout.scaled(5)).frame(minHeight:layout.scaled(18))
                    .background((selected ? tint : Color.secondary).opacity(0.11),in:Capsule())
            }
            .foregroundStyle(selected ? tint : Color.secondary)
            .padding(.horizontal,layout.scaled(10)).frame(minHeight:layout.scaled(38))
            .background(selected ? tint.opacity(0.1) : Color.primary.opacity(0.035),
                        in:RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
                .strokeBorder(selected ? tint.opacity(0.45) : Color.primary.opacity(0.07),
                              lineWidth:selected ? layout.scaled(1.5) : layout.scaled(1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(status.title), задач: \(count)")
        .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("planner.tasks.filters.status.\(status.rawValue)")
        .help("Показать задачи со статусом «\(status.title)»")
    }
    private func statusMenu(counts:[TaskExecutionStatus:Int]) -> some View {
        let selected = model.taskStatus
        let tint = selected.projectDisplayColor
        return Menu {
            ForEach(TaskExecutionStatus.allCases) { status in
                Button { model.selectTaskStatus(status) } label: {
                    Label(
                        "\(status.title) · \(counts[status,default:0])",
                        systemImage:status == selected ? "checkmark" : status.symbol
                    )
                }
                .accessibilityLabel(
                    status == selected
                        ? "\(status.title), задач: \(counts[status,default:0]), выбрано"
                        : "\(status.title), задач: \(counts[status,default:0])"
                )
            }
        } label: {
            HStack(spacing:layout.scaled(8)) {
                Image(systemName:selected.symbol).plannerFont(size:12,weight:.semibold).foregroundStyle(tint)
                Text(selected.title).plannerFont(size:11,weight:.semibold)
                Spacer(minLength:layout.scaled(8))
                Text("\(counts[selected,default:0])")
                    .plannerFont(size:10,weight:.semibold).monospacedDigit().foregroundStyle(.secondary)
                Image(systemName:"chevron.up.chevron.down")
                    .plannerFont(size:8,weight:.semibold).foregroundStyle(.secondary)
            }
            .padding(.horizontal,layout.scaled(12)).frame(minWidth:layout.scaled(210),minHeight:layout.scaled(40))
            .background(tint.opacity(0.08),in:RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
                .strokeBorder(tint.opacity(0.35)))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).buttonStyle(.plain)
        .accessibilityLabel("Статус задач")
        .accessibilityValue("\(selected.title), задач: \(counts[selected,default:0])")
    }
    private var projectPicker:some View {
        Picker("Проект",selection:$model.projectFilter) {
            Text("Все проекты").tag("")
            ForEach(model.taskProjectFilters,id:\.self) { Text($0).tag($0) }
        }.labelsHidden().plannerFont(size:12)
            .accessibilityLabel("Фильтр по проекту")
            .accessibilityIdentifier("planner.tasks.filters.project")
    }
    private var hasTeamFilters:Bool {
        model.taskAssigneeFilter != .all || model.taskWatcherFilter != .all
    }
    private func memberFilterPicker(
        title:String,selection:Binding<TeamMemberFilterSelection>,identifier:String
    ) -> some View {
        Picker(title,selection:selection) {
            Text("\(title): все").tag(TeamMemberFilterSelection.all)
            Text("\(title): не назначен").tag(TeamMemberFilterSelection.unassigned)
            Divider()
            ForEach(model.workspaceTeamMembers()) { member in
                Text(memberFilterTitle(member)).tag(TeamMemberFilterSelection.member(member.id))
            }
        }
        .pickerStyle(.menu)
        .plannerFont(size:11)
        .accessibilityLabel("Фильтр по \(title.lowercased())")
        .accessibilityValue(memberFilterValue(selection.wrappedValue))
        .accessibilityIdentifier(identifier)
    }
    private func memberFilterTitle(_ member:TeamMember) -> String {
        var parts = [member.displayName]
        if !member.jobTitle.isEmpty { parts.append(member.jobTitle) }
        return parts.joined(separator:" · ")
    }
    private func memberFilterValue(_ selection:TeamMemberFilterSelection) -> String {
        switch selection {
        case .all:return "Все"
        case .unassigned:return "Не назначен"
        case .member(let id):return teamFilterMemberValue(id)
        }
    }
    private func teamFilterMemberValue(_ id:TeamEntityID) -> String {
        guard let member = model.teamMember(id:id) else { return "Участник недоступен" }
        return memberFilterTitle(member)
    }
    private var emptyStatusState:(symbol:String,title:String,text:String) {
        switch model.taskStatus {
        case .inProgress:
            return ("circle.dotted","Нет выполняемых задач","Добавь следующий конкретный шаг или переведи существующую задачу в работу.")
        case .testing:
            return ("checkmark.seal","Нет задач на тестировании","Задачи с готовым результатом появятся здесь после перевода в тест.")
        case .blocked:
            return ("lock.open","Нет заблокированных задач","Сейчас ничто не остановлено причиной или незавершённой зависимостью.")
        case .completed:
            return ("checkmark.circle","Здесь появятся результаты","Выполненные задачи сохраняются здесь. Прогресс не теряется.")
        case .archived:
            return ("archivebox","Архив пуст","Убранные задачи останутся доступны здесь, и их можно будет восстановить.")
        }
    }
    private var selectedStatusHint:String {
        switch model.taskStatus {
        case .inProgress:return "Здесь собраны задачи, которые можно продолжать сейчас. Статус меняется через «Изменить»."
        case .testing:return "В тесте находятся задачи с результатом, который нужно проверить перед завершением."
        case .blocked:return "Блокировка возникает из указанной причины или незавершённой зависимости. Открой задачу, чтобы увидеть и изменить причину."
        case .completed:return "Выполненные задачи можно вернуть в работу. «В архив» перемещает запись в архивные задачи."
        case .archived:return "Архивные задачи можно восстановить. Запись, история, блокировки и рабочее состояние сохраняются."
        }
    }
    private var newTaskAuthorizationReason:String? {
        let project = model.suggestedProjectForNewTask
        if let record = model.projectRecord(named:project) {
            return model.authorizationReason(for:.editProjectTasks,projectID:record.id)
        }
        return model.authorizationReason(for:.createProject)
    }
}

@MainActor struct TaskRowView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    var task:PlannerTask
    var executionStatus:TaskExecutionStatus
    var subtaskProgress:TaskProgress
    var matchingSubtask:PlannerTask?
    var onArchive:()->Void
    private var isArchived:Bool { task.status == "archived" }
    private var mutationAuthorizationReason:String? {
        guard let projectID = model.projectRecord(named:task.project)?.id else {
            return "Проект задачи больше не найден."
        }
        return model.authorizationReason(for:.editProjectTasks,projectID:projectID)
    }
    private var mutationUnavailable:Bool {
        !model.dataReady || model.isTaskFamilyMutationPending(task) || mutationAuthorizationReason != nil
    }
    var body:some View {
        PlannerCard(padding:19) {
            HStack(alignment:.top,spacing:layout.scaled(14)) {
                Button {
                    if isArchived { model.restore(task) } else { model.toggle(task) }
                } label: {
                    Image(systemName:isArchived ? "arrow.uturn.backward.circle" : task.status == "done" ? "checkmark.circle.fill" : "circle")
                        .plannerFont(size:23,weight:.light)
                        .foregroundStyle(isArchived ? PlannerTheme.blue : task.status == "done" ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width:layout.scaled(40),height:layout.scaled(40))
                }.buttonStyle(.plain).padding(.top,layout.scaled(2))
                    .accessibilityLabel(
                        isArchived
                            ? "Восстановить задачу «\(task.title)» из архива"
                            : task.status == "done"
                                ? "Вернуть задачу «\(task.title)» в работу"
                                : "Отметить задачу «\(task.title)» выполненной"
                    )
                    .disabled(mutationUnavailable)
                    .help(mutationAuthorizationReason ?? "Изменить состояние задачи")
                    .accessibilityHint(mutationAuthorizationReason ?? "Изменяет состояние задачи")
                VStack(alignment:.leading,spacing:layout.scaled(10)) {
                    Button { model.showTaskDetails(task) } label: {
                        Text(task.title).plannerFont(size:14,weight:.semibold).strikethrough(task.status == "done")
                            .multilineTextAlignment(.leading).frame(maxWidth:.infinity,alignment:.leading)
                    }.buttonStyle(.plain).help("Открыть карточку задачи")
                    if !task.result.isEmpty {
                        Text(task.result).plannerFont(size:12).foregroundStyle(.secondary)
                            .lineSpacing(layout.scaled(3)).lineLimit(3).textSelection(.enabled)
                    }
                    TaskBadgesView(input:task.input,status:executionStatus)
                    if subtaskProgress.total > 0 {
                        SubtaskProgressSummaryView(progress:subtaskProgress)
                    }
                    if let match = matchingSubtask {
                        Label("Найдено в подзадаче: \(match.title)",systemImage:"arrow.turn.down.right")
                            .plannerFont(size:10).foregroundStyle(PlannerTheme.blue).lineLimit(2)
                    }
                }
                Menu {
                    if isArchived {
                        Button("Открыть карточку") { model.showTaskDetails(task) }
                        Button("Изменить") { model.edit(task) }.disabled(mutationUnavailable)
                        Divider()
                        Button("Восстановить из архива") { model.restore(task) }.disabled(mutationUnavailable)
                    } else {
                        Button("Открыть карточку") { model.showTaskDetails(task) }
                        Button("Изменить") { model.edit(task) }.disabled(mutationUnavailable)
                        Button(task.status == "done" ? "Вернуть в работу" : "Завершить") { model.toggle(task) }
                            .disabled(mutationUnavailable)
                        Divider()
                        Button("В архив…",role:.destructive,action:onArchive).disabled(mutationUnavailable)
                    }
                } label: {
                    Image(systemName:"ellipsis").plannerFont(size:17)
                        .frame(width:layout.scaled(40),height:layout.scaled(40))
                }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Действия с задачей \(task.title)")
                    .help(mutationAuthorizationReason ?? "Действия с задачей")
                    .accessibilityHint(mutationAuthorizationReason ?? "Открывает доступные действия с задачей")
            }
        }
        .accessibilityIdentifier("planner.task.row.\(task.id)")
    }
}
struct TaskBadgesView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    var input:TaskInput
    var status:TaskExecutionStatus? = nil
    var body:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(6)) { badges }
            VStack(alignment:.leading,spacing:layout.scaled(6)) { badges }
        }
    }
    @ViewBuilder private var badges:some View {
        if let status {
            MetadataBadge(
                text:status.title,color:status.projectDisplayColor,
                accessibilityText:"Статус: \(status.title.lowercased())"
            )
        }
        MetadataBadge(text:input.project,color:model.projectTint(named:input.project),accessibilityText:"Проект: \(input.project)")
        MetadataBadge(text:PlannerTheme.duration(input.minutes),accessibilityText:"Осталось работы: \(PlannerTheme.duration(input.minutes))")
        MetadataBadge(text:priorityText,color:input.priority == 1 ? .orange : .secondary,accessibilityText:"Приоритет: \(priorityText.lowercased())")
        if !input.due_date.isEmpty {
            MetadataBadge(text:"До \(input.due_date)",color:input.due_date < PlannerClock.day() ? .orange : .secondary,accessibilityText:deadlineAccessibilityText)
        }
    }
    private var priorityText:String { input.priority == 1 ? "Высокий" : input.priority == 3 ? "Низкий" : "Обычный" }
    private var deadlineAccessibilityText:String {
        guard let date = PlannerClock.date(input.due_date) else { return "Срок: \(input.due_date)" }
        return "Срок: \(PlannerTheme.dateLabel(date,format:"d MMMM yyyy"))"
    }
}

struct SubtaskProgressSummaryView:View {
    @Environment(\.plannerLayout) private var layout
    let progress:TaskProgress

    var body:some View {
        HStack(spacing:layout.scaled(8)) {
            Label("\(progress.completed) из \(progress.total) подзадач",systemImage:"square.stack.3d.up")
                .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
            ProgressView(value:progress.fraction)
                .tint(progress.completed == progress.total ? .green : PlannerTheme.blue)
                .frame(maxWidth:layout.scaled(150))
                .accessibilityLabel("Прогресс подзадач")
                .accessibilityValue("\(progress.completed) из \(progress.total), \(Int((progress.fraction*100).rounded())) процентов")
        }
    }
}

@MainActor struct TaskEditorView:View {
    private enum EditorField:Hashable { case title,result,project,minutes,blockReason }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let item:TaskEditorItem
    @State private var input:TaskInput
    @State private var minutes:String
    @State private var hasDeadline:Bool
    @State private var deadline:Date
    @State private var executionStatus:TaskExecutionStatus
    @State private var manualBlockReason:String
    @State private var error:String?
    @State private var confirmDiscard = false
    @State private var confirmProjectMove = false
    @State private var confirmArchive = false
    @State private var pendingProjectMoveInput:TaskInput?
    @State private var pendingArchiveInput:TaskInput?
    @State private var saving = false
    @FocusState private var focusedField:EditorField?
    init(item:TaskEditorItem) {
        self.item = item
        _input = State(initialValue:item.input)
        _minutes = State(initialValue:String(item.input.minutes))
        _hasDeadline = State(initialValue:!item.input.due_date.isEmpty)
        _deadline = State(initialValue:PlannerClock.date(item.input.due_date) ?? Date())
        _executionStatus = State(initialValue:item.executionStatus)
        _manualBlockReason = State(initialValue:item.manualBlockReason)
    }
    private var authorizationReason:String? {
        let project = normalizedProject
        if let record = model.projectRecord(named:project) {
            return model.authorizationReason(for:.editProjectTasks,projectID:record.id)
        }
        return model.authorizationReason(for:.createProject)
    }
    private var authorizationAllowed:Bool { authorizationReason == nil }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:layout.scaled(8)) {
                IconTile(symbol:item.draftID != nil ? "sparkles" : item.parentTaskID != nil ? "square.stack.3d.up" : "checkmark.square",
                         tint:item.draftID != nil ? .purple : .blue,size:34)
                VStack(alignment:.leading,spacing:layout.scaled(5)) {
                    Text(item.title).plannerFont(size:21,weight:.semibold)
                    Text(editorCaption)
                        .plannerFont(size:11).foregroundStyle(.secondary)
                }
                Spacer()
                Button { requestDismiss() } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary).plannerFont(size:20)
                }
                    .buttonStyle(.plain).accessibilityLabel("Закрыть редактор").disabled(saving)
            }.padding(layout.scaled(24))
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(18)) {
                    if let authorizationReason {
                        Label(authorizationReason,systemImage:"lock.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .accessibilityLabel("Редактирование недоступно. \(authorizationReason)")
                    }
                    editorSection(symbol:"text.alignleft",title:"Содержание",tint:PlannerTheme.blue) {
                        taskTextArea(
                            title:"Что сделать",
                            placeholder:"Например, согласовать структуру главной страницы",
                            text:$input.title,
                            limit:180,
                            field:.title,
                            validationMessage:titleValidationMessage,
                            accessibilityIdentifier:"planner.taskEditor.title"
                        )
                        taskTextArea(
                            title:"Как понять, что готово",
                            placeholder:"Опиши конкретный результат или условие готовности",
                            text:$input.result,
                            limit:1600,
                            field:.result,
                            validationMessage:resultValidationMessage,
                            accessibilityIdentifier:"planner.taskEditor.result"
                        )
                    }
                    if item.taskID != nil { stateSection }
                    editorSection(symbol:"slider.horizontal.3",title:"Параметры",tint:.purple) {
                        projectField
                        ViewThatFits(in:.horizontal) {
                            HStack(alignment:.top,spacing:layout.scaled(16)) {
                                durationField
                                priorityField
                            }
                            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                                durationField
                                priorityField
                            }
                        }
                        durationPresets
                        deadlineField
                    }
                    editorChangeNotice
                    if let error { Text(error).plannerFont(size:12).foregroundStyle(.red).textSelection(.enabled) }
                    if !model.dataReady, model.startupError != nil {
                        Text("База перешла в режим восстановления. Введённые данные оставлены в редакторе: их можно скопировать перед закрытием.")
                            .plannerFont(size:12).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }.textFieldStyle(.roundedBorder).padding(layout.scaled(24))
            }.disabled(saving || !authorizationAllowed)
            Divider()
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(8)) {
                    editorStorageNote
                    Spacer(minLength:layout.scaled(8))
                    editorActionButtons
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    editorStorageNote
                    HStack {
                        Spacer(minLength:0)
                        editorActionButtons
                    }
                }
            }.padding(layout.scaled(20))
        }
            .frame(
                width:min(layout.scaled(720),max(layout.scaled(570),layout.viewport.width-layout.scaled(80))),
                height:min(layout.scaled(800),max(layout.scaled(620),layout.viewport.height-layout.scaled(80)))
            )
            .accessibilityIdentifier("planner.taskEditor.sheet")
            .onAppear {
                focusedField = .title
                model.updateTaskEditorDirty(hasUnsavedChanges,editorID:item.id)
            }
            .onChange(of:input) { _ in error = nil }
            .onChange(of:minutes) { _ in error = nil }
            .onChange(of:hasDeadline) { _ in error = nil }
            .onChange(of:deadline) { _ in error = nil }
            .onChange(of:executionStatus) { _ in error = nil }
            .onChange(of:manualBlockReason) { _ in error = nil }
            .onChange(of:hasUnsavedChanges) { dirty in
                model.updateTaskEditorDirty(dirty,editorID:item.id)
            }
            .onDisappear { model.taskEditorDidDisappear(editorID:item.id) }
            .interactiveDismissDisabled(hasUnsavedChanges || saving)
            .onExitCommand(perform:requestDismiss)
            .confirmationDialog("Закрыть без сохранения?",isPresented:$confirmDiscard,titleVisibility:.visible) {
                Button("Не сохранять",role:.destructive) { dismiss() }.disabled(saving)
                Button("Продолжить редактирование",role:.cancel) {}
            } message: {
                Text("Внесённые изменения будут потеряны.")
            }
            .alert("Перенести задачу в другой проект?",isPresented:$confirmProjectMove) {
                Button("Перенести и сохранить") {
                    guard let validated = pendingProjectMoveInput else { return }
                    pendingProjectMoveInput = nil
                    performSave(validated)
                }
                Button("Отмена",role:.cancel) { pendingProjectMoveInput = nil }
            } message: {
                Text("Задача и её подзадачи перейдут в новый проект. Этапы и зависимости будут очищены, а связанные планы дней потребуется пересобрать.")
            }
            .alert("Переместить задачу в архив?",isPresented:$confirmArchive) {
                Button("Архивировать и сохранить",role:.destructive) {
                    guard let validated = pendingArchiveInput else { return }
                    pendingArchiveInput = nil
                    continueSave(validated)
                }
                Button("Отмена",role:.cancel) { pendingArchiveInput = nil }
            } message: {
                Text("Задача исчезнет из рабочих экранов. Содержание, планирование и зависимости сохранятся, а задачу можно будет восстановить из архива.")
            }
    }

    private func editorSection<Content:View>(symbol:String,title:String,tint:Color,
                                              @ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(14)) {
            HStack(spacing:layout.scaled(9)) {
                IconTile(symbol:symbol,tint:tint,size:30)
                Text(title).plannerFont(size:13,weight:.semibold)
            }
            content()
        }
        .padding(layout.scaled(15))
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.07)))
    }

    private var stateSection:some View {
        editorSection(symbol:executionStatus.symbol,title:"Состояние",tint:statusTint(executionStatus)) {
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(7)) {
                    ForEach(TaskExecutionStatus.allCases) { status in
                        statusCard(status)
                    }
                }
                statusMenu
            }
            Text(statusExplanation(executionStatus))
                .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))

            if !item.unfinishedPredecessorTitles.isEmpty {
                Label(dependencyBlockText,systemImage:"link")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                    .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.orange.opacity(0.065),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            }
            if item.activeSubtaskCount > 0 {
                Label("Сначала заверши активные подзадачи: \(item.activeSubtaskCount).",
                      systemImage:"square.stack.3d.up")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                    .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.orange.opacity(0.065),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            }
            if item.parentArchived {
                Label("Родительская задача находится в архиве. Сначала восстанови её.",
                      systemImage:"archivebox.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                    .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.orange.opacity(0.065),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            }
            if executionStatus == .blocked {
                taskTextArea(
                    title:blockReasonIsRequired ? "Причина блокировки" : "Причина блокировки (необязательно)",
                    placeholder:"Например, ожидаем доступ к API или решение команды",
                    text:$manualBlockReason,
                    limit:600,
                    field:.blockReason,
                    validationMessage:blockReasonValidationMessage,
                    accessibilityIdentifier:"planner.taskEditor.blockReason"
                )
            }
            if executionStatus == .archived,item.executionStatus != .archived {
                Label("Архивация будет подтверждена перед сохранением.",systemImage:"archivebox")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
            }
        }
    }

    private func statusCard(_ status:TaskExecutionStatus) -> some View {
        let selected = executionStatus == status
        let unavailableReason = statusUnavailableReason(status)
        return Button { executionStatus = status } label: {
            VStack(spacing:layout.scaled(5)) {
                Image(systemName:selected && differentiateWithoutColor ? "checkmark.circle.fill" : status.symbol)
                    .plannerFont(size:14,weight:.semibold)
                Text(status.title)
                    .plannerFont(size:9,weight:selected ? .semibold : .medium)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
            .foregroundStyle(selected ? statusTint(status) : Color.secondary)
            .frame(maxWidth:.infinity,minHeight:layout.scaled(58))
            .padding(.horizontal,layout.scaled(4))
            .background(
                selected ? statusTint(status).opacity(0.11) : Color.primary.opacity(0.035),
                in:RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
                    .strokeBorder(selected ? statusTint(status).opacity(0.55) : Color.primary.opacity(0.07),
                                  lineWidth:selected ? layout.scaled(1.5) : layout.scaled(1))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailableReason != nil)
        .opacity(unavailableReason == nil ? 1 : 0.42)
        .help(unavailableReason ?? "Установить состояние «\(status.title)»")
        .accessibilityLabel(status.title)
        .accessibilityValue(selected ? "Выбрано" : unavailableReason ?? "Доступно")
        .accessibilityRemoveTraits(.isSelected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var statusMenu:some View {
        Menu {
            ForEach(TaskExecutionStatus.allCases) { status in
                Button {
                    executionStatus = status
                } label: {
                    Label(status.title,systemImage:status.symbol)
                }
                .disabled(statusUnavailableReason(status) != nil)
            }
        } label: {
            HStack(spacing:layout.scaled(10)) {
                Image(systemName:executionStatus.symbol)
                    .plannerFont(size:14,weight:.semibold).foregroundStyle(statusTint(executionStatus))
                Text(executionStatus.title).plannerFont(size:12,weight:.semibold)
                Spacer()
                Image(systemName:"chevron.up.chevron.down")
                    .plannerFont(size:9,weight:.semibold).foregroundStyle(.secondary)
            }
            .padding(.horizontal,layout.scaled(12)).frame(minHeight:layout.scaled(44))
            .background(statusTint(executionStatus).opacity(0.08),
                        in:RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
                .strokeBorder(statusTint(executionStatus).opacity(0.35)))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).buttonStyle(.plain)
        .accessibilityLabel("Состояние задачи")
        .accessibilityValue(executionStatus.title)
    }

    private func statusTint(_ status:TaskExecutionStatus) -> Color {
        switch status {
        case .inProgress:return PlannerTheme.blue
        case .testing:return .purple
        case .blocked:return .orange
        case .completed:return .green
        case .archived:return .secondary
        }
    }

    private func statusExplanation(_ status:TaskExecutionStatus) -> String {
        switch status {
        case .inProgress:return "Задача открыта и доступна для выполнения."
        case .testing:return "Результат готов к проверке или уже проходит тестирование."
        case .blocked:return "Работа остановлена вручную или незавершённой зависимостью."
        case .completed:return "Проверяемый результат получен; рабочие настройки сохранятся."
        case .archived:return "Задача скрыта из рабочих экранов, но данные и связи сохранятся."
        }
    }

    private func statusUnavailableReason(_ status:TaskExecutionStatus) -> String? {
        if item.parentArchived,status != .archived {
            return "Сначала восстанови родительскую задачу из архива."
        }
        if !projectWillChange,!item.unfinishedPredecessorTitles.isEmpty,
           status == .inProgress || status == .testing {
            return "Сначала заверши или убери незавершённые зависимости."
        }
        if status == .completed,item.activeSubtaskCount > 0 {
            return "Сначала заверши активные подзадачи: \(item.activeSubtaskCount)."
        }
        return nil
    }

    private var dependencyBlockText:String {
        let names = item.unfinishedPredecessorTitles.prefix(2).map { "«\($0)»" }.joined(separator:", ")
        let remaining = item.unfinishedPredecessorTitles.count-2
        let suffix = remaining > 0 ? " и ещё \(remaining)" : ""
        return "Блокируют незавершённые зависимости: \(names)\(suffix). Изменить связи можно в планировании."
    }

    private var normalizedManualBlockReason:String {
        manualBlockReason.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private var blockReasonIsRequired:Bool {
        item.unfinishedPredecessorTitles.isEmpty || projectWillChange
    }
    private var blockReasonValidationMessage:String? {
        guard executionStatus == .blocked else { return nil }
        if manualBlockReason.contains("\0") { return "Нулевой символ использовать нельзя." }
        if normalizedManualBlockReason.unicodeScalars.count > 600 {
            return "Сократи причину до 600 символов."
        }
        if blockReasonIsRequired,normalizedManualBlockReason.isEmpty {
            return "Укажи, что мешает продолжить работу."
        }
        return nil
    }

    private func taskTextArea(title:String,placeholder:String,text:Binding<String>,limit:Int,
                              field:EditorField,validationMessage:String?,
                              accessibilityIdentifier:String = "") -> some View {
        let count = text.wrappedValue.trimmingCharacters(in:.whitespacesAndNewlines).unicodeScalars.count
        return VStack(alignment:.leading,spacing:layout.scaled(7)) {
            HStack(alignment:.firstTextBaseline) {
                Text(title).plannerFont(size:12).foregroundStyle(.secondary)
                Spacer()
                Text("\(count)/\(limit)")
                    .plannerFont(size:9,weight:.medium).monospacedDigit()
                    .foregroundStyle(count > limit ? Color.orange : Color.secondary)
            }
            ZStack(alignment:.topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(placeholder)
                        .plannerFont(size:13).foregroundStyle(.tertiary)
                        .padding(.horizontal,layout.scaled(12)).padding(.vertical,layout.scaled(11))
                        .allowsHitTesting(false)
                }
                TextEditor(text:text)
                    .plannerFont(size:13)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal,layout.scaled(6)).padding(.vertical,layout.scaled(5))
                    .focused($focusedField,equals:field)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier(accessibilityIdentifier)
            }
            .frame(minHeight:layout.scaled(105))
            .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
                .strokeBorder(focusedField == field ? PlannerTheme.blue.opacity(0.65) : Color.primary.opacity(0.08),
                              lineWidth:focusedField == field ? layout.scaled(2) : layout.scaled(1)))
            if let validationMessage {
                Label(validationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var projectField:some View {
        FieldCaption("Проект") {
            if item.parentTaskID != nil {
                HStack(spacing:layout.scaled(9)) {
                    Image(systemName:"folder").foregroundStyle(model.projectTint(named:input.project))
                    Text(input.project).plannerFont(size:13,weight:.medium)
                    Spacer()
                }
                .padding(.horizontal,layout.scaled(10)).frame(minHeight:layout.scaled(32))
                .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(7)))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(7)).strokeBorder(Color.primary.opacity(0.08)))
                Text("Проект наследуется от родительской задачи.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                if let parentID = item.parentTaskID,let parent = model.task(id:parentID) {
                    Label("Внутри задачи: \(parent.title)",systemImage:"arrow.turn.up.left")
                        .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary).lineLimit(2)
                }
            } else {
                HStack(spacing:layout.scaled(8)) {
                    TextField("Название проекта",text:$input.project)
                        .plannerFont(size:13).focused($focusedField,equals:.project)
                    if !model.projects.isEmpty {
                        Menu {
                            ForEach(model.projects,id:\.self) { project in
                                Button(project) { input.project = project }
                            }
                        } label: {
                            HStack(spacing:layout.scaled(5)) {
                                Text("Выбрать")
                                Image(systemName:"chevron.down")
                            }
                            .plannerFont(size:10,weight:.medium)
                            .padding(.horizontal,layout.scaled(10)).frame(minHeight:layout.scaled(32))
                            .background(Color.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:layout.scaled(7)))
                        }
                        .menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
                        .help("Выбрать существующий проект")
                    }
                }
                if let projectValidationMessage {
                    Label(projectValidationMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                } else if input.project.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    Text("Пустое название сохранится как «Личное».")
                        .plannerFont(size:9).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var durationField:some View {
        FieldCaption("Осталось работы, мин") {
            TextField("30",text:$minutes)
                .plannerFont(size:13).focused($focusedField,equals:.minutes)
                .accessibilityLabel("Оставшаяся длительность в минутах")
            if let durationValidationMessage {
                Label(durationValidationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var durationPresets:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Text("Быстрый выбор длительности").plannerFont(size:10).foregroundStyle(.secondary)
            HStack(spacing:layout.scaled(6)) {
                ForEach([15,30,60,90,120],id:\.self) { value in durationChoice(value) }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var priorityField:some View {
        FieldCaption("Приоритет") {
            Picker("Приоритет",selection:$input.priority) {
                Text("Высокий").tag(1)
                Text("Обычный").tag(2)
                Text("Низкий").tag(3)
            }
            .pickerStyle(.segmented).labelsHidden().plannerFont(size:11)
            Text(priorityExplanation).plannerFont(size:9).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var deadlineField:some View {
        FieldCaption("Срок") {
            HStack(spacing:layout.scaled(8)) {
                Toggle("Есть срок",isOn:$hasDeadline).toggleStyle(.switch).controlSize(layout.controlSize)
                Spacer()
                if hasDeadline {
                    DatePicker("Срок",selection:$deadline,displayedComponents:.date)
                        .labelsHidden().plannerFont(size:12)
                }
            }.plannerFont(size:12)
            HStack(spacing:layout.scaled(7)) {
                deadlineChoice("Сегодня",daysFromToday:0)
                deadlineChoice("Завтра",daysFromToday:1)
                deadlineChoice("Через неделю",daysFromToday:7)
            }
            Text(hasDeadline ? "Выбранный срок: \(PlannerTheme.dateLabel(deadline,format:"d MMMM yyyy"))" : "Задачу можно оставить без срока.")
                .plannerFont(size:9).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var editorChangeNotice:some View {
        if projectWillChange {
            Label("При переносе этап и зависимости задачи будут очищены. Подзадачи перейдут в тот же проект.",
                  systemImage:"exclamationmark.triangle.fill")
                .plannerFont(size:10,weight:.medium).foregroundStyle(.orange).lineSpacing(layout.scaled(3))
                .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
        } else if item.taskID != nil || item.parentTaskID != nil {
            Label(item.taskID == nil && item.parentTaskID != nil
                  ? "После добавления подзадачи связанные планы дней потребуется пересобрать."
                  : "Содержание и состояние сохраняются вместе. Связанные планы дней потребуется пересобрать.",
                  systemImage:"info.circle")
                .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
        }
    }

    private func durationChoice(_ value:Int) -> some View {
        let selected = durationValue == value
        return Button { minutes = String(value) } label: {
            Text(PlannerTheme.duration(value))
                .plannerFont(size:9,weight:selected ? .semibold : .medium).lineLimit(1)
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .padding(.horizontal,layout.scaled(7)).padding(.vertical,layout.scaled(6))
                .frame(maxWidth:.infinity)
                .background(selected ? PlannerTheme.blue : Color.primary.opacity(0.05),
                            in:RoundedRectangle(cornerRadius:layout.scaled(7),style:.continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Установить длительность \(PlannerTheme.duration(value))")
        .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func deadlineChoice(_ title:String,daysFromToday:Int) -> some View {
        let target = Calendar.current.date(byAdding:.day,value:daysFromToday,to:Calendar.current.startOfDay(for:Date())) ?? Date()
        let selected = hasDeadline && PlannerClock.day(deadline) == PlannerClock.day(target)
        return Button {
            deadline = target
            hasDeadline = true
        } label: {
            Text(title).plannerFont(size:9,weight:selected ? .semibold : .medium).lineLimit(1)
                .foregroundStyle(selected ? Color.white : Color.secondary)
                .padding(.horizontal,layout.scaled(9)).padding(.vertical,layout.scaled(6))
                .frame(maxWidth:.infinity)
                .background(selected ? PlannerTheme.blue : Color.primary.opacity(0.05),
                            in:RoundedRectangle(cornerRadius:layout.scaled(7),style:.continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Установить срок: \(title)")
        .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var editorSaveTitle:String {
        item.parentTaskID == nil ? "Сохранить задачу" : "Сохранить подзадачу"
    }
    private var editorStorageNote:some View {
        Text("Сохраняется только на этом Mac")
            .plannerFont(size:11)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal:true,vertical:false)
    }
    private var editorActionButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button { requestDismiss() } label: {
                ZStack {
                    Text(editorSaveTitle).hidden()
                    Text("Отмена")
                }
                .lineLimit(1)
                .fixedSize()
            }
            .buttonStyle(PlannerSecondaryStyle())
            .keyboardShortcut(.cancelAction)
            .disabled(saving)

            Button(action:save) {
                ZStack {
                    Text(editorSaveTitle).hidden()
                    if saving {
                        HStack(spacing:layout.scaled(7)) {
                            ProgressView().controlSize(.small)
                            Text("Сохраняю…")
                        }
                    } else {
                        Text(editorSaveTitle)
                    }
                }
                .lineLimit(1)
                .fixedSize()
            }
            .buttonStyle(PlannerPrimaryStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(saving || !model.dataReady || !authorizationAllowed || formValidationMessage != nil ||
                      (item.taskID != nil && !hasUnsavedChanges))
            .help(authorizationReason ?? editorSaveTitle)
            .accessibilityHint(authorizationReason ?? "Сохраняет изменения задачи")
            .accessibilityLabel(saving ? "Сохраняю" : item.parentTaskID == nil ? "Сохранить задачу" : "Сохранить подзадачу")
            .accessibilityIdentifier("planner.taskEditor.save")
        }
    }
    private var hasUnsavedChanges:Bool {
        var comparableInput = input
        comparableInput.minutes = item.input.minutes
        comparableInput.due_date = item.input.due_date
        return comparableInput != item.input || minutes != String(item.input.minutes) ||
            (hasDeadline ? PlannerClock.day(deadline) : "") != item.input.due_date ||
            executionStateHasChanges
    }
    private var executionStateHasChanges:Bool {
        guard item.taskID != nil else { return false }
        if executionStatus != item.executionStatus { return true }
        return executionStatus == .blocked && normalizedManualBlockReason !=
            item.manualBlockReason.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private var taskStateChange:TaskStateChange? {
        guard item.taskID != nil,
              executionStateHasChanges || item.executionStatus == .archived else { return nil }
        switch executionStatus {
        case .inProgress:return .inProgress
        case .testing:return .testing
        case .blocked:return .blocked(reason:normalizedManualBlockReason)
        case .completed:return .completed
        case .archived:return .archived
        }
    }
    private var editorCaption:String {
        if item.draftID != nil { return "Проверь результат, время и срок." }
        if item.parentTaskID != nil { return "Один конкретный шаг внутри большой задачи." }
        return "Один проверяемый результат."
    }
    private var durationValue:Int? {
        Int(minutes.trimmingCharacters(in:.whitespacesAndNewlines))
    }
    private var titleValidationMessage:String? {
        let trimmed = input.title.trimmingCharacters(in:.whitespacesAndNewlines)
        if trimmed.isEmpty { return "Напиши, что нужно сделать." }
        if input.title.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmed.unicodeScalars.count > 180 { return "Сократи формулировку до 180 символов." }
        return nil
    }
    private var resultValidationMessage:String? {
        let trimmed = input.result.trimmingCharacters(in:.whitespacesAndNewlines)
        if input.result.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmed.unicodeScalars.count > 1600 { return "Сократи описание результата до 1600 символов." }
        return nil
    }
    private var projectValidationMessage:String? {
        let trimmed = input.project.trimmingCharacters(in:.whitespacesAndNewlines)
        if input.project.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmed.unicodeScalars.count > 60 { return "Сократи название проекта до 60 символов." }
        return nil
    }
    private var durationValidationMessage:String? {
        guard let durationValue,(5...480).contains(durationValue) else {
            return "Укажи целое число от 5 до 480."
        }
        return nil
    }
    private var formValidationMessage:String? {
        titleValidationMessage ?? projectValidationMessage ?? resultValidationMessage ??
            durationValidationMessage ?? statusUnavailableReason(executionStatus) ?? blockReasonValidationMessage
    }
    private var priorityExplanation:String {
        switch input.priority {
        case 1: return "Показывается выше обычных задач."
        case 3: return "Можно выполнить после более важных задач."
        default: return "Стандартный порядок выполнения."
        }
    }
    private var normalizedProject:String {
        let value = input.project.trimmingCharacters(in:.whitespacesAndNewlines)
        return value.isEmpty ? "Личное" : value
    }
    private var projectWillChange:Bool {
        item.taskID != nil && item.parentTaskID == nil && normalizedProject != item.input.project
    }
    private func requestDismiss() {
        guard !saving else { return }
        if hasUnsavedChanges { confirmDiscard = true } else { dismiss() }
    }
    private func save() {
        guard !saving else { return }
        do {
            if let authorizationReason {
                error = authorizationReason
                return
            }
            if let formValidationMessage {
                error = formValidationMessage
                focusFirstInvalidField()
                return
            }
            guard let value = Int(minutes.trimmingCharacters(in:.whitespacesAndNewlines)) else {
                throw PlannerError.invalid("Оставшееся время должно быть целым числом от 5 до 480 минут.")
            }
            input.minutes = value; input.due_date = hasDeadline ? PlannerClock.day(deadline) : ""
            let validated = try input.validated()
            if item.taskID != nil,validated == item.input,!executionStateHasChanges {
                model.editor = nil
                return
            }
            if executionStatus == .archived,item.executionStatus != .archived {
                pendingArchiveInput = validated
                confirmArchive = true
            } else {
                continueSave(validated)
            }
        } catch { self.error = error.localizedDescription }
    }
    private func continueSave(_ validated:TaskInput) {
        if projectWillChange {
            pendingProjectMoveInput = validated
            confirmProjectMove = true
        } else {
            performSave(validated)
        }
    }
    private func performSave(_ validated:TaskInput) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do { try await model.save(validated,editor:item,stateChange:taskStateChange) }
            catch { self.error = error.localizedDescription }
        }
    }
    private func focusFirstInvalidField() {
        if titleValidationMessage != nil { focusedField = .title }
        else if projectValidationMessage != nil { focusedField = .project }
        else if resultValidationMessage != nil { focusedField = .result }
        else if durationValidationMessage != nil { focusedField = .minutes }
        else if blockReasonValidationMessage != nil { focusedField = .blockReason }
    }
}
