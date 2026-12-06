import SwiftUI
import UniformTypeIdentifiers
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct ProjectsView:View {
    @EnvironmentObject private var model:AppModel

    var body:some View {
        Group {
            switch model.projectPath.last {
            case .task(let id):
                if let task = model.tasks.first(where:{ $0.id == id }) {
                    ProjectTaskDetailView(task:task)
                } else {
                    MissingProjectContent(
                        title:"Задача не найдена",
                        text:"Возможно, данные изменились после обновления.",
                        action:{ model.showProjects() }
                    )
                }
            case .project(let project):
                if model.projectRecord(named:project) != nil {
                    ProjectDetailView(project:project).id(project)
                } else {
                    MissingProjectContent(
                        title:"Проект не найден",
                        text:"Он больше не встречается в сохранённых задачах.",
                        action:{ model.showProjects() }
                    )
                }
            case nil:
                ProjectsOverviewView()
            }
        }
    }
}

private enum ProjectListSort:String,CaseIterable,Identifiable {
    case recent
    case name
    case deadline
    case progress

    var id:String { rawValue }
    var title:String {
        switch self {
        case .recent:return "Недавно изменённые"
        case .name:return "По названию"
        case .deadline:return "По ближайшему сроку"
        case .progress:return "По готовности"
        }
    }
    var symbol:String {
        switch self {
        case .recent:return "clock"
        case .name:return "textformat"
        case .deadline:return "calendar"
        case .progress:return "chart.bar.fill"
        }
    }
}

/// The project list treats an unfinished task deadline as real project work,
/// rather than sorting only by the optional passport end date. Invalid dates
/// and tasks hidden under an archived parent do not distort the ordering.
func projectListNearestDeadline(projectName:String,project:PlannerProject?,
                                tasks:[PlannerTask]) -> Date? {
    let archivedParentIDs = Set(tasks.filter {
        $0.project == projectName && $0.parent_task_id == nil && $0.status == "archived"
    }.map(\.id))
    var dates = tasks.filter { task in
        guard task.project == projectName,task.status == "todo" else { return false }
        guard let parentID = task.parent_task_id else { return true }
        return !archivedParentIDs.contains(parentID)
    }.compactMap { canonicalProjectDate($0.due_date) }
    if let projectDate = project.flatMap({ canonicalProjectDate($0.planned_end_date) }) {
        dates.append(projectDate)
    }
    return dates.min()
}

/// `projects.updated_at` intentionally represents project-owned metadata, but
/// the list's "recent" ordering also needs to react to the task work users do
/// most often. Planning timestamps are included because changing a workflow
/// state, assignee or dependency need not rewrite the task row itself.
func projectListLatestActivity(projectName:String,project:PlannerProject?,
                               tasks:[PlannerTask],planning:[TaskPlanning]) -> Date? {
    let projectTasks = tasks.filter { $0.project == projectName }
    let taskIDs = Set(projectTasks.map(\.id))
    var timestamps = [project?.created_at ?? "",project?.updated_at ?? ""]
    for task in projectTasks {
        timestamps.append(contentsOf:[task.created_at,task.updated_at,task.completed_at ?? ""])
    }
    for taskPlanning in planning where taskIDs.contains(taskPlanning.task_id) {
        timestamps.append(contentsOf:[taskPlanning.created_at,taskPlanning.updated_at])
    }
    return timestamps.compactMap(PlannerClock.timestampDate).max()
}

@MainActor private struct ProjectsOverviewView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @State private var projectEditor:ProjectEditorItem?
    @State private var showingTeamDirectory = false
    @State private var projectQuery = ""
    @State private var archiveExpanded = true
    @AppStorage("projectListSort") private var projectListSortRaw = ProjectListSort.recent.rawValue

    private var selectedSort:ProjectListSort {
        ProjectListSort(rawValue:projectListSortRaw) ?? .recent
    }
    private var visibleProjects:[ProjectSummary] {
        sorted(model.projectSummaries.filter(matchesProjectSearch))
    }
    private var visibleArchivedProjects:[ProjectSummary] {
        sorted(model.archivedProjectSummaries.filter(matchesProjectSearch))
    }

    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:layout.pageSectionSpacing) {
                PlannerPageHeader(
                    kicker:"От общей картины к следующему шагу",
                    title:"Проекты",
                    subtitle:"Реальные задачи, сроки и готовность по задачам — в одном месте."
                ) {
                    HStack(spacing:layout.scaled(9)) {
                        Button { showingTeamDirectory = true } label: {
                            Label("Команда",systemImage:"person.3")
                        }
                        .buttonStyle(PlannerSecondaryStyle()).fixedSize()
                        .accessibilityLabel("Открыть справочник участников рабочего пространства")
                        .accessibilityIdentifier("planner.teamDirectory.open")
                        .disabled(!model.dataReady)

                        Button { projectEditor = ProjectEditorItem(project:nil) } label: {
                            Label("Новый проект",systemImage:"plus")
                        }
                            .buttonStyle(PlannerPrimaryStyle()).fixedSize()
                            .accessibilityIdentifier("planner.projects.new")
                            .disabled(
                                !model.dataReady || model.isSavingProject ||
                                    !model.can(.createProject)
                            )
                            .help(
                                model.authorizationReason(for:.createProject) ??
                                    "Создать новый проект"
                            )
                            .accessibilityHint(
                                model.authorizationReason(for:.createProject) ??
                                    "Открывает настройки нового проекта"
                            )
                    }
                }

                projectSearchControls

                if model.projectSummaries.isEmpty && projectQuery.isEmpty {
                    PlannerCard {
                        EmptyState(
                            symbol:model.archivedProjectRecords.isEmpty ? "folder.badge.plus" : "archivebox",
                            title:model.archivedProjectRecords.isEmpty ? "Создай первый проект" : "Нет активных проектов",
                            text:model.archivedProjectRecords.isEmpty
                                ? "Определи цель и сроки, выбери структуру этапов, а задачи и материалы добавь после создания."
                                : "Создай новый проект или восстанови нужный из архива ниже."
                        )
                        Button { projectEditor = ProjectEditorItem(project:nil) } label: {
                            Label("Создать проект",systemImage:"plus")
                        }
                            .buttonStyle(PlannerPrimaryStyle()).frame(maxWidth:.infinity)
                            .disabled(
                                !model.dataReady || model.isSavingProject ||
                                    !model.can(.createProject)
                            )
                            .help(
                                model.authorizationReason(for:.createProject) ??
                                    "Создать новый проект"
                            )
                            .accessibilityHint(
                                model.authorizationReason(for:.createProject) ??
                                    "Открывает настройки нового проекта"
                            )
                    }
                } else if visibleProjects.isEmpty {
                    PlannerCard {
                        EmptyState(
                            symbol:"magnifyingglass",
                            title:"Активные проекты не найдены",
                            text:"Измени запрос или проверь архив проектов ниже."
                        )
                        Button("Очистить поиск") { projectQuery = "" }
                            .buttonStyle(PlannerSecondaryStyle()).frame(maxWidth:.infinity)
                    }
                } else {
                    LazyVGrid(
                        columns:[GridItem(.adaptive(minimum:layout.scaled(285)),spacing:layout.scaled(14))],
                        spacing:layout.scaled(14)
                    ) {
                        ForEach(visibleProjects) { summary in
                            ProjectOverviewCard(summary:summary)
                        }
                    }
                }

                if !model.archivedProjectRecords.isEmpty {
                    archivedProjectsSection
                }

                HStack(alignment:.top,spacing:layout.scaled(10)) {
                    Image(systemName:"info.circle").plannerFont(size:12).foregroundStyle(PlannerTheme.blue)
                        .accessibilityHidden(true)
                    Text("Проект объединяет верхнеуровневые задачи. Крупную задачу можно открыть и разложить на упорядоченные подзадачи; их прогресс считается отдельно и не искажает готовность проекта.")
                        .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                }
                .padding(layout.scaled(15)).frame(maxWidth:.infinity,alignment:.leading)
                .background(PlannerTheme.blue.opacity(0.055),in:RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous)
                    .strokeBorder(PlannerTheme.blue.opacity(0.1)))
            }
            .plannerPageLayout(layout)
        }
        .sheet(item:$projectEditor) { item in
            ProjectEditorSheet(item:item).environmentObject(model)
        }
        .sheet(isPresented:$showingTeamDirectory) {
            WorkspaceTeamDirectorySheet().environmentObject(model)
        }
    }

    private var projectSearchControls:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(10)) { projectSearchField; projectSortMenu }
            VStack(alignment:.leading,spacing:layout.scaled(10)) { projectSearchField; projectSortMenu }
        }
    }

    private var projectSearchField:some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Название, цель или ответственный",text:$projectQuery)
                .textFieldStyle(.plain).plannerFont(size:12)
                .accessibilityLabel("Поиск проектов")
            if !projectQuery.isEmpty {
                Button { projectQuery = "" } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).accessibilityLabel("Очистить поиск проектов")
            }
        }
        .padding(.horizontal,layout.scaled(12)).frame(maxWidth:.infinity,minHeight:layout.scaled(38))
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(10)).strokeBorder(Color.primary.opacity(0.07)))
    }

    private var projectSortMenu:some View {
        Menu {
            Picker("Сортировка проектов",selection:$projectListSortRaw) {
                ForEach(ProjectListSort.allCases) { option in
                    Label(option.title,systemImage:option.symbol).tag(option.rawValue)
                }
            }
        } label: {
            Label(selectedSort.title,systemImage:"arrow.up.arrow.down")
        }
        .buttonStyle(PlannerSecondaryStyle()).fixedSize()
        .accessibilityLabel("Сортировка проектов: \(selectedSort.title)")
    }

    private var archivedProjectsSection:some View {
        PlannerCard(padding:0) {
            DisclosureGroup(isExpanded:$archiveExpanded) {
                VStack(alignment:.leading,spacing:layout.scaled(14)) {
                    Divider()
                    if visibleArchivedProjects.isEmpty {
                        EmptyState(
                            symbol:"magnifyingglass",
                            title:"В архиве нет совпадений",
                            text:"Архивные проекты сохранены целиком. Измени запрос, чтобы увидеть их."
                        )
                    } else {
                        LazyVGrid(
                            columns:[GridItem(.adaptive(minimum:layout.scaled(285)),spacing:layout.scaled(14))],
                            spacing:layout.scaled(14)
                        ) {
                            ForEach(visibleArchivedProjects) { summary in
                                ProjectOverviewCard(summary:summary)
                            }
                        }
                    }
                }
                .padding(.horizontal,layout.scaled(18)).padding(.bottom,layout.scaled(18))
            } label: {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"archivebox.fill",tint:.gray,size:32)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text("Архив проектов").plannerFont(size:14,weight:.semibold)
                        Text("Скрыты из рабочих списков и планирования, данные сохранены полностью.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(model.archivedProjectRecords.count)")
                        .plannerFont(size:11,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(4))
                        .background(Color.primary.opacity(0.055),in:Capsule())
                }
                .padding(layout.scaled(18)).contentShape(Rectangle())
            }
            .tint(.secondary)
        }
    }

    private func matchesProjectSearch(_ summary:ProjectSummary) -> Bool {
        let query = projectQuery.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let project = model.projectRecord(named:summary.name)
        return [summary.name,project?.goal ?? "",project?.definition_of_done ?? "",project?.owner ?? ""]
            .contains { $0.localizedStandardContains(query) }
    }

    private func sorted(_ summaries:[ProjectSummary]) -> [ProjectSummary] {
        let records = Dictionary(uniqueKeysWithValues:summaries.compactMap { summary in
            model.projectRecord(named:summary.name).map { (summary.name,$0) }
        })
        let deadlineByProject = Dictionary(uniqueKeysWithValues:summaries.compactMap { summary in
            projectListNearestDeadline(
                projectName:summary.name,project:records[summary.name],tasks:model.tasks
            ).map { (summary.name,$0) }
        })
        let activityByProject = Dictionary(uniqueKeysWithValues:summaries.compactMap { summary in
            projectListLatestActivity(
                projectName:summary.name,project:records[summary.name],tasks:model.tasks,
                planning:model.projectPlanning(named:summary.name)?.task_planning ?? []
            ).map { (summary.name,$0) }
        })
        return summaries.sorted { lhs,rhs in
            switch selectedSort {
            case .name:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .recent:
                switch (activityByProject[lhs.name],activityByProject[rhs.name]) {
                case let (left?,right?) where left != right:return left > right
                case (_?,nil):return true
                case (nil,_?):return false
                default:break
                }
            case .deadline:
                switch (deadlineByProject[lhs.name],deadlineByProject[rhs.name]) {
                case let (left?,right?) where left != right:return left < right
                case (_?,nil):return true
                case (nil,_?):return false
                default:break
                }
            case .progress:
                if lhs.progress != rhs.progress { return lhs.progress > rhs.progress }
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

@MainActor private struct ProjectOverviewCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let summary:ProjectSummary
    private var projectTint:Color {
        model.projectTint(named:summary.name)
    }

    var body:some View {
        Button { model.showProject(summary.name) } label: {
            PlannerCard(padding:20) {
                VStack(alignment:.leading,spacing:layout.scaled(18)) {
                    HStack(alignment:.top,spacing:layout.scaled(13)) {
                        IconTile(symbol:"folder.fill",tint:projectTint,size:38)
                        VStack(alignment:.leading,spacing:layout.scaled(5)) {
                            Text(summary.name).plannerFont(size:17,weight:.semibold).lineLimit(2)
                            HStack(spacing:layout.scaled(7)) {
                                Text(projectCaption).plannerFont(size:11).foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if projectRecord?.isArchived == true {
                                    MetadataBadge(text:"В архиве",color:.gray).fixedSize()
                                } else if let state = projectState {
                                    MetadataBadge(text:projectStateTitle(state),color:projectStateTint(state))
                                        .fixedSize()
                                }
                            }
                        }
                        Spacer(minLength:layout.scaled(8))
                        ProjectProgressRing(progress:summary.progress,hasPlannedTasks:summary.plannedCount > 0,size:54)
                    }
                    ProgressView(value:summary.progress)
                        .tint(projectTint)
                        .accessibilityLabel("Готовность проекта по задачам")
                        .accessibilityValue(progressAccessibilityValue)
                    HStack(spacing:layout.scaled(14)) {
                        projectStat("В работе",value:"\(summary.activeCount)",color:.blue)
                        projectStat("Готово",value:"\(summary.completedCount)",color:.green)
                        projectStat("Оценка остатка",value:summary.remainingMinutes > 0 ? PlannerTheme.duration(summary.remainingMinutes) : "—",color:.secondary)
                        Spacer(minLength:0)
                        Image(systemName:"chevron.right").plannerFont(size:11,weight:.semibold).foregroundStyle(.tertiary)
                    }
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children:.ignore)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Проект \(summary.name). \(projectStateAccessibilityText) \(projectCaption). \(progressAccessibilityValue)")
    }

    private var projectRecord:PlannerProject? { model.projectRecord(named:summary.name) }
    private var projectState:ProjectState? { projectRecord?.state }
    private var projectStateAccessibilityText:String {
        if projectRecord?.isArchived == true { return "Проект в архиве." }
        return projectState.map { "Состояние: \(projectStateTitle($0))." } ?? ""
    }
    private var projectCaption:String {
        if summary.plannedCount == 0 {
            return summary.hasOnlyArchivedTasks ? "Только задачи в архиве" : "Пока нет задач"
        }
        return "\(summary.plannedCount) \(taskWord(summary.plannedCount))"
    }
    private var progressAccessibilityValue:String {
        summary.plannedCount == 0 ? "Готовность пока не рассчитывается" : "Готовность: \(Int((summary.progress*100).rounded()))%"
    }
    private func projectStat(_ title:String,value:String,color:Color) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(4)) {
            Text(value).plannerFont(size:13,weight:.semibold).foregroundStyle(color)
            Text(title).plannerFont(size:10).foregroundStyle(.secondary)
        }
    }
}

private struct ProjectEditorItem:Identifiable {
    let id = UUID()
    let project:PlannerProject?
}

private enum ProjectCreationTemplate:String,CaseIterable,Identifiable {
    case none
    case informationTechnology

    var id:String { rawValue }
    var title:String {
        switch self {
        case .none:return "Без этапов"
        case .informationTechnology:return "Базовый IT-проект"
        }
    }
    var caption:String {
        switch self {
        case .none:return "Начни с пустого проекта и добавь этапы позже."
        case .informationTechnology:return "Исследование, разработка, тестирование и релиз."
        }
    }
    var symbol:String {
        switch self {
        case .none:return "rectangle.dashed"
        case .informationTechnology:return "square.stack.3d.up"
        }
    }
}

@MainActor private struct ProjectEditorSheet:View {
    private enum EditorField:Hashable { case name,goal,definitionOfDone,owner }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo:.body) private var textAreaHeightScale:CGFloat = 1
    let item:ProjectEditorItem
    @State private var input:ProjectInput
    @State private var includesPlannedStart:Bool
    @State private var plannedStart:Date
    @State private var includesPlannedEnd:Bool
    @State private var plannedEnd:Date
    @State private var creationTemplate:ProjectCreationTemplate
    @State private var didLoad = false
    @State private var saving = false
    @State private var error:String?
    @State private var confirmDiscard = false
    @FocusState private var focusedField:EditorField?

    init(item:ProjectEditorItem) {
        self.item = item
        let value = item.project?.input ?? ProjectInput(state:.active)
        _input = State(initialValue:value)
        _includesPlannedStart = State(initialValue:!value.planned_start_date.isEmpty)
        let storedStart = canonicalProjectDate(value.planned_start_date)
        let storedEnd = canonicalProjectDate(value.planned_end_date)
        let today = Date()
        _plannedStart = State(initialValue:storedStart ?? min(today,storedEnd ?? today))
        _includesPlannedEnd = State(initialValue:!value.planned_end_date.isEmpty)
        _plannedEnd = State(initialValue:storedEnd ?? max(today,storedStart ?? today))
        _creationTemplate = State(initialValue:.informationTechnology)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            sheetHeader
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(18)) {
                    if !authorizationAllowed,let authorizationReason {
                        Label(authorizationReason,systemImage:"lock.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    }
                    projectPreview
                    editorSection(symbol:"text.alignleft",title:"Основное",tint:projectTint) {
                        nameField
                        projectTextArea(
                            title:"Цель проекта",
                            placeholder:"Опиши результат, ради которого создаётся проект",
                            text:$input.goal,
                            limit:1600,
                            field:.goal,
                            validationMessage:goalValidationMessage
                        )
                    }
                    editorSection(symbol:"slider.horizontal.3",title:"Управление",tint:.blue) {
                        stateSelector
                        ownerField
                        accentSelector
                    }
                    editorSection(symbol:"calendar.badge.clock",title:"Плановый период",tint:.purple) {
                        plannedPeriodFields
                    }
                    editorSection(symbol:"checkmark.seal",title:"Критерии завершения",tint:.green) {
                        projectTextArea(
                            title:"Как понять, что проект завершён",
                            placeholder:"Например: продукт опубликован, критические сценарии проверены, документация передана",
                            text:$input.definition_of_done,
                            limit:2000,
                            field:.definitionOfDone,
                            validationMessage:definitionValidationMessage
                        )
                        Text("Критерии помогают принять результат, но не завершают задачи и этапы автоматически.")
                            .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                    }
                    if item.project == nil {
                        editorSection(symbol:"square.stack.3d.up",title:"Структура проекта",tint:.teal) {
                            templateSelector
                        }
                    }
                    if let error {
                        Label(error,systemImage:"exclamationmark.triangle.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.red)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.red.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .textSelection(.enabled)
                    }
                    if !model.dataReady,model.startupError != nil {
                        Text("База перешла в режим восстановления. Введённые данные оставлены в редакторе: их можно скопировать перед закрытием.")
                            .plannerFont(size:10).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
                .padding(layout.scaled(22))
            }
            .disabled(saving || !authorizationAllowed)
            Divider()
            sheetFooter
        }
        .frame(
            width:min(layout.scaled(720),max(layout.scaled(610),layout.viewport.width-layout.scaled(80))),
            height:min(layout.scaled(790),max(layout.scaled(570),layout.viewport.height-layout.scaled(80)))
        )
        .onAppear(perform:load)
        .onChange(of:preparedInput) { _ in error = nil }
        .onChange(of:creationTemplate) { _ in error = nil }
        .onChange(of:hasUnsavedChanges) { dirty in
            model.updateProjectEditorDirty(dirty,editorID:item.id)
        }
        .onDisappear { model.projectEditorDidDisappear(editorID:item.id) }
        .interactiveDismissDisabled(hasUnsavedChanges || saving)
        .onExitCommand(perform:requestDismiss)
        .confirmationDialog("Закрыть без сохранения?",isPresented:$confirmDiscard,titleVisibility:.visible) {
            Button("Не сохранять",role:.destructive) { dismiss() }.disabled(saving)
            Button("Продолжить редактирование",role:.cancel) {}
        } message: {
            Text(item.project == nil
                 ? "Новый проект и выбранная структура этапов не будут созданы."
                 : "Изменения настроек проекта не будут сохранены.")
        }
    }

    private var sheetHeader:some View {
        HStack(spacing:layout.scaled(12)) {
            IconTile(
                symbol:item.project == nil ? "folder.badge.plus" : "slider.horizontal.3",
                tint:projectTint,
                size:40
            )
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(item.project == nil ? "Новый проект" : "Настроить проект")
                    .plannerFont(size:21,weight:.semibold)
                Text(item.project == nil
                     ? "Собери рабочее пространство под результат и будущие задачи."
                     : "Уточни цель, сроки и правила управления проектом.")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength:layout.scaled(12))
            if saving { ProgressView().controlSize(.small) }
            Button(action:requestDismiss) {
                Image(systemName:"xmark.circle.fill")
                    .foregroundStyle(.secondary).plannerFont(size:20)
            }
            .buttonStyle(.plain).accessibilityLabel("Закрыть редактор проекта").disabled(saving)
        }
        .padding(layout.scaled(22))
    }

    private var projectPreview:some View {
        HStack(spacing:layout.scaled(12)) {
            IconTile(symbol:"folder.fill",tint:projectTint,size:46)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(trimmedName.isEmpty ? "Название проекта" : trimmedName)
                    .plannerFont(size:15,weight:.semibold).lineLimit(1)
                    .foregroundStyle(trimmedName.isEmpty ? Color.secondary : Color.primary)
                HStack(spacing:layout.scaled(7)) {
                    MetadataBadge(text:projectStateTitle(input.state),color:projectStateTint(input.state))
                    if !visibleOwnerName.isEmpty {
                        Text(visibleOwnerName).plannerFont(size:10).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength:0)
            Image(systemName:"checkmark.circle.fill")
                .plannerFont(size:14,weight:.semibold).foregroundStyle(projectTint)
        }
        .padding(layout.scaled(13)).frame(maxWidth:.infinity,alignment:.leading)
        .background(projectTint.opacity(0.055),in:RoundedRectangle(cornerRadius:layout.scaled(12),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(12),style:.continuous)
            .strokeBorder(projectTint.opacity(0.16)))
        .accessibilityElement(children:.combine)
    }

    private var nameField:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            HStack(alignment:.firstTextBaseline) {
                Text("Название").plannerFont(size:12).foregroundStyle(.secondary)
                Spacer()
                Text("\(trimmedName.unicodeScalars.count)/60")
                    .plannerFont(size:9,weight:.medium).monospacedDigit()
                    .foregroundStyle(trimmedName.unicodeScalars.count > 60 ? Color.orange : Color.secondary)
            }
            TextField("Например, Новая версия мобильного приложения",text:$input.name)
                .textFieldStyle(.roundedBorder).plannerFont(size:13)
                .focused($focusedField,equals:.name)
                .accessibilityLabel("Название проекта")
                .accessibilityIdentifier("planner.projectEditor.name")
            if let visibleNameValidationMessage {
                Label(visibleNameValidationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }
    }

    private var ownerField:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            HStack(alignment:.firstTextBaseline) {
                Text("Ответственный").plannerFont(size:11).foregroundStyle(.secondary)
                Spacer()
                if typedProjectOwner == nil {
                    Text("\(trimmedOwner.unicodeScalars.count)/120")
                        .plannerFont(size:8,weight:.medium).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if let typedProjectOwner {
                HStack(spacing:layout.scaled(8)) {
                    Image(systemName:"person.crop.circle.fill")
                        .plannerFont(size:13,weight:.semibold).foregroundStyle(projectTint)
                    Text(typedProjectOwner.displayName).plannerFont(size:12,weight:.medium)
                    if !typedProjectOwner.jobTitle.isEmpty {
                        Text(typedProjectOwner.jobTitle).plannerFont(size:10).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:0)
                }
                .padding(.horizontal,layout.scaled(10)).frame(minHeight:layout.scaled(34))
                .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(8)))
                .accessibilityElement(children:.combine)
                .accessibilityLabel("Ответственный: \(typedProjectOwner.displayName)")
                Text("Руководитель связан с карточкой участника. Изменить его можно в настройках команды проекта.")
                    .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            } else {
                TextField("Человек или команда",text:$input.owner)
                    .textFieldStyle(.roundedBorder).plannerFont(size:12)
                    .focused($focusedField,equals:.owner)
                    .accessibilityLabel("Ответственный")
                if let ownerValidationMessage {
                    Label(ownerValidationMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                }
            }
        }
    }

    private var typedProjectOwner:TeamMember? {
        item.project.flatMap { model.projectTeamOwner(projectID:$0.id) }
    }

    private var stateSelector:some View {
        VStack(alignment:.leading,spacing:layout.scaled(9)) {
            Text("Состояние").plannerFont(size:11).foregroundStyle(.secondary)
            LazyVGrid(
                columns:[GridItem(.adaptive(minimum:layout.scaled(116)),spacing:layout.scaled(8))],
                spacing:layout.scaled(8)
            ) {
                ForEach(stateChoices) { state in
                    stateButton(state)
                }
            }
            Text(projectStateExplanation(input.state))
                .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
        }
    }

    private func stateButton(_ state:ProjectState) -> some View {
        let selected = input.state == state
        let tint = projectStateTint(state)
        return Button { input.state = state } label: {
            HStack(spacing:layout.scaled(7)) {
                Image(systemName:selected && differentiateWithoutColor ? "checkmark.circle.fill" : projectStateSymbol(state))
                    .plannerFont(size:11,weight:.semibold)
                Text(projectStateTitle(state)).plannerFont(size:10,weight:selected ? .semibold : .medium)
                    .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:0)
            }
            .foregroundStyle(selected ? tint : Color.secondary)
            .padding(.horizontal,layout.scaled(10)).frame(maxWidth:.infinity,minHeight:layout.scaled(38))
            .background(selected ? tint.opacity(0.11) : Color.primary.opacity(0.035),
                        in:RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9),style:.continuous)
                .strokeBorder(selected ? tint.opacity(0.48) : Color.primary.opacity(0.07),
                              lineWidth:selected ? layout.scaled(1.5) : layout.scaled(1)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(projectStateTitle(state))
        .accessibilityValue(selected ? "Выбрано" : "Доступно")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var accentSelector:some View {
        VStack(alignment:.leading,spacing:layout.scaled(9)) {
            Text("Цвет проекта").plannerFont(size:11).foregroundStyle(.secondary)
            HStack(spacing:layout.scaled(11)) {
                ForEach(ProjectAccent.allCases) { accent in
                    let tint = projectAccentTint(accent,fallbackName:trimmedName)
                    Button { input.accent = accent } label: {
                        ZStack {
                            Circle().fill(tint.opacity(accent == .automatic ? 0.16 : 1))
                            if accent == .automatic {
                                Image(systemName:"wand.and.stars")
                                    .plannerFont(size:9,weight:.semibold).foregroundStyle(tint)
                            }
                            if input.accent == accent {
                                Image(systemName:"checkmark")
                                    .plannerFont(size:9,weight:.bold)
                                    .foregroundStyle(accent == .automatic ? tint : Color.white)
                                    .offset(y:accent == .automatic ? layout.scaled(7) : 0)
                            }
                        }
                        .frame(width:layout.scaled(27),height:layout.scaled(27))
                        .padding(layout.scaled(3))
                        .overlay(Circle().strokeBorder(input.accent == accent ? tint : Color.clear,
                                                       lineWidth:layout.scaled(2)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(projectAccentTitle(accent))
                    .accessibilityValue(input.accent == accent ? "Выбрано" : "Доступно")
                    .help(projectAccentTitle(accent))
                }
                Spacer(minLength:0)
            }
            Text(input.accent == .automatic
                 ? "Автоматический цвет зависит от названия проекта."
                 : "Выбранный цвет сохранится при переименовании проекта.")
                .plannerFont(size:9).foregroundStyle(.secondary)
        }
    }

    private var plannedPeriodFields:some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(18)) {
                    plannedDateField(title:"Начало",enabled:$includesPlannedStart,date:$plannedStart)
                    plannedDateField(title:"Окончание",enabled:$includesPlannedEnd,date:$plannedEnd)
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    plannedDateField(title:"Начало",enabled:$includesPlannedStart,date:$plannedStart)
                    plannedDateField(title:"Окончание",enabled:$includesPlannedEnd,date:$plannedEnd)
                }
            }
            if let plannedPeriodValidationMessage {
                Label(plannedPeriodValidationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            } else {
                Text("Это ориентир проекта. Сроки этапов и отдельных задач настраиваются независимо.")
                    .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            }
        }
    }

    private func plannedDateField(title:String,enabled:Binding<Bool>,date:Binding<Date>) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Toggle(title,isOn:enabled).toggleStyle(.switch).controlSize(layout.controlSize)
            DatePicker(title,selection:date,displayedComponents:.date)
                .labelsHidden().disabled(!enabled.wrappedValue)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var templateSelector:some View {
        VStack(alignment:.leading,spacing:layout.scaled(11)) {
            LazyVGrid(
                columns:[GridItem(.adaptive(minimum:layout.scaled(220)),spacing:layout.scaled(10))],
                spacing:layout.scaled(10)
            ) {
                ForEach(ProjectCreationTemplate.allCases) { template in
                    templateButton(template)
                }
            }
            if creationTemplate == .informationTechnology {
                VStack(alignment:.leading,spacing:layout.scaled(7)) {
                    ForEach(Array(itStageNames.enumerated()),id:\.offset) { index,name in
                        HStack(spacing:layout.scaled(8)) {
                            Text("\(index+1)").plannerFont(size:8,weight:.semibold).foregroundStyle(projectTint)
                                .frame(width:layout.scaled(20),height:layout.scaled(20))
                                .background(projectTint.opacity(0.1),in:Circle())
                            Text(name).plannerFont(size:10,weight:.medium)
                            Spacer(minLength:0)
                            if index == 0,input.state == .active {
                                MetadataBadge(text:"Активный",color:.blue)
                            }
                        }
                    }
                }
                .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
            }
            Text("Шаблон создаёт только этапы. Их названия, сроки, ответственных и WIP-лимиты можно изменить в графике проекта.")
                .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
        }
    }

    private func templateButton(_ template:ProjectCreationTemplate) -> some View {
        let selected = creationTemplate == template
        return Button { creationTemplate = template } label: {
            HStack(alignment:.top,spacing:layout.scaled(10)) {
                Image(systemName:template.symbol).plannerFont(size:14,weight:.semibold)
                    .foregroundStyle(selected ? projectTint : Color.secondary)
                    .frame(width:layout.scaled(31),height:layout.scaled(31))
                    .background((selected ? projectTint : Color.secondary).opacity(0.09),
                                in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                VStack(alignment:.leading,spacing:layout.scaled(4)) {
                    Text(template.title).plannerFont(size:11,weight:.semibold)
                    Text(template.caption).plannerFont(size:9).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                Spacer(minLength:0)
                Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                    .plannerFont(size:13,weight:.semibold)
                    .foregroundStyle(selected ? projectTint : Color.secondary.opacity(0.55))
            }
            .padding(layout.scaled(11)).frame(maxWidth:.infinity,minHeight:layout.scaled(68),alignment:.leading)
            .background(selected ? projectTint.opacity(0.055) : Color.primary.opacity(0.025),
                        in:RoundedRectangle(cornerRadius:layout.scaled(10),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(10),style:.continuous)
                .strokeBorder(selected ? projectTint.opacity(0.38) : Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(template.title). \(template.caption)")
        .accessibilityValue(selected ? "Выбрано" : "Доступно")
    }

    private func projectTextArea(title:String,placeholder:String,text:Binding<String>,limit:Int,
                                 field:EditorField,validationMessage:String?) -> some View {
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
                        .plannerFont(size:12).foregroundStyle(.tertiary)
                        .padding(.horizontal,layout.scaled(12)).padding(.vertical,layout.scaled(10))
                        .allowsHitTesting(false)
                }
                TextEditor(text:text)
                    .plannerFont(size:12).scrollContentBackground(.hidden)
                    .padding(.horizontal,layout.scaled(6)).padding(.vertical,layout.scaled(5))
                    .focused($focusedField,equals:field)
                    .accessibilityLabel(title)
            }
            .frame(height:layout.scaled(105)*textAreaHeightScale)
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

    private func editorSection<Content:View>(symbol:String,title:String,tint:Color,
                                              @ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(14)) {
            HStack(spacing:layout.scaled(9)) {
                IconTile(symbol:symbol,tint:tint,size:30)
                Text(title).plannerFont(size:13,weight:.semibold)
            }
            content()
        }
        .padding(layout.scaled(15)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.07)))
    }

    private var sheetFooter:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(10)) {
                Label("Сохраняется только на этом Mac",systemImage:"lock")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                Spacer(minLength:layout.scaled(10))
                actionButtons
            }
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                Label("Сохраняется только на этом Mac",systemImage:"lock")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                HStack { Spacer(minLength:0); actionButtons }
            }
        }
        .padding(layout.scaled(18))
    }

    private var actionButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button(role:.cancel,action:requestDismiss) {
                ZStack {
                    actionButtonSizingContent
                    Text("Отмена")
                }
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction).disabled(saving)

            Button(action:save) {
                ZStack {
                    actionButtonSizingContent
                    if saving {
                        HStack(spacing:layout.scaled(7)) {
                            ProgressView().controlSize(.small)
                            Text("Сохраняю…")
                        }
                    } else {
                        Text(saveTitle)
                    }
                }
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut("s",modifiers:.command)
            .disabled(!canSave)
            .help(authorizationReason ?? saveTitle)
            .accessibilityLabel(saving ? "Сохраняю проект" : saveTitle)
            .accessibilityHint(authorizationReason ?? "Сохраняет настройки проекта")
            .accessibilityIdentifier("planner.projectEditor.save")
        }
    }

    private var actionButtonSizingContent:some View {
        Text("Сохранить изменения").hidden()
    }

    private var projectTint:Color {
        projectAccentTint(input.accent,fallbackName:trimmedName.isEmpty ? item.project?.name ?? "Новый проект" : trimmedName)
    }
    private var stateChoices:[ProjectState] {
        item.project == nil ? [.planned,.active] : ProjectState.allCases
    }
    private var itStageNames:[String] {
        ["Исследование и требования","Разработка","Тестирование","Релиз"]
    }
    private var initialStages:[ProjectStageInput] {
        guard item.project == nil,creationTemplate == .informationTechnology else { return [] }
        return itStageNames.enumerated().map { index,name in
            ProjectStageInput(
                name:name,
                state:index == 0 && input.state == .active ? .active : .planned,
                accent:.automatic
            )
        }
    }
    private var saveTitle:String { item.project == nil ? "Создать проект" : "Сохранить изменения" }
    private var trimmedName:String { input.name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var trimmedGoal:String { input.goal.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var trimmedDefinition:String {
        input.definition_of_done.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private var trimmedOwner:String { input.owner.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var visibleOwnerName:String {
        typedProjectOwner?.displayName ?? trimmedOwner
    }
    private var nameValidationMessage:String? {
        if trimmedName.isEmpty { return "Укажи название проекта." }
        if input.name.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedName.unicodeScalars.count > 60 { return "Сократи название до 60 символов." }
        if model.projectRecords.contains(where:{
            $0.id != item.project?.id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) { return "Проект с таким названием уже существует." }
        return nil
    }
    private var visibleNameValidationMessage:String? {
        guard let message = nameValidationMessage else { return nil }
        return input.name.isEmpty ? nil : message
    }
    private var goalValidationMessage:String? {
        if input.goal.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedGoal.unicodeScalars.count > 1600 { return "Сократи цель до 1600 символов." }
        return nil
    }
    private var definitionValidationMessage:String? {
        if input.definition_of_done.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedDefinition.unicodeScalars.count > 2000 { return "Сократи критерии до 2000 символов." }
        return nil
    }
    private var ownerValidationMessage:String? {
        if input.owner.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedOwner.unicodeScalars.count > 120 { return "Сократи имя ответственного до 120 символов." }
        return nil
    }
    private var plannedPeriodValidationMessage:String? {
        if includesPlannedStart && includesPlannedEnd &&
            Calendar.current.compare(plannedStart,to:plannedEnd,toGranularity:.day) == .orderedDescending {
            return "Плановое начало не может быть позже окончания."
        }
        return nil
    }
    private var formValidationMessage:String? {
        nameValidationMessage ?? goalValidationMessage ?? definitionValidationMessage ??
            ownerValidationMessage ?? plannedPeriodValidationMessage
    }
    private var preparedInput:ProjectInput {
        var value = input
        value.planned_start_date = includesPlannedStart ? PlannerClock.day(plannedStart) : ""
        value.planned_end_date = includesPlannedEnd ? PlannerClock.day(plannedEnd) : ""
        return value
    }
    private var baselineInput:ProjectInput { item.project?.input ?? ProjectInput(state:.active) }
    private var hasUnsavedChanges:Bool {
        didLoad && (preparedInput != baselineInput ||
                    (item.project == nil && creationTemplate != .informationTechnology))
    }
    private var canSave:Bool {
        didLoad && authorizationAllowed && !saving && !model.isSavingProject && model.dataReady && formValidationMessage == nil &&
            (item.project == nil || hasUnsavedChanges)
    }
    private var authorizationAction:ProjectAuthorizationAction {
        item.project == nil ? .createProject : .editProjectSettings
    }
    private var authorizationAllowed:Bool {
        model.can(authorizationAction,projectID:item.project?.id)
    }
    private var authorizationReason:String? {
        model.authorizationReason(for:authorizationAction,projectID:item.project?.id)
    }

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        model.updateProjectEditorDirty(hasUnsavedChanges,editorID:item.id)
        DispatchQueue.main.async { focusedField = .name }
    }
    private func requestDismiss() {
        guard !saving else { return }
        if hasUnsavedChanges { confirmDiscard = true }
        else { dismiss() }
    }
    private func focusFirstInvalidField() {
        if nameValidationMessage != nil { focusedField = .name }
        else if goalValidationMessage != nil { focusedField = .goal }
        else if definitionValidationMessage != nil { focusedField = .definitionOfDone }
        else if ownerValidationMessage != nil { focusedField = .owner }
    }
    private func save() {
        guard !saving else { return }
        guard authorizationAllowed else {
            error = authorizationReason ?? "Недостаточно прав для сохранения проекта."
            return
        }
        do {
            if let formValidationMessage {
                error = formValidationMessage
                focusFirstInvalidField()
                return
            }
            let validated = try preparedInput.validated()
            saving = true
            Task { @MainActor in
                defer { saving = false }
                do {
                    _ = try await model.saveProject(
                        project:item.project,input:validated,initialStages:initialStages
                    )
                    model.updateProjectEditorDirty(false,editorID:item.id)
                    dismiss()
                } catch is CancellationError {
                    self.error = "Сохранение отменено из-за изменения хранилища. Настройки проекта оставлены в редакторе."
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } catch {
            self.error = error.localizedDescription
            focusFirstInvalidField()
        }
    }
}

private func projectAccentTint(_ accent:ProjectAccent,fallbackName:String) -> Color {
    switch accent {
    case .automatic:return PlannerTheme.project(fallbackName.isEmpty ? "Новый проект" : fallbackName)
    case .blue:return .blue
    case .purple:return .purple
    case .teal:return .teal
    case .green:return .green
    case .orange:return .orange
    case .indigo:return .indigo
    case .red:return .red
    }
}

private func projectAccentTitle(_ accent:ProjectAccent) -> String {
    switch accent {
    case .automatic:return "Автоматический цвет"
    case .blue:return "Синий"
    case .purple:return "Фиолетовый"
    case .teal:return "Бирюзовый"
    case .green:return "Зелёный"
    case .orange:return "Оранжевый"
    case .indigo:return "Индиго"
    case .red:return "Красный"
    }
}

private func projectStateTitle(_ state:ProjectState) -> String {
    switch state {
    case .planned:return "Запланирован"
    case .active:return "В работе"
    case .paused:return "На паузе"
    case .completed:return "Завершён"
    }
}

private func projectStateSymbol(_ state:ProjectState) -> String {
    switch state {
    case .planned:return "calendar"
    case .active:return "play.circle.fill"
    case .paused:return "pause.circle.fill"
    case .completed:return "checkmark.circle.fill"
    }
}

private func projectStateTint(_ state:ProjectState) -> Color {
    switch state {
    case .planned:return .secondary
    case .active:return PlannerTheme.blue
    case .paused:return .orange
    case .completed:return .green
    }
}

private func projectStateExplanation(_ state:ProjectState) -> String {
    switch state {
    case .planned:return "Проект подготовлен, но активная работа ещё не началась."
    case .active:return "Проект выполняется сейчас и доступен для планирования задач."
    case .paused:return "Работа временно остановлена; данные и структура проекта сохраняются."
    case .completed:return "Результат проекта принят. Незавершённые задачи не изменятся автоматически."
    }
}

struct ProjectDashboardState:Equatable,Sendable {
    let project:String
    let today:String
    let activeTasks:[PlannerTask]
    let completedTasks:[PlannerTask]
    let archivedTasks:[PlannerTask]
    let plannedTasks:[PlannerTask]
    let withoutDeadlineTasks:[PlannerTask]
    let invalidDeadlineTasks:[PlannerTask]
    let overdueTasks:[PlannerTask]
    let attentionTasks:[PlannerTask]

    init(project:String,tasks:[PlannerTask],today:String = PlannerClock.day()) {
        self.project = project
        self.today = today
        // Project readiness is based on top-level deliverables. Subtasks have
        // their own progress and must not inflate the project denominator.
        let exact = tasks.filter { $0.project == project && $0.parent_task_id == nil }
        let active = Self.ordered(exact.filter { $0.status == "todo" })
        let completed = Self.ordered(exact.filter { $0.status == "done" })
        activeTasks = active
        completedTasks = completed
        archivedTasks = Self.ordered(exact.filter { $0.status == "archived" })
        plannedTasks = Self.ordered(active + completed)
        withoutDeadlineTasks = Self.ordered((active + completed).filter { $0.due_date.isEmpty })
        invalidDeadlineTasks = Self.ordered((active + completed).filter {
            !$0.due_date.isEmpty && canonicalProjectDate($0.due_date) == nil
        })
        overdueTasks = active.filter { projectDeadlineBucket($0,today:today) == .past }
        attentionTasks = active.filter { task in
            let deadlineBucket = projectDeadlineBucket(task,today:today)
            let invalidDate = deadlineBucket == .invalidDeadline
            let dueNow = deadlineBucket == .past || deadlineBucket == .today
            let highPriorityWithoutDate = task.priority == 1 && task.due_date.isEmpty
            return invalidDate || dueNow || highPriorityWithoutDate
        }
    }

    var nextTask:PlannerTask? { activeTasks.first }
    var nearestDatedTask:PlannerTask? {
        activeTasks.first { canonicalProjectDate($0.due_date) != nil }
    }
    var minimumDueDate:Date? { plannedTasks.compactMap { canonicalProjectDate($0.due_date) }.min() }
    var maximumDueDate:Date? { plannedTasks.compactMap { canonicalProjectDate($0.due_date) }.max() }

    static func ordered(_ tasks:[PlannerTask]) -> [PlannerTask] {
        tasks.sorted { lhs,rhs in
            let leftDate = canonicalProjectDate(lhs.due_date)
            let rightDate = canonicalProjectDate(rhs.due_date)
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
}

private enum ProjectDetailTab:String,CaseIterable,Identifiable {
    case overview = "Обзор"
    case plan = "План и задачи"
    case discussions = "Обсуждения"
    case notes = "Заметки"
    case materials = "Материалы"
    case activity = "Активность"
    var id:String { rawValue }
    var accessibilityID:String {
        switch self {
        case .overview:return "overview"
        case .plan:return "plan"
        case .discussions:return "discussions"
        case .notes:return "notes"
        case .materials:return "materials"
        case .activity:return "activity"
        }
    }
    var symbol:String {
        switch self {
        case .overview:return "rectangle.grid.2x2"
        case .plan:return "calendar.badge.clock"
        case .discussions:return "bubble.left.and.bubble.right"
        case .notes:return "note.text"
        case .materials:return "folder"
        case .activity:return "clock.arrow.circlepath"
        }
    }
}

private enum ProjectHeaderStageKind {
    case active
    case paused
    case attention
    case completed
    case unassigned
    case empty
    case missing
}

private struct ProjectHeaderStageState {
    let kind:ProjectHeaderStageKind
    let title:String
    let detail:String
    let stageID:Int64?
}

private enum ProjectTaskScope:String,CaseIterable,Identifiable {
    case all = "Все"
    case active = "В работе"
    case completed = "Завершено"
    case withoutDeadline = "Без срока"
    case invalidDeadline = "Ошибки дат"
    var id:String { rawValue }
}

private enum ProjectPlanningAssigneeFilter:Hashable {
    case all
    case unassigned
    case member(TeamEntityID)
    case legacy(String)
}

/// Archived parent tasks hide their children everywhere else in the app. Keep
/// the project timeline on the same rule so a hidden child cannot inflate a
/// stage total or silently widen the calendar window.
private func projectTimelineEligibleTasks(_ tasks:[PlannerTask]) -> [PlannerTask] {
    let archivedParentIDs = Set(tasks.compactMap { task in
        task.parent_task_id == nil && task.status == "archived" ? task.id : nil
    })
    return tasks.filter { task in
        guard task.status != "archived" else { return false }
        guard let parentID = task.parent_task_id else { return true }
        return !archivedParentIDs.contains(parentID)
    }
}

@MainActor private struct ProjectDetailView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @Environment(\.scenePhase) private var scenePhase
    let project:String
    @State private var selectedTab:ProjectDetailTab = .overview
    @State private var selectedScope:ProjectTaskScope = .all
    @State private var timelineZoom:ProjectTimelineZoom = .weeks
    @State private var showCompleted = true
    @State private var expandedTaskIDs:Set<Int64> = []
    @State private var today = PlannerClock.day()
    @State private var showPlanningFilters = false
    @State private var kindFilter:ProjectWorkItemKind?
    @State private var workflowFilter:ProjectWorkflowState?
    @State private var stageFilterID:Int64?
    @State private var assigneeFilter:ProjectPlanningAssigneeFilter = .all
    @State private var labelFilter = ""
    @State private var blockedOnly = false
    @State private var planningTask:PlannerTask?
    @State private var stageEditor:ProjectStageEditorItem?
    @State private var stageToDelete:ProjectStage?
    @State private var projectEditor:ProjectEditorItem?
    @State private var teamProject:PlannerProject?
    @State private var teamFocusMemberID:TeamEntityID?
    @State private var expandedPassportFields:Set<String> = []
    @State private var confirmProjectArchiving = false
    @State private var confirmProjectDuplication = false

    private var summary:ProjectSummary? {
        model.projectRecord(named:project) == nil ? nil : model.projectSummary(named:project)
    }
    private var projectRecord:PlannerProject? { model.projectRecord(named:project) }
    private var projectAccent:Color { model.projectTint(named:project) }
    private var projectID:Int64? { projectRecord?.id }
    private var canEditSettings:Bool {
        projectID.map { model.can(.editProjectSettings,projectID:$0) } ?? false
    }
    private var canEditTasks:Bool {
        projectID.map { model.can(.editProjectTasks,projectID:$0) } ?? false
    }
    private var canManageLifecycle:Bool {
        projectID.map { model.can(.manageProjectLifecycle,projectID:$0) } ?? false
    }
    private var canDuplicateProject:Bool {
        projectID.map { model.can(.duplicateProject,projectID:$0) } ?? false
    }
    private var canManageStages:Bool {
        projectID.map { model.can(.manageProjectStages,projectID:$0) } ?? false
    }
    private var settingsDenialReason:String? {
        projectID.flatMap { model.authorizationReason(for:.editProjectSettings,projectID:$0) }
    }
    private var taskEditDenialReason:String? {
        projectID.flatMap { model.authorizationReason(for:.editProjectTasks,projectID:$0) }
    }
    private var stageDenialReason:String? {
        projectID.flatMap { model.authorizationReason(for:.manageProjectStages,projectID:$0) }
    }
    private var projectActionsDenialReason:String? {
        guard !canEditSettings,!canEditTasks,!canManageLifecycle,!canDuplicateProject else { return nil }
        return settingsDenialReason ?? taskEditDenialReason
    }
    private var dashboard:ProjectDashboardState { ProjectDashboardState(project:project,tasks:model.tasks,today:today) }
    private var filteredPlanTasks:[PlannerTask] {
        let scoped:[PlannerTask]
        switch selectedScope {
        case .all:scoped = dashboard.plannedTasks
        case .active:scoped = dashboard.activeTasks
        case .completed:scoped = dashboard.completedTasks
        case .withoutDeadline:scoped = dashboard.withoutDeadlineTasks
        case .invalidDeadline:scoped = dashboard.invalidDeadlineTasks
        }
        guard hasAdvancedPlanningFilters else { return scoped }
        return scoped.filter { root in
            matchesPlanningFilters(root) || model.subtasks(of:root).contains(where:matchesPlanningFilters)
        }
    }
    private var filteredTimelineTasks:[PlannerTask] {
        filteredPlanTasks.flatMap { root in [root] + model.subtasks(of:root) }
    }
    private var calendarProjectTasks:[PlannerTask] {
        projectTimelineEligibleTasks(model.projectPlanning(named:project)?.tasks ?? filteredTimelineTasks)
    }
    private var actionableProjectTasks:[PlannerTask] {
        ProjectDashboardState.ordered(model.activeTasks.filter { $0.project == project })
    }
    private var actionableAttentionTasks:[PlannerTask] {
        actionableProjectTasks.filter { task in
            let bucket = projectDeadlineBucket(task,today:today)
            return model.blockedState(for:task).isBlocked ||
                bucket == .invalidDeadline || bucket == .past || bucket == .today ||
                (task.priority == 1 && task.due_date.isEmpty)
        }
    }
    private var readyProjectTasks:[PlannerTask] {
        actionableProjectTasks.filter { model.dayPlanExclusionReason(for:$0,day:today) == nil }
    }
    private var nextTaskEmptyText:String {
        guard !actionableProjectTasks.isEmpty else {
            return "Задач в работе нет. При необходимости добавь следующий шаг."
        }
        if let reason = actionableProjectTasks.compactMap({
            model.dayPlanExclusionReason(for:$0,day:today)
        }).first {
            return "Сейчас нет задач, доступных для плана дня. \(reason)"
        }
        return "Сейчас нет задач, доступных для плана дня."
    }
    private var activeDeadlineTasks:[PlannerTask] {
        ProjectDashboardState.ordered(
            dashboard.activeTasks + dashboard.activeTasks.flatMap { model.subtasks(of:$0).filter { $0.status == "todo" } }
        )
    }
    private var hasDatedPlanTasks:Bool {
        calendarProjectTasks.contains { task in
            canonicalProjectDate(task.due_date) != nil ||
                canonicalProjectDate(model.planning(for:task)?.start_date ?? "") != nil
        } || model.stages(in:project).contains {
            canonicalProjectDate($0.planned_start_date) != nil ||
                canonicalProjectDate($0.planned_end_date) != nil
        }
    }

    var body:some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:layout.pageSectionSpacing) {
                        projectHeader
                        if let projectID = projectRecord?.id,
                           model.isAuthorizationReadOnly(projectID:projectID) {
                            projectReadOnlyNotice(projectID:projectID)
                        }
                        projectTabBar
                        switch selectedTab {
                        case .overview:
                            overviewContent(availableWidth:geometry.size.width)
                        case .plan:
                            planContent(availableWidth:geometry.size.width)
                        case .discussions:
                            if let projectID {
                                ProjectDiscussionsView(
                                    project:project,projectID:projectID,
                                    availableWidth:geometry.size.width,
                                    openProjectTeam:{ memberID in
                                        teamFocusMemberID = memberID
                                        if let projectRecord { teamProject = projectRecord }
                                    },
                                    scrollToComment:{ commentID in
                                        withAnimation(.easeInOut(duration:0.24)) {
                                            proxy.scrollTo(commentID.storageValue,anchor:.center)
                                        }
                                    }
                                )
                            }
                        case .notes:
                            ProjectNotesView(project:project,availableWidth:geometry.size.width)
                        case .materials:
                            ProjectMaterialsView(
                                project:project,availableWidth:geometry.size.width,
                                revealMaterial:{ materialID in
                                    Task { @MainActor in
                                        await Task.yield()
                                        withAnimation(.easeInOut(duration:0.2)) {
                                            proxy.scrollTo(projectMaterialScrollAnchor(materialID),anchor:.center)
                                        }
                                    }
                                }
                            )
                        case .activity:
                            if let projectID {
                                ProjectActivityLogCard(
                                    projectID:projectID,taskID:nil,showsFilters:true,pageSize:40,
                                    openEntry:openActivityEntry
                                )
                            }
                        }
                    }
                    .plannerPageLayout(layout)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:.NSCalendarDayChanged)) { _ in
            today = PlannerClock.day()
        }
        .onChange(of:scenePhase) { phase in
            if phase == .active { today = PlannerClock.day() }
        }
        .onAppear(perform:applyPendingContentRoute)
        .onChange(of:model.pendingProjectContentRoute) { _ in applyPendingContentRoute() }
        .sheet(item:$planningTask) { task in
            ProjectTaskPlanningSheet(taskID:task.id,project:project)
                .environmentObject(model)
        }
        .sheet(item:$stageEditor) { item in
            ProjectStageEditorSheet(project:project,item:item)
                .environmentObject(model)
        }
        .sheet(item:$projectEditor) { item in
            ProjectEditorSheet(item:item).environmentObject(model)
        }
        .sheet(item:$teamProject) { record in
            ProjectTeamSheet(
                projectID:record.id,projectName:record.name,
                focusMemberID:teamFocusMemberID
            )
                .environmentObject(model)
        }
        .confirmationDialog(
            "Удалить этап?",
            isPresented:Binding(
                get:{ stageToDelete != nil },
                set:{ if !$0 { stageToDelete = nil } }
            ),
            titleVisibility:.visible
        ) {
            Button("Удалить этап",role:.destructive) {
                guard let stage = stageToDelete else { return }
                stageToDelete = nil
                model.deleteProjectStage(stage)
            }
            .disabled(!canManageStages)
            Button("Отмена",role:.cancel) { stageToDelete = nil }
        } message: {
            if let stage = stageToDelete {
                let count = tasksAssigned(to:stage).count
                Text(count == 0
                     ? "В этом этапе нет задач. Удаление изменит только структуру проекта."
                     : "В этапе \(count) \(taskWord(count)). После удаления они останутся в проекте и перейдут в раздел «Без этапа». Сроки и зависимости сохранятся.")
            }
        }
        .confirmationDialog(
            "Переместить проект в архив?",
            isPresented:$confirmProjectArchiving,
            titleVisibility:.visible
        ) {
            Button("Переместить в архив",role:.destructive) { updateProjectArchiveState(true) }
                .disabled(!canManageLifecycle)
            Button("Отмена",role:.cancel) {}
        } message: {
            Text("Проект исчезнет из рабочих списков и планирования. Задачи, этапы, заметки, материалы и их статусы сохранятся; проект можно восстановить в любой момент.")
        }
        .confirmationDialog(
            "Создать независимую копию проекта?",
            isPresented:$confirmProjectDuplication,
            titleVisibility:.visible
        ) {
            Button("Создать копию") { duplicateProject() }
                .disabled(!canDuplicateProject)
            Button("Отмена",role:.cancel) {}
        } message: {
            Text("Этапы, задачи, зависимости, заметки и связи с материалами будут перенесены в новый активный проект. Исходный проект и файлы останутся без изменений.")
        }
    }

    private var projectHeader:some View {
        ViewThatFits(in:.horizontal) {
            HStack(alignment:.center,spacing:layout.scaled(24)) {
                headerIdentity
                    .frame(minWidth:layout.scaled(520),maxWidth:.infinity,alignment:.leading)
                headerStageSummary.frame(width:layout.scaled(300))
            }
            VStack(alignment:.leading,spacing:layout.pageSectionSpacing) {
                headerIdentity
                headerStageSummary
            }
        }
    }

    private var headerIdentity:some View {
        let identityTileSize:CGFloat = 58
        return HStack(alignment:.center,spacing:layout.scaled(15)) {
            Button { model.showProjects() } label: {
                Image(systemName:"chevron.left").plannerFont(size:18,weight:.semibold)
                    .frame(width:layout.scaled(identityTileSize),height:layout.scaled(identityTileSize))
                    .background(Color.primary.opacity(0.04),
                                in:RoundedRectangle(cornerRadius:layout.scaled(identityTileSize*0.30),style:.continuous))
            }.buttonStyle(.plain).accessibilityLabel("Назад к проектам").help("Назад к проектам")
            IconTile(symbol:"folder.fill",tint:projectAccent,size:identityTileSize)
            VStack(alignment:.leading,spacing:layout.scaled(9)) {
                projectTitle
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(8)) {
                        headerBadges
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(7)) {
                        headerBadges
                    }
                }
            }
            Spacer(minLength:layout.scaled(24))
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(8)) {
                    configureProjectButton
                    newTaskButton
                }
                projectActionsMenu
            }
        }
    }

    private var projectTitle:some View {
        Text(project).plannerFont(size:30,weight:.semibold).tracking(-layout.scaled(0.8)).lineLimit(2)
            .accessibilityAddTraits(.isHeader)
    }

    private func projectReadOnlyNotice(projectID:Int64) -> some View {
        let reason = model.authorizationReason(for:.editProjectContent,projectID:projectID) ??
            "Проект открыт только для чтения."
        return HStack(alignment:.top,spacing:layout.scaled(10)) {
            Image(systemName:"lock.fill").foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:layout.scaled(3)) {
                Text("Режим просмотра").plannerFont(size:11,weight:.semibold)
                Text(reason).plannerFont(size:9).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:0)
        }
        .padding(layout.scaled(12)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(11)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(11)).strokeBorder(Color.orange.opacity(0.14)))
        .accessibilityElement(children:.combine)
        .accessibilityIdentifier("planner.project.readOnlyNotice")
    }

    private var newTaskButton:some View {
        Button { model.newTask(project:project) } label: { Label("Новая задача",systemImage:"plus") }
            .buttonStyle(PlannerPrimaryStyle()).fixedSize()
            .disabled(
                !model.dataReady || model.isSavingProject || projectRecord?.isArchived == true ||
                    !canEditTasks
            )
            .help(taskEditDenialReason ?? "Создать задачу в проекте")
            .accessibilityHint(taskEditDenialReason ?? "Открывает редактор новой задачи")
    }

    private var configureProjectButton:some View {
        Button(action:openProjectEditor) {
            Label("Настроить",systemImage:"slider.horizontal.3")
        }
        .buttonStyle(PlannerSecondaryStyle()).fixedSize()
        .disabled(
            !model.dataReady || model.isSavingProject || projectRecord?.isArchived == true ||
                !canEditSettings
        )
        .help(settingsDenialReason ?? "Настроить проект")
        .accessibilityHint(settingsDenialReason ?? "Открывает паспорт и настройки проекта")
    }

    private var projectActionsMenu:some View {
        Menu {
            if projectRecord?.isArchived == true {
                Button { confirmProjectDuplication = true } label: {
                    Label("Создать копию…",systemImage:"doc.on.doc")
                }
                .disabled(!canDuplicateProject)
                Divider()
                Button { updateProjectArchiveState(false) } label: {
                    Label("Восстановить из архива",systemImage:"arrow.uturn.backward.circle")
                }
                .disabled(!canManageLifecycle)
            } else {
                Button(action:openProjectEditor) {
                    Label("Настроить проект",systemImage:"slider.horizontal.3")
                }
                .disabled(!canEditSettings)
                Button { model.newTask(project:project) } label: {
                    Label("Новая задача",systemImage:"plus")
                }
                .disabled(!canEditTasks)
                Button { confirmProjectDuplication = true } label: {
                    Label("Создать копию…",systemImage:"doc.on.doc")
                }
                .disabled(!canDuplicateProject)
                Divider()
                Button(role:.destructive) { confirmProjectArchiving = true } label: {
                    Label("Переместить в архив",systemImage:"archivebox")
                }
                .disabled(!canManageLifecycle)
            }
        } label: {
            Label("Действия",systemImage:"ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .buttonStyle(PlannerSecondaryStyle()).fixedSize()
        .disabled(!model.dataReady || model.isSavingProject || model.isPlanningPending(project:project))
        .help(projectActionsDenialReason ?? "Действия с проектом")
        .accessibilityHint(projectActionsDenialReason ?? "Открывает доступные действия с проектом")
    }

    private func updateProjectArchiveState(_ archived:Bool) {
        guard let record = projectRecord else { return }
        Task {
            do { _ = try await model.setProjectArchived(record,isArchived:archived) }
            catch is CancellationError { return }
            catch { model.alert = AppAlert(message:error.localizedDescription) }
        }
    }

    private func duplicateProject() {
        guard let record = projectRecord else { return }
        Task {
            do { _ = try await model.duplicateProject(record) }
            catch is CancellationError { return }
            catch { model.alert = AppAlert(message:error.localizedDescription) }
        }
    }

    private func openProjectEditor() {
        guard let record = model.projectRecord(named:project) else {
            model.alert = AppAlert(message:"Проект больше не найден. Обнови экран и повтори действие.")
            return
        }
        if let reason = model.authorizationReason(for:.editProjectSettings,projectID:record.id) {
            model.alert = AppAlert(message:reason)
            return
        }
        projectEditor = ProjectEditorItem(project:record)
    }

    @ViewBuilder private var headerBadges:some View {
        if projectRecord?.isArchived == true {
            MetadataBadge(text:"В архиве",color:.gray).fixedSize()
        } else {
            MetadataBadge(text:projectStatusText,color:projectStatusColor).fixedSize()
            MetadataBadge(text:nearestDeadlineText,color:nearestDeadlineColor).fixedSize()
        }
        if let projectID = projectRecord?.id {
            MetadataBadge(
                text:model.authorizationRoleTitle(in:projectID),
                color:model.isAuthorizationReadOnly(projectID:projectID) ? .orange : PlannerTheme.blue
            )
            .fixedSize()
        }
    }

    private var headerStageSummary:some View {
        let state = projectHeaderStageState
        return HStack(spacing:layout.scaled(11)) {
            IconTile(symbol:headerStageSymbol(state.kind),tint:headerStageTint(state),size:38)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(headerStageLabel(state.kind))
                    .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
                Text(state.title).plannerFont(size:14,weight:.semibold).lineLimit(1)
                Text(state.detail).plannerFont(size:10).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .accessibilityElement(children:.combine)
    }

    private var projectHeaderStageState:ProjectHeaderStageState {
        let stages = model.stages(in:project)
        let tasks = projectTimelineEligibleTasks(
            model.projectPlanning(named:project)?.tasks ?? model.tasks.filter { $0.project == project }
        )
        let stageIDs = Set(stages.map(\.id))

        let activeStages = stages.enumerated().filter { entry in
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == entry.element.id }
            return effectiveProjectStageState(entry.element,tasks:stageTasks,model:model) == .active
        }
        if let (index,stage) = activeStages.first {
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == stage.id }
            var detail = headerStageDateText(stage,tasks:stageTasks)
            let parallelCount = activeStages.count-1
            if parallelCount > 0 {
                let stageWord = taskCountForm(
                    parallelCount,one:"этап",few:"этапа",many:"этапов"
                )
                detail += " · ещё \(parallelCount) \(stageWord) в работе"
            }
            return ProjectHeaderStageState(
                kind:.active,
                title:"\(index+1). \(stage.name)",
                detail:detail,
                stageID:stage.id
            )
        }
        if let (index,stage) = stages.enumerated().first(where:{ $0.element.state == .paused }) {
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == stage.id }
            return ProjectHeaderStageState(
                kind:.paused,
                title:"\(index+1). \(stage.name)",
                detail:headerStageDateText(stage,tasks:stageTasks),
                stageID:stage.id
            )
        }

        let unassignedActive = tasks.filter { task in
            guard task.status == "todo" else { return false }
            guard let stageID = model.effectiveStageID(for:task) else { return true }
            return !stageIDs.contains(stageID)
        }
        if !unassignedActive.isEmpty {
            return ProjectHeaderStageState(
                kind:.unassigned,
                title:"Задачи без этапа",
                detail:"Распредели их по этапам в плане",
                stageID:nil
            )
        }

        if let (index,stage) = stages.enumerated().first(where:{ entry in
            guard entry.element.state == .completed || entry.element.state == .skipped else { return false }
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == entry.element.id }
            return projectExecutionLeafTasks(stageTasks).contains(where:{ $0.status == "todo" })
        }) {
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == stage.id }
            let unfinished = projectExecutionLeafTasks(stageTasks).filter { $0.status == "todo" }.count
            return ProjectHeaderStageState(
                kind:.attention,
                title:"\(index+1). \(stage.name)",
                detail:"Этап закрыт, но осталось \(unfinished) \(taskWord(unfinished))",
                stageID:stage.id
            )
        }

        if let index = stages.firstIndex(where:{ stage in
            stage.state != .completed && stage.state != .skipped &&
                (stage.state == .planned || !tasks.contains(where:{ model.effectiveStageID(for:$0) == stage.id }))
        }) {
            let stage = stages[index]
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == stage.id }
            return ProjectHeaderStageState(
                kind:.empty,
                title:"\(index+1). \(stage.name)",
                detail:headerStageDateText(stage,tasks:stageTasks),
                stageID:stage.id
            )
        }

        let unfinishedStagedTasks = projectExecutionLeafTasks(tasks).filter { task in
            task.status == "todo" && model.effectiveStageID(for:task).map(stageIDs.contains) == true
        }
        if unfinishedStagedTasks.isEmpty,
           let (index,stage) = stages.enumerated().reversed().first(where:{ entry in
               tasks.contains(where:{ model.effectiveStageID(for:$0) == entry.element.id })
           }) {
            return ProjectHeaderStageState(
                kind:.completed,
                title:"\(index+1). \(stage.name)",
                detail:"Все этапы завершены",
                stageID:stage.id
            )
        }

        return ProjectHeaderStageState(
            kind:.missing,
            title:"Этапы не добавлены",
            detail:"Создай структуру в плане проекта",
            stageID:nil
        )
    }

    private func headerStageDateText(_ stage:ProjectStage,tasks:[PlannerTask]) -> String {
        var parts:[String] = []
        if !stage.planned_start_date.isEmpty || !stage.planned_end_date.isEmpty {
            parts.append("План: \(stagePlannedPeriodText(stage))")
        }
        let dates = tasks.flatMap { task in
            [model.planning(for:task)?.start_date ?? "",task.due_date].compactMap(canonicalProjectDate)
        }
        guard let start = dates.min(),let end = dates.max() else {
            let owner = headerStageOwnerText(stage)
            if !owner.isEmpty { parts.append(owner) }
            return parts.isEmpty ? "Срок этапа пока не задан" : parts.joined(separator:" · ")
        }
        if Calendar.current.isDate(start,inSameDayAs:end) {
            parts.append("задачи до \(PlannerTheme.dateLabel(end,format:"d MMM"))")
        } else {
            parts.append("задачи \(PlannerTheme.dateLabel(start,format:"d MMM")) – \(PlannerTheme.dateLabel(end,format:"d MMM"))")
        }
        let owner = headerStageOwnerText(stage)
        if !owner.isEmpty { parts.append(owner) }
        return parts.joined(separator:" · ")
    }

    private func headerStageOwnerText(_ stage:ProjectStage) -> String {
        if let member = model.stageTeamOwner(stageID:stage.id) {
            return member.isActive ? member.displayName : "\(member.displayName) (деактивирован)"
        }
        let historical = model.inactiveHistoricalTeamMembers(
            targetKind:.stage,targetID:stage.id,responsibilities:[.stageOwner]
        )
        if !historical.isEmpty {
            return "Ранее: \(historical.map { "\($0.displayName) (деактивирован)" }.joined(separator:", "))"
        }
        if model.hasTeamAssignmentHistory(
            targetKind:.stage,targetID:stage.id,responsibilities:[.stageOwner]
        ) { return "" }
        return stage.owner.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    private func headerStageLabel(_ kind:ProjectHeaderStageKind) -> String {
        switch kind {
        case .active:return "Текущий этап"
        case .paused:return "Этап на паузе"
        case .attention:return "Требует внимания"
        case .completed:return "Последний этап"
        case .unassigned:return "Структура проекта"
        case .empty:return "Следующий этап"
        case .missing:return "Структура проекта"
        }
    }

    private func headerStageSymbol(_ kind:ProjectHeaderStageKind) -> String {
        switch kind {
        case .active:return "flag.fill"
        case .paused:return "pause.circle.fill"
        case .attention:return "exclamationmark.triangle.fill"
        case .completed:return "checkmark.circle.fill"
        case .unassigned:return "tray.fill"
        case .empty,.missing:return "square.stack.3d.up"
        }
    }

    private func headerStageTint(_ state:ProjectHeaderStageState) -> Color {
        switch state.kind {
        case .active,.empty:
            if let stageID = state.stageID,
               let stage = model.stages(in:project).first(where:{ $0.id == stageID }) {
                return projectStageTint(stage)
            }
            return projectAccent
        case .paused,.attention:return .orange
        case .completed:return .green
        case .unassigned:return .orange
        case .missing:return projectAccent
        }
    }

    private var projectTabBar:some View {
        VStack(spacing:0) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:layout.scaled(26)) {
                    ForEach(ProjectDetailTab.allCases) { tab in
                        Button {
                            withAnimation(.easeOut(duration:0.16)) { selectedTab = tab }
                        } label: {
                            HStack(spacing:layout.scaled(6)) {
                                Label(tab.rawValue,systemImage:tab.symbol)
                                if tab == .discussions,isProjectDiscussionWatched {
                                    Image(systemName:"bell.fill")
                                        .plannerFont(size:8,weight:.semibold)
                                        .foregroundStyle(PlannerTheme.blue)
                                        .accessibilityHidden(true)
                                }
                                if let count = tabBadgeCount(tab),count > 0 {
                                    Text("\(count)")
                                        .plannerFont(size:9,weight:.semibold)
                                        .padding(.horizontal,layout.scaled(6)).padding(.vertical,layout.scaled(2))
                                        .background(PlannerTheme.blue.opacity(0.1),in:Capsule())
                                }
                            }
                                .plannerFont(size:12,weight:selectedTab == tab ? .semibold : .regular)
                                .foregroundStyle(selectedTab == tab ? PlannerTheme.blue : Color.secondary)
                                .padding(.horizontal,layout.scaled(4)).padding(.vertical,layout.scaled(13))
                                .overlay(alignment:.bottom) {
                                    if selectedTab == tab {
                                        Capsule().fill(PlannerTheme.blue).frame(height:layout.scaled(2))
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tabAccessibilityLabel(tab))
                        .accessibilityValue(selectedTab == tab ? "Выбрано" : "")
                        .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                        .accessibilityIdentifier("planner.project.tab.\(tab.accessibilityID)")
                    }
                }.padding(.horizontal,layout.scaled(4))
            }
            Divider()
        }
    }

    private func tabAccessibilityLabel(_ tab:ProjectDetailTab) -> String {
        guard let count = tabBadgeCount(tab) else { return tab.rawValue }
        switch tab {
        case .notes:
            return "Заметки, \(count) \(taskCountForm(count,one:"заметка",few:"заметки",many:"заметок"))"
        case .materials:
            return "Материалы, \(count) \(taskCountForm(count,one:"файл",few:"файла",many:"файлов"))"
        case .discussions:
            let watching = isProjectDiscussionWatched ? ", наблюдение включено" : ""
            return "Обсуждения, непрочитанных \(count)\(watching)"
        case .overview,.plan,.activity:return tab.rawValue
        }
    }

    private func tabBadgeCount(_ tab:ProjectDetailTab) -> Int? {
        switch tab {
        case .notes:return model.notes(in:project).count(where:{ $0.status != .archived })
        case .materials:return model.materials(in:project).count
        case .discussions:
            guard let projectID else { return nil }
            return model.projectDiscussionUnreadCount(projectID:projectID)
        case .overview,.plan,.activity:return nil
        }
    }

    private var isProjectDiscussionWatched:Bool {
        guard let projectID else { return false }
        return model.projectDiscussionState(projectID:projectID)?.isWatching == true
    }

    private var overviewState:ProjectOverviewState {
        model.projectOverviewState(named:project,today:today)
    }

    @ViewBuilder private func overviewContent(availableWidth:CGFloat) -> some View {
        let state = overviewState
        let contentWidth = max(
            0,
            min(availableWidth,layout.pageContentMaximum)-layout.pageHorizontalInset*2
        )
        let gap = layout.scaled(16)
        let metricColumnCount = contentWidth >= layout.scaled(960) ? 4 :
            (contentWidth >= layout.scaled(520) ? 2 : 1)
        let metricColumns = Array(
            repeating:GridItem(.flexible(minimum:0),spacing:gap),
            count:metricColumnCount
        )

        VStack(alignment:.leading,spacing:gap) {
            LazyVGrid(columns:metricColumns,spacing:gap) {
                overviewMetricCards(state)
            }

            if contentWidth >= layout.scaled(1_080) {
                overviewWideLayout(state:state,contentWidth:contentWidth,gap:gap)
            } else if contentWidth >= layout.scaled(680) {
                overviewMediumLayout(state:state,contentWidth:contentWidth,gap:gap)
            } else {
                overviewCompactLayout(state:state,gap:gap)
            }
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Обзор проекта \(project)")
    }

    @ViewBuilder private func overviewMetricCards(_ state:ProjectOverviewState) -> some View {
        let teamMembers = state.project.map { model.teamMembers(in:$0.id) } ?? []
        let teamOwner = state.project.flatMap { model.projectTeamOwner(projectID:$0.id) }
        ProjectOverviewMetricCard(
            symbol:"checklist",tint:projectAccent,title:"Все задачи",
            value:"\(state.summary.plannedCount)",
            caption:"\(state.summary.activeCount) в работе",
            accessibilityHint:"Открыть план и задачи"
        ) { showProjectPlan() }
        ProjectOverviewMetricCard(
            symbol:"folder.fill",tint:.purple,title:"Материалы",
            value:"\(state.materials.count)",
            caption:taskCountForm(state.materials.count,one:"файл в проекте",few:"файла в проекте",many:"файлов в проекте"),
            accessibilityHint:"Открыть материалы проекта"
        ) { selectProjectTab(.materials) }
        ProjectOverviewMetricCard(
            symbol:"note.text",tint:.teal,title:"Заметки",
            value:"\(state.notes.count)",
            caption:taskCountForm(state.notes.count,one:"заметка вне архива",few:"заметки вне архива",many:"заметок вне архива"),
            accessibilityHint:"Открыть заметки проекта"
        ) { selectProjectTab(.notes) }
        ProjectOverviewMetricCard(
            symbol:"person.2.fill",tint:projectAccent,title:"Команда проекта",
            value:"\(teamMembers.count)",
            caption:teamOwner.map { "Владелец: \($0.displayName)" } ??
                (teamMembers.isEmpty ? "Добавь участников" : "Роли и назначения"),
            accessibilityHint:"Открыть команду проекта"
        ) {
            teamFocusMemberID = nil
            teamProject = state.project
        }
        .accessibilityIdentifier("planner.project.team.card")
    }

    private func overviewWideLayout(
        state:ProjectOverviewState,contentWidth:CGFloat,gap:CGFloat
    ) -> some View {
        let railWidth = min(layout.scaled(300),340)
        let workingWidth = max(0,contentWidth-railWidth-gap*2)
        let primaryWidth = workingWidth*0.56
        let secondaryWidth = max(0,workingWidth-primaryWidth)
        return HStack(alignment:.top,spacing:gap) {
            VStack(spacing:gap) {
                projectPassport
                projectOverviewStatusCard(state)
                projectActivitySummary(state)
            }
            .frame(width:primaryWidth)
            .accessibilitySortPriority(3)

            VStack(spacing:gap) {
                ProjectOverviewNextStepsCard(
                    project:project,tasks:state.nextSteps,today:today,
                    showAll:{ showProjectPlan() },
                    createTask:{ model.newTask(project:project) }
                )
                ProjectOverviewNotesCard(
                    notes:Array(state.recentNotes.prefix(3)),
                    showAll:{ selectProjectTab(.notes) }
                )
                ProjectOverviewWorkloadCard(
                    items:state.workloads,
                    showAll:{ showProjectPlan() },
                    openWorkload:showProjectWorkload
                )
            }
            .frame(width:secondaryWidth)
            .accessibilitySortPriority(2)

            overviewRail(state)
                .frame(width:railWidth)
                .accessibilitySortPriority(1)
        }
    }

    private func overviewMediumLayout(
        state:ProjectOverviewState,contentWidth:CGFloat,gap:CGFloat
    ) -> some View {
        let leftWidth = max(0,(contentWidth-gap)*0.58)
        let rightWidth = max(0,contentWidth-gap-leftWidth)
        return HStack(alignment:.top,spacing:gap) {
            VStack(spacing:gap) {
                projectPassport
                projectOverviewStatusCard(state)
                projectActivitySummary(state)
                ProjectOverviewNotesCard(
                    notes:Array(state.recentNotes.prefix(3)),
                    showAll:{ selectProjectTab(.notes) }
                )
            }.frame(width:leftWidth)
            VStack(spacing:gap) {
                ProjectOverviewNextStepsCard(
                    project:project,tasks:state.nextSteps,today:today,
                    showAll:{ showProjectPlan() },
                    createTask:{ model.newTask(project:project) }
                )
                ProjectOverviewWorkloadCard(
                    items:state.workloads,
                    showAll:{ showProjectPlan() },
                    openWorkload:showProjectWorkload
                )
                overviewRail(state)
            }.frame(width:rightWidth)
        }
    }

    private func overviewCompactLayout(state:ProjectOverviewState,gap:CGFloat) -> some View {
        VStack(spacing:gap) {
            projectPassport
            projectOverviewStatusCard(state)
            ProjectOverviewNextStepsCard(
                project:project,tasks:state.nextSteps,today:today,
                showAll:{ showProjectPlan() },
                createTask:{ model.newTask(project:project) }
            )
            ProjectProgressDashboardCard(summary:state.summary,project:project)
            ProjectNextTaskCard(
                task:state.readyTasks.first,today:today,emptyText:nextTaskEmptyText
            )
            projectActivitySummary(state)
            ProjectOverviewNotesCard(
                notes:Array(state.recentNotes.prefix(3)),showAll:{ selectProjectTab(.notes) }
            )
            ProjectOverviewWorkloadCard(
                items:state.workloads,
                showAll:{ showProjectPlan() },
                openWorkload:showProjectWorkload
            )
            ProjectOverviewMaterialsCard(
                materials:Array(state.recentMaterials.prefix(3)),
                showAll:{ selectProjectTab(.materials) }
            )
            if state.summary.archivedCount > 0 { archiveButton(state.summary.archivedCount) }
        }
    }

    private func overviewRail(_ state:ProjectOverviewState) -> some View {
        VStack(spacing:layout.scaled(16)) {
            ProjectProgressDashboardCard(summary:state.summary,project:project)
            ProjectNextTaskCard(
                task:state.readyTasks.first,today:today,emptyText:nextTaskEmptyText
            )
            ProjectOverviewMaterialsCard(
                materials:Array(state.recentMaterials.prefix(3)),
                showAll:{ selectProjectTab(.materials) }
            )
            if state.summary.archivedCount > 0 { archiveButton(state.summary.archivedCount) }
        }
    }

    @ViewBuilder private func projectActivitySummary(_ state:ProjectOverviewState) -> some View {
        if let projectID = state.project?.id {
            ProjectActivityLogCard(
                projectID:projectID,taskID:nil,showsFilters:false,pageSize:4,
                showAll:{ selectProjectTab(.activity) },openEntry:openActivityEntry
            )
        }
    }

    private func projectOverviewStatusCard(_ state:ProjectOverviewState) -> some View {
        let stageItems = overviewStageItems(state)
        return PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"square.stack.3d.up.fill",tint:projectAccent,size:32)
                    Text("Состояние и этапы").plannerFont(size:15,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength:layout.scaled(8))
                    Button("Открыть план") { showProjectPlan() }
                        .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                        .foregroundStyle(projectAccent)
                }

                VStack(alignment:.leading,spacing:layout.scaled(8)) {
                    ProjectOverviewFactRow(
                        symbol:projectStateSymbol(state.project?.state ?? .planned),
                        tint:projectStateTint(state.project?.state ?? .planned),
                        text:projectStateExplanation(state.project?.state ?? .planned)
                    )
                    ProjectOverviewFactRow(
                        symbol:actionableAttentionTasks.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill",
                        tint:actionableAttentionTasks.isEmpty ? .green : .orange,
                        text:attentionOverviewText
                    )
                }

                Divider()
                overviewStageSummary(state)

                if stageItems.isEmpty {
                    HStack(spacing:layout.scaled(10)) {
                        Image(systemName:"square.stack.3d.up.slash")
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                        Text("Этапы пока не настроены.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                        Spacer()
                        Button("Открыть план") { showProjectPlan() }
                            .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                            .foregroundStyle(projectAccent)
                    }
                    .padding(layout.scaled(11))
                    .background(Color.primary.opacity(0.03),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
                } else {
                    ProjectOverviewStageTrack(items:stageItems) { stageID in
                        showProjectPlan(stageID:stageID)
                    }
                }
            }
        }
    }

    @ViewBuilder private func overviewStageSummary(_ state:ProjectOverviewState) -> some View {
        let header = projectHeaderStageState
        let label = headerStageLabel(header.kind)
        let tint = headerStageTint(header)
        let planText = state.project.flatMap { record -> String? in
            guard !record.planned_start_date.isEmpty || !record.planned_end_date.isEmpty else {
                return nil
            }
            return "План: \(projectPlannedPeriodText(record))"
        }
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(8)) {
                Text(label).plannerFont(size:9).foregroundStyle(.secondary)
                MetadataBadge(text:header.title,color:tint)
                Spacer(minLength:layout.scaled(8))
                if let planText {
                    Text(planText).plannerFont(size:9,weight:.medium).foregroundStyle(projectAccent)
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                }
            }
            VStack(alignment:.leading,spacing:layout.scaled(7)) {
                Text(label).plannerFont(size:9).foregroundStyle(.secondary)
                Text(header.title)
                    .plannerFont(size:9,weight:.semibold).foregroundStyle(tint)
                    .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                    .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(4))
                    .background(tint.opacity(0.1),in:RoundedRectangle(cornerRadius:layout.scaled(7)))
                if let planText {
                    Text(planText).plannerFont(size:9,weight:.medium).foregroundStyle(projectAccent)
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                }
            }
            .frame(maxWidth:.infinity,alignment:.leading)
        }
        .help([label,header.title,planText].compactMap { $0 }.joined(separator:" · "))
    }

    private func overviewStageItems(_ state:ProjectOverviewState) -> [ProjectOverviewStageItem] {
        let tasks = projectTimelineEligibleTasks(
            model.projectPlanning(named:project)?.tasks ?? model.tasks.filter { $0.project == project }
        )
        return state.stages.map { stage in
            let stageTasks = tasks.filter { model.effectiveStageID(for:$0) == stage.id }
            return ProjectOverviewStageItem(
                stage:stage,
                effectiveState:effectiveProjectStageState(stage,tasks:stageTasks,model:model),
                tint:projectStageTint(stage),
                period:stagePlannedPeriodText(stage)
            )
        }
    }

    private var attentionOverviewText:String {
        let count = actionableAttentionTasks.count
        guard count > 0 else { return "Нет заблокированных, просроченных или срочных задач без даты." }
        return "\(count) \(taskCountForm(count,one:"задача требует",few:"задачи требуют",many:"задач требуют")) внимания."
    }

    private func overviewResponsibleCaption(_ names:[String]) -> String {
        guard let first = names.first else { return "пока не указаны" }
        guard names.count > 1 else { return first }
        guard names.count > 2 else { return "\(first), \(names[1])" }
        return "\(first) и ещё \(names.count-1)"
    }

    private func selectProjectTab(_ tab:ProjectDetailTab) {
        withAnimation(.easeOut(duration:0.16)) { selectedTab = tab }
    }

    private func applyPendingContentRoute() {
        guard let route = model.pendingProjectContentRoute,route.projectName == project else { return }
        switch route.destination {
        case .overview:
            selectProjectTab(.overview)
            model.pendingProjectContentRoute = nil
        case .plan:
            showProjectPlan(stageID:route.entityID)
            model.pendingProjectContentRoute = nil
        case .discussions:
            selectProjectTab(.discussions)
        case .notes:selectProjectTab(.notes)
        case .materials:selectProjectTab(.materials)
        }
    }

    /// Overview links describe a fresh destination, so stale filters from a
    /// previous visit must not make "Все задачи" or an opened stage look empty.
    private func showProjectPlan(stageID:Int64? = nil) {
        selectedScope = .all
        resetPlanningFilters()
        stageFilterID = stageID
        selectProjectTab(.plan)
    }

    private func showProjectWorkload(_ workload:ProjectOverviewWorkload) {
        selectedScope = .active
        resetPlanningFilters()
        if let memberID = workload.memberID {
            assigneeFilter = .member(memberID)
        } else if let assignee = workload.assignee {
            assigneeFilter = .legacy(assignee)
        } else {
            assigneeFilter = .unassigned
        }
        selectProjectTab(.plan)
    }

    private func openOverviewChange(_ change:ProjectOverviewChange) {
        switch change.kind {
        case .task:
            if let task = model.task(id:change.sourceID) { model.showTaskDetails(task) }
        case .note:
            selectProjectTab(.notes)
        case .material:
            selectProjectTab(.materials)
        case .stage:
            showProjectPlan(stageID:change.sourceID)
        case .project:
            openProjectEditor()
        }
    }

    private func openActivityEntry(_ entry:ActivityLogEntry) {
        switch entry.entityKind {
        case .task:
            guard let value = entry.entityID,let taskID = Int64(value),
                  let task = model.task(id:taskID) else { return }
            model.showTaskDetails(task)
        case .stage,.sprint,.release:
            let stageID = entry.entityID.flatMap(Int64.init)
            showProjectPlan(stageID:stageID)
        case .taskDependency:
            guard let value = entry.entityID,
                  let taskID = value.split(separator:":").compactMap({ Int64($0) }).first,
                  let task = model.task(id:taskID) else { return }
            model.showTaskDetails(task)
        case .comment:
            let commentID = entry.entityID.flatMap(TeamEntityID.init(storageValue:))
            model.pendingProjectContentRoute = ProjectContentRoute(
                projectName:project,destination:.discussions,commentID:commentID
            )
        case .note,.noteCollection:
            selectProjectTab(.notes)
        case .material,.materialCollection:
            selectProjectTab(.materials)
        case .workspace,.project,.teamMember,.projectMember,.stageCollection,
             .dayPlan,.message,.draft:
            break
        }
    }

    private var minimumPlanCardWidth:CGFloat { max(720,layout.scaled(820)) }

    private func planContent(availableWidth:CGFloat) -> some View {
        let containerWidth = min(availableWidth,layout.scaled(1500))
        let contentWidth = max(0,containerWidth-layout.scaled(56))
        let railWidth = min(layout.scaled(300),340)
        let gap = layout.scaled(18)
        // Do not introduce the side rail until the timeline keeps enough room
        // for its wide header. The previous 720 pt floor made a larger window
        // paradoxically switch the header back to the compact arrangement.
        let minimumPlanWidth = minimumPlanCardWidth
        let usesWideRail = contentWidth >= minimumPlanWidth+railWidth+gap
        let planWidth = max(minimumPlanWidth,contentWidth-railWidth-gap)
        return VStack(alignment:.leading,spacing:layout.scaled(16)) {
            scopeGrid
            planningFilterBar
            if usesWideRail {
                HStack(alignment:.top,spacing:gap) {
                    planCard(availableWidth:planWidth).frame(width:planWidth)
                        .accessibilityElement(children:.contain)
                        .accessibilitySortPriority(2)
                    sideRail.frame(width:railWidth)
                        .accessibilityElement(children:.contain)
                        .accessibilitySortPriority(1)
                }
            } else {
                VStack(spacing:layout.scaled(18)) {
                    if !actionableAttentionTasks.isEmpty {
                        ProjectAttentionCard(tasks:actionableAttentionTasks,today:dashboard.today)
                    }
                    planCard(availableWidth:contentWidth)
                    compactSideRail
                }
            }
        }
    }

    private var scopeGrid:some View {
        VStack(alignment:.leading,spacing:layout.scaled(8)) {
            LazyVGrid(columns:[GridItem(.adaptive(minimum:layout.scaled(190)),spacing:layout.scaled(12))],spacing:layout.scaled(12)) {
                ProjectScopeCard(scope:.all,count:dashboard.plannedTasks.count,isSelected:selectedScope == .all,tint:projectAccent) {
                    selectedScope = .all
                }
                ProjectScopeCard(scope:.active,count:dashboard.activeTasks.count,isSelected:selectedScope == .active,tint:.blue) {
                    selectedScope = .active
                }
                ProjectScopeCard(scope:.completed,count:dashboard.completedTasks.count,isSelected:selectedScope == .completed,tint:.green) {
                    selectedScope = .completed
                }
                ProjectScopeCard(scope:.withoutDeadline,count:dashboard.withoutDeadlineTasks.count,isSelected:selectedScope == .withoutDeadline,tint:.orange) {
                    selectedScope = .withoutDeadline
                }
                ProjectScopeCard(scope:.invalidDeadline,count:dashboard.invalidDeadlineTasks.count,isSelected:selectedScope == .invalidDeadline,tint:.red) {
                    selectedScope = .invalidDeadline
                }
            }
            Text("Если фильтру соответствует подзадача, её основная задача остаётся на графике для контекста.")
                .plannerFont(size:9).foregroundStyle(.secondary).padding(.horizontal,layout.scaled(2))
        }
    }

    private var planningFilterBar:some View {
        HStack(spacing:layout.scaled(10)) {
            Button { showPlanningFilters.toggle() } label: {
                HStack(spacing:layout.scaled(7)) {
                    Label("Фильтры",systemImage:"line.3.horizontal.decrease.circle")
                    if advancedPlanningFilterCount > 0 {
                        Text("\(advancedPlanningFilterCount)")
                            .plannerFont(size:9,weight:.semibold).foregroundStyle(.white)
                            .frame(minWidth:layout.scaled(19),minHeight:layout.scaled(19))
                            .background(PlannerTheme.blue,in:Circle())
                    }
                }
            }
            .buttonStyle(PlannerSecondaryStyle())
            .popover(isPresented:$showPlanningFilters,arrowEdge:.bottom) { planningFilterPopover }
            if hasAdvancedPlanningFilters {
                Text(planningFilterSummary)
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength:0)
                Button("Сбросить") { resetPlanningFilters() }
                    .buttonStyle(.plain).plannerFont(size:9,weight:.semibold).foregroundStyle(PlannerTheme.blue)
            } else {
                Text("Тип, состояние, этап, ответственный, метка и блокировки")
                    .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength:0)
            }
        }
        .padding(.horizontal,layout.scaled(2))
    }

    private var planningFilterPopover:some View {
        VStack(alignment:.leading,spacing:layout.scaled(14)) {
            HStack {
                Text("Фильтры плана").plannerFont(size:14,weight:.semibold)
                Spacer()
                if hasAdvancedPlanningFilters {
                    Button("Сбросить") { resetPlanningFilters() }.buttonStyle(.plain)
                        .plannerFont(size:9,weight:.semibold).foregroundStyle(PlannerTheme.blue)
                }
            }
            filterPickerField("Тип работы") {
                Picker("Тип работы",selection:$kindFilter) {
                    Text("Все типы").tag(Optional<ProjectWorkItemKind>.none)
                    ForEach(ProjectWorkItemKind.allCases) { kind in
                        Text(workItemKindTitle(kind)).tag(Optional(kind))
                    }
                }.labelsHidden()
            }
            filterPickerField("Рабочее состояние") {
                Picker("Рабочее состояние",selection:$workflowFilter) {
                    Text("Все состояния").tag(Optional<ProjectWorkflowState>.none)
                    ForEach(ProjectWorkflowState.allCases) { state in
                        Text(workflowStateTitle(state)).tag(Optional(state))
                    }
                }.labelsHidden()
            }
            filterPickerField("Этап") {
                Picker("Этап",selection:$stageFilterID) {
                    Text("Все этапы").tag(Optional<Int64>.none)
                    Text("Без этапа").tag(Optional<Int64>(-1))
                    ForEach(model.stages(in:project)) { stage in
                        Text(stage.name).tag(Optional(stage.id))
                    }
                }.labelsHidden()
            }
            filterPickerField("Ответственный") {
                Picker("Ответственный",selection:$assigneeFilter) {
                    Text("Все ответственные").tag(ProjectPlanningAssigneeFilter.all)
                    Text("Без ответственного").tag(ProjectPlanningAssigneeFilter.unassigned)
                    ForEach(model.teamMembers(in:project,includeInactive:true)) { member in
                        Text(member.isActive ? member.displayName : "\(member.displayName) (неактивен)")
                            .tag(ProjectPlanningAssigneeFilter.member(member.id))
                    }
                    ForEach(availableLegacyPlanningAssignees,id:\.self) { value in
                        Text("\(value) (старые данные)")
                            .tag(ProjectPlanningAssigneeFilter.legacy(value))
                    }
                }.labelsHidden()
            }
            filterPickerField("Метка") {
                Picker("Метка",selection:$labelFilter) {
                    Text("Все метки").tag("")
                    ForEach(availablePlanningLabels,id:\.self) { value in Text(value).tag(value) }
                }.labelsHidden()
            }
            Toggle("Только заблокированные",isOn:$blockedOnly).toggleStyle(.switch)
        }
        .padding(layout.scaled(17)).frame(width:layout.scaled(340),alignment:.leading)
    }

    private func filterPickerField<Content:View>(
        _ title:String,@ViewBuilder content:()->Content
    ) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(6)) {
            Text(title).plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
            content().frame(maxWidth:.infinity,alignment:.leading)
        }
    }

    private var projectPlanningTasks:[PlannerTask] {
        projectTimelineEligibleTasks(
            model.projectPlanning(named:project)?.tasks ?? model.tasks.filter { $0.project == project }
        )
    }
    private var availableLegacyPlanningAssignees:[String] {
        let taskOwners = projectPlanningTasks.compactMap { task -> String? in
            guard !model.hasTaskTeamAssignmentHistory(taskID:task.id) else { return nil }
            let value = model.planning(for:task)?.assignee.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        let stageOwners = model.stages(in:project).compactMap { stage -> String? in
            guard model.stageTeamOwner(stageID:stage.id) == nil else { return nil }
            let value = stage.owner.trimmingCharacters(in:.whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        var values:[String] = []
        var seen:Set<String> = []
        for value in taskOwners+stageOwners {
            guard seen.insert(canonicalProjectPersonName(value)).inserted else { continue }
            values.append(value)
        }
        return values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    private var availablePlanningLabels:[String] {
        Array(Set(projectPlanningTasks.flatMap { model.planning(for:$0)?.labels ?? [] }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    private var hasAdvancedPlanningFilters:Bool { advancedPlanningFilterCount > 0 }
    private var advancedPlanningFilterCount:Int {
        [kindFilter != nil,workflowFilter != nil,stageFilterID != nil,
         assigneeFilter != .all,!labelFilter.isEmpty,blockedOnly].count(where:{ $0 })
    }
    private var planningFilterSummary:String {
        var parts:[String] = []
        if let kindFilter { parts.append(workItemKindTitle(kindFilter)) }
        if let workflowFilter { parts.append(workflowStateTitle(workflowFilter)) }
        if let stageFilterID {
            parts.append(stageFilterID == -1 ? "Без этапа" :
                (model.stages(in:project).first(where:{ $0.id == stageFilterID })?.name ?? "Этап"))
        }
        switch assigneeFilter {
        case .all:break
        case .unassigned:parts.append("Без ответственного")
        case .member(let id):parts.append(model.teamMember(id:id)?.displayName ?? "Участник")
        case .legacy(let name):parts.append(name)
        }
        if !labelFilter.isEmpty { parts.append("#\(labelFilter)") }
        if blockedOnly { parts.append("Заблокированные") }
        return parts.joined(separator:" · ")
    }
    private func resetPlanningFilters() {
        kindFilter = nil; workflowFilter = nil; stageFilterID = nil
        assigneeFilter = .all; labelFilter = ""; blockedOnly = false
    }
    private func matchesPlanningFilters(_ task:PlannerTask) -> Bool {
        let planning = model.planning(for:task)
        if let kindFilter,(planning?.kind ?? .task) != kindFilter { return false }
        if let workflowFilter,(planning?.state ?? .automatic) != workflowFilter { return false }
        if let stageFilterID {
            let effective = model.effectiveStageID(for:task)
            if stageFilterID == -1 ? effective != nil : effective != stageFilterID { return false }
        }
        let typed = model.taskTeamAssignment(taskID:task.id)
        let hasTyped = model.hasTaskTeamAssignmentHistory(taskID:task.id)
        switch assigneeFilter {
        case .all:break
        case .unassigned:
            if hasTyped ? typed.primaryAssigneeID != nil :
                !(planning?.assignee.trimmingCharacters(in:.whitespacesAndNewlines) ?? "").isEmpty {
                return false
            }
        case .member(let memberID):
            if typed.primaryAssigneeID != memberID { return false }
        case .legacy(let name):
            if hasTyped || canonicalProjectPersonName(planning?.assignee ?? "") !=
                canonicalProjectPersonName(name) { return false }
        }
        if !labelFilter.isEmpty,
           !(planning?.labels ?? []).contains(where:{ $0.caseInsensitiveCompare(labelFilter) == .orderedSame }) {
            return false
        }
        if blockedOnly,!model.blockedState(for:task).isBlocked { return false }
        return true
    }

    private func planCard(availableWidth:CGFloat) -> some View {
        let usesWideHeader = availableWidth >= minimumPlanCardWidth
        return PlannerCard(padding:0) {
            VStack(alignment:.leading,spacing:0) {
                Group {
                    if usesWideHeader {
                        HStack(alignment:.center,spacing:layout.scaled(14)) {
                            timelineHeaderIdentity
                                .frame(minWidth:layout.scaled(260),maxWidth:.infinity,alignment:.leading)
                                .layoutPriority(1)
                            timelineHeaderControls
                        }
                    } else {
                        VStack(alignment:.leading,spacing:layout.scaled(14)) {
                            timelineHeaderIdentity
                            timelineHeaderCompactControls
                        }
                    }
                }
                .padding(layout.scaled(18))
                Divider()
                if filteredPlanTasks.isEmpty && model.stages(in:project).isEmpty {
                    compactEmptyState(
                        symbol:"calendar.badge.checkmark",
                        title:"В этом представлении задач нет",
                        text:emptyFilterText
                    )
                } else {
                    ProjectDeadlineBoard(
                        tasks:filteredTimelineTasks,
                        today:dashboard.today,
                        project:project,
                        zoom:timelineZoom,
                        onPlanTask:{ planningTask = $0 },
                        onRenameStage:{ stageEditor = ProjectStageEditorItem(stage:$0) },
                        onDeleteStage:{ stageToDelete = $0 }
                    )
                }
            }
        }
    }

    private var timelineHeaderIdentity:some View {
        HStack(spacing:layout.scaled(11)) {
            IconTile(symbol:"calendar",tint:projectAccent,size:34)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("График проекта").plannerFont(size:16,weight:.semibold)
                Text("Этапы, интервалы и зависимости используют одну календарную сетку.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
            }
        }
    }

    private var timelineHeaderControls:some View {
        HStack(alignment:.center,spacing:layout.scaled(10)) {
            timelineRangeAndZoom
            stageManagementMenu
        }
        .fixedSize(horizontal:true,vertical:false)
    }

    private var timelineHeaderCompactControls:some View {
        VStack(alignment:.leading,spacing:layout.scaled(10)) {
            timelineRangeAndZoom
            stageManagementMenu
        }
    }

    private var stageManagementMenu:some View {
        Menu {
            Button("Добавить этап…",systemImage:"plus") {
                stageEditor = ProjectStageEditorItem(stage:nil)
            }
            if !model.stages(in:project).isEmpty {
                Divider()
                ForEach(model.stages(in:project)) { stage in
                    Button("Настроить «\(stage.name)»",systemImage:"slider.horizontal.3") {
                        stageEditor = ProjectStageEditorItem(stage:stage)
                    }
                }
            }
        } label: {
            Label("Управление этапами",systemImage:"square.stack.3d.up")
        }
        .buttonStyle(PlannerSecondaryStyle()).fixedSize()
        .disabled(
            !model.dataReady || model.projectRecord(named:project)?.isArchived == true ||
                model.isPlanningPending(project:project) || !canManageStages
        )
        .help(stageDenialReason ?? "Создать этап или открыть его настройки")
        .accessibilityHint(stageDenialReason ?? "Открывает управление этапами проекта")
    }

    private var timelineRangeAndZoom:some View {
        VStack(alignment:.trailing,spacing:layout.scaled(8)) {
            MetadataBadge(text:dateRangeText,color:projectAccent)
            Picker("Масштаб временной шкалы",selection:$timelineZoom) {
                ForEach(ProjectTimelineZoom.allCases) { zoom in Text(zoom.rawValue).tag(zoom) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width:layout.scaled(220))
            .disabled(!hasDatedPlanTasks)
            .help(hasDatedPlanTasks ? "Масштаб календарной шкалы" : "В выбранных задачах нет корректных сроков")
        }
    }

    private var sideRail:some View {
        VStack(spacing:layout.scaled(16)) {
            if let summary { ProjectProgressDashboardCard(summary:summary,project:project) }
            ProjectNextTaskCard(
                task:readyProjectTasks.first,
                today:dashboard.today,
                emptyText:nextTaskEmptyText
            )
            ProjectAttentionCard(tasks:actionableAttentionTasks,today:dashboard.today)
            if readyProjectTasks.count > 1 {
                ProjectUpcomingTasksCard(tasks:Array(readyProjectTasks.dropFirst().prefix(4)),today:dashboard.today)
            }
            if let archived = summary?.archivedCount, archived > 0 { archiveButton(archived) }
        }
    }

    private var compactSideRail:some View {
        VStack(spacing:layout.scaled(16)) {
            if let summary { ProjectProgressDashboardCard(summary:summary,project:project) }
            ProjectNextTaskCard(
                task:readyProjectTasks.first,
                today:dashboard.today,
                emptyText:nextTaskEmptyText
            )
            if readyProjectTasks.count > 1 {
                ProjectUpcomingTasksCard(tasks:Array(readyProjectTasks.dropFirst().prefix(4)),today:dashboard.today)
            }
            if let archived = summary?.archivedCount, archived > 0 { archiveButton(archived) }
        }
    }

    @ViewBuilder private func metrics(_ summary:ProjectSummary) -> some View {
        ProjectMetricCard(
            symbol:"circle.dotted",tint:.blue,title:"В работе",value:"\(summary.activeCount)",
            caption:taskCountForm(summary.activeCount,one:"активная задача",few:"активные задачи",many:"активных задач")
        )
        ProjectMetricCard(
            symbol:"checkmark.circle.fill",tint:.green,title:"Готово",value:"\(summary.completedCount)",
            caption:taskCountForm(summary.completedCount,one:"завершённая задача",few:"завершённые задачи",many:"завершённых задач")
        )
        ProjectMetricCard(
            symbol:"clock",tint:.purple,title:"Оценка остатка",
            value:summary.remainingMinutes > 0 ? PlannerTheme.duration(summary.remainingMinutes) : "—",
            caption:"сумма оценок активных задач"
        )
    }

    private var projectPassport:some View {
        PlannerCard(padding:19) {
            VStack(alignment:.leading,spacing:layout.scaled(15)) {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(11)) {
                        passportIdentity
                        Spacer(minLength:layout.scaled(16))
                        Button("Настроить",action:openProjectEditor)
                            .buttonStyle(PlannerSecondaryStyle()).fixedSize()
                            .disabled(!model.dataReady || model.isSavingProject || !canEditSettings)
                            .help(settingsDenialReason ?? "Настроить паспорт проекта")
                            .accessibilityHint(settingsDenialReason ?? "Открывает настройки проекта")
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        passportIdentity
                        Button("Настроить",action:openProjectEditor)
                            .buttonStyle(PlannerSecondaryStyle())
                            .disabled(!model.dataReady || model.isSavingProject || !canEditSettings)
                            .help(settingsDenialReason ?? "Настроить паспорт проекта")
                            .accessibilityHint(settingsDenialReason ?? "Открывает настройки проекта")
                    }
                }
                if let record = projectRecord {
                    Divider()
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:layout.scaled(18)) { passportMetadata(record) }
                            .fixedSize(horizontal:true,vertical:false)
                        VStack(alignment:.leading,spacing:layout.scaled(8)) { passportMetadata(record) }
                    }
                    if record.goal.isEmpty,record.definition_of_done.isEmpty,
                       projectPassportOwner(record).isEmpty,record.planned_start_date.isEmpty,
                       record.planned_end_date.isEmpty {
                        Text("Добавь цель, ответственного, плановый период и критерии завершения — так решения по проекту будут опираться на один контекст.")
                            .plannerFont(size:11).foregroundStyle(.secondary)
                            .lineSpacing(layout.scaled(4)).fixedSize(horizontal:false,vertical:true)
                    } else {
                        if !record.goal.isEmpty {
                            passportTextBlock(id:"goal",title:"Цель",text:record.goal)
                        }
                        if !record.definition_of_done.isEmpty {
                            passportTextBlock(
                                id:"definition",title:"Критерии завершения",
                                text:record.definition_of_done
                            )
                        }
                    }
                }
            }
        }
    }

    private var passportIdentity:some View {
        HStack(spacing:layout.scaled(10)) {
            IconTile(symbol:"target",tint:projectAccent,size:31)
            VStack(alignment:.leading,spacing:layout.scaled(3)) {
                Text("Паспорт проекта").plannerFont(size:15,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("Цель, ответственность и условия завершения.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func passportMetadata(_ record:PlannerProject) -> some View {
        Label(projectStateTitle(record.state),systemImage:projectStateSymbol(record.state))
            .plannerFont(size:10,weight:.medium).foregroundStyle(projectStateTint(record.state))
        let owner = projectPassportOwner(record)
        if !owner.isEmpty {
            Label(owner,systemImage:"person.fill")
                .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
        }
        if !record.planned_start_date.isEmpty || !record.planned_end_date.isEmpty {
            Label(projectPlannedPeriodText(record),systemImage:"calendar")
                .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
        }
    }

    private func projectPassportOwner(_ record:PlannerProject) -> String {
        if let owner = model.projectTeamOwner(projectID:record.id) {
            return owner.isActive ? owner.displayName : "\(owner.displayName) (неактивен)"
        }
        let historical = model.inactiveHistoricalTeamMembers(
            targetKind:.project,targetID:record.id,responsibilities:[.projectOwner]
        )
        if !historical.isEmpty {
            return "Ранее: \(historical.map { "\($0.displayName) (деактивирован)" }.joined(separator:", "))"
        }
        if model.hasTeamAssignmentHistory(
            targetKind:.project,targetID:record.id,responsibilities:[.projectOwner]
        ) { return "" }
        return record.owner.trimmingCharacters(in:.whitespacesAndNewlines)
    }

    private func passportTextBlock(id:String,title:String,text:String) -> some View {
        let canExpand = text.unicodeScalars.count > 280
        let expanded = expandedPassportFields.contains(id)
        return VStack(alignment:.leading,spacing:layout.scaled(5)) {
            Text(title).plannerFont(size:8,weight:.semibold).foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(text).plannerFont(size:11).lineSpacing(layout.scaled(4))
                .lineLimit(expanded ? nil : 4)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            if canExpand {
                Button(expanded ? "Свернуть" : "Показать полностью") {
                    withAnimation(.easeOut(duration:0.16)) {
                        if expanded { expandedPassportFields.remove(id) }
                        else { expandedPassportFields.insert(id) }
                    }
                }
                .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                .foregroundStyle(projectAccent)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private func projectPlannedPeriodText(_ record:PlannerProject) -> String {
        let start = canonicalProjectDate(record.planned_start_date)
            .map { PlannerTheme.dateLabel($0,format:"d MMM yyyy") }
        let end = canonicalProjectDate(record.planned_end_date)
            .map { PlannerTheme.dateLabel($0,format:"d MMM yyyy") }
        switch (start,end) {
        case let (start?,end?):return "\(start) – \(end)"
        case let (start?,nil):return "С \(start)"
        case let (nil,end?):return "До \(end)"
        case (nil,nil):return "Период не задан"
        }
    }

    private var taskPlan:some View {
        PlannerCard(padding:0) {
            VStack(alignment:.leading,spacing:0) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"list.bullet.rectangle",tint:PlannerTheme.blue,size:31)
                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                        Text("Задачи проекта").plannerFont(size:16,weight:.semibold)
                        Text("Открой задачу, чтобы посмотреть её подробную карточку.")
                            .plannerFont(size:11).foregroundStyle(.secondary)
                    }
                    Spacer()
                    MetadataBadge(text:"\(dashboard.activeTasks.count) в работе",color:.blue)
                }.padding(layout.scaled(20))
                Divider()
                if dashboard.activeTasks.isEmpty {
                    compactEmptyState(
                        symbol:"checkmark.circle",
                        title:dashboard.completedTasks.isEmpty ? "В проекте нет текущих задач" : "Все текущие задачи завершены",
                        text:"Можно добавить следующий понятный шаг."
                    )
                } else {
                    VStack(spacing:0) {
                        ForEach(dashboard.activeTasks) { task in
                            projectTaskFamily(task)
                            if task.id != dashboard.activeTasks.last?.id { Divider().padding(.leading,layout.scaled(58)) }
                        }
                    }
                }
                if !dashboard.completedTasks.isEmpty {
                    Divider()
                    VStack(alignment:.leading,spacing:0) {
                        Button {
                            withAnimation(.easeInOut(duration:0.18)) {
                                showCompleted.toggle()
                            }
                        } label: {
                            HStack(spacing:layout.scaled(10)) {
                                IconTile(
                                    symbol:showCompleted ? "chevron.down" : "chevron.right",
                                    tint:.secondary,
                                    size:31
                                )
                                Text("Завершено").plannerFont(size:13,weight:.semibold)
                                MetadataBadge(text:"\(dashboard.completedTasks.count)",color:.green)
                                Spacer(minLength:0)
                            }
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Завершено, \(dashboard.completedTasks.count)")
                        .accessibilityValue(showCompleted ? "Развёрнуто" : "Свёрнуто")
                        .accessibilityHint(showCompleted ? "Свернуть завершённые задачи" : "Показать завершённые задачи")

                        if showCompleted {
                            VStack(spacing:0) {
                                ForEach(dashboard.completedTasks) { task in
                                    projectTaskFamily(task)
                                    if task.id != dashboard.completedTasks.last?.id { Divider().padding(.leading,layout.scaled(58)) }
                                }
                            }.padding(.top,layout.scaled(8))
                        }
                    }
                    .padding(layout.scaled(20))
                }
            }
        }
    }

    @ViewBuilder private func projectTaskFamily(_ task:PlannerTask) -> some View {
        let children = model.subtasks(of:task)
        ProjectTaskRow(
            task:task,
            showsSubtaskDisclosure:true,
            subtaskExpanded:expandedTaskIDs.contains(task.id),
            onToggleSubtasks:children.isEmpty ? nil : {
                if expandedTaskIDs.contains(task.id) { expandedTaskIDs.remove(task.id) }
                else { expandedTaskIDs.insert(task.id) }
            }
        )
        if expandedTaskIDs.contains(task.id), !children.isEmpty {
            VStack(spacing:0) {
                ForEach(Array(children.enumerated()),id:\.element.id) { index,child in
                    ProjectSubtaskRow(child:child,index:index,count:children.count,parentArchived:task.status == "archived")
                    if child.id != children.last?.id { Divider().padding(.leading,layout.scaled(64)) }
                }
            }
            .padding(.leading,layout.scaled(34))
            .background(alignment:.leading) {
                Rectangle().fill(model.projectTint(named:task.project).opacity(0.2))
                    .frame(width:layout.scaled(2)).padding(.leading,layout.scaled(27))
            }
        }
    }

    private func archiveButton(_ count:Int) -> some View {
        Button { model.showArchivedTasks(in:project) } label: {
            HStack(spacing:layout.scaled(9)) {
                Label("Архивные задачи",systemImage:"archivebox")
                Spacer()
                MetadataBadge(text:"\(count)")
                Image(systemName:"chevron.right").plannerFont(size:10,weight:.semibold).foregroundStyle(.tertiary)
            }.plannerFont(size:11,weight:.medium)
                .padding(layout.scaled(14)).background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(12)))
        }.buttonStyle(.plain).help("Открыть архивные задачи этого проекта")
    }

    private func compactEmptyState(symbol:String,title:String,text:String) -> some View {
        HStack(spacing:layout.scaled(14)) {
            IconTile(symbol:symbol,tint:.green,size:38)
            VStack(alignment:.leading,spacing:layout.scaled(5)) {
                Text(title).plannerFont(size:13,weight:.semibold)
                Text(text).plannerFont(size:11).foregroundStyle(.secondary)
            }
        }.padding(layout.scaled(22)).frame(maxWidth:.infinity,alignment:.leading)
    }

    private var projectStatusText:String {
        projectRecord.map { projectStateTitle($0.state) } ?? "Нет текущих задач"
    }
    private var projectStatusColor:Color {
        projectRecord.map { projectStateTint($0.state) } ?? .secondary
    }
    private var nearestDeadlineText:String {
        guard let task = activeDeadlineTasks.first(where:{ canonicalProjectDate($0.due_date) != nil }) else {
            let invalidCount = activeDeadlineTasks.filter {
                projectDeadlineBucket($0,today:dashboard.today) == .invalidDeadline
            }.count
            if invalidCount == 1 { return "Проверь срок задачи" }
            if invalidCount > 1 { return "Проверь сроки: \(invalidCount)" }
            if let plannedEnd = projectRecord.flatMap({ canonicalProjectDate($0.planned_end_date) }) {
                return "План до: \(PlannerTheme.dateLabel(plannedEnd,format:"d MMM"))"
            }
            return "Ближайший срок не задан"
        }
        guard let date = canonicalProjectDate(task.due_date) else { return "Ближайший срок не задан" }
        let bucket = projectDeadlineBucket(task,today:dashboard.today)
        if bucket == .past { return "Срок прошёл: \(PlannerTheme.dateLabel(date,format:"d MMM"))" }
        if bucket == .today { return "Срок сегодня" }
        return "Ближайший срок: \(PlannerTheme.dateLabel(date,format:"d MMM"))"
    }
    private var nearestDeadlineColor:Color {
        guard let task = activeDeadlineTasks.first(where:{ canonicalProjectDate($0.due_date) != nil }) else {
            return activeDeadlineTasks.contains {
                projectDeadlineBucket($0,today:dashboard.today) == .invalidDeadline
            } ? .orange : .secondary
        }
        let bucket = projectDeadlineBucket(task,today:dashboard.today)
        return bucket == .past || bucket == .today ? .orange : .secondary
    }
    private var dateRangeText:String {
        let taskDates = calendarProjectTasks.flatMap { task in
            [task.due_date,model.planning(for:task)?.start_date ?? ""].compactMap(canonicalProjectDate)
        }
        let stageDates = model.stages(in:project).flatMap {
            [$0.planned_start_date,$0.planned_end_date].compactMap(canonicalProjectDate)
        }
        let dates = taskDates+stageDates
        guard let minimum = dates.min(), let maximum = dates.max() else {
            return calendarProjectTasks.contains { !$0.due_date.isEmpty } ? "Нужно проверить сроки" : "Диапазон не задан"
        }
        if Calendar.current.isDate(minimum,inSameDayAs:maximum) {
            return "План: \(PlannerTheme.dateLabel(minimum,format:"d MMM yyyy"))"
        }
        return "План: \(PlannerTheme.dateLabel(minimum,format:"d MMM")) – \(PlannerTheme.dateLabel(maximum,format:"d MMM yyyy"))"
    }
    private var emptyFilterText:String {
        switch selectedScope {
        case .withoutDeadline:return "Задач без указанного срока нет."
        case .invalidDeadline:return "Все сохранённые сроки имеют корректный формат."
        default:return "Выбери другой фильтр или добавь новую задачу."
        }
    }
    private func tasksAssigned(to stage:ProjectStage) -> [PlannerTask] {
        let tasks = model.projectPlanning(named:project)?.tasks ?? model.tasks.filter { $0.project == project }
        return tasks.filter { model.effectiveStageID(for:$0) == stage.id }
    }
}

private struct ProjectStageEditorItem:Identifiable {
    let id = UUID()
    let stage:ProjectStage?
}

@MainActor private struct ProjectStageEditorSheet:View {
    private enum EditorField:Hashable { case name,goal,definitionOfDone,owner }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @ScaledMetric(relativeTo:.body) private var textAreaHeightScale:CGFloat = 1
    let project:String
    let item:ProjectStageEditorItem
    @State private var input:ProjectStageInput
    @State private var position:Int
    @State private var includesPlannedStart:Bool
    @State private var plannedStart:Date
    @State private var includesPlannedEnd:Bool
    @State private var plannedEnd:Date
    @State private var teamOwnerID:TeamEntityID?
    @State private var didLoad = false
    @State private var saving = false
    @State private var error:String?
    @State private var confirmDiscard = false
    @FocusState private var focusedField:EditorField?

    init(project:String,item:ProjectStageEditorItem) {
        self.project = project
        self.item = item
        _input = State(initialValue:item.stage?.input ?? ProjectStageInput())
        _position = State(initialValue:Int(item.stage?.position ?? 0))
        let stageInput = item.stage?.input ?? ProjectStageInput()
        _includesPlannedStart = State(initialValue:!stageInput.planned_start_date.isEmpty)
        _plannedStart = State(initialValue:canonicalProjectDate(stageInput.planned_start_date) ?? Date())
        _includesPlannedEnd = State(initialValue:!stageInput.planned_end_date.isEmpty)
        _plannedEnd = State(initialValue:canonicalProjectDate(stageInput.planned_end_date) ?? Date())
    }

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            sheetHeader
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(18)) {
                    if !authorizationAllowed,let authorizationReason {
                        Label(authorizationReason,systemImage:"lock.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    }
                    editorSection(symbol:"text.alignleft",title:"Основное",tint:model.projectTint(named:project)) {
                        nameField
                        stageTextArea(
                            title:"Цель этапа",
                            placeholder:"Опиши, какой результат должен дать этот этап проекту",
                            text:$input.goal,
                            limit:1200,
                            field:.goal,
                            validationMessage:goalValidationMessage
                        )
                    }
                    editorSection(symbol:"slider.horizontal.3",title:"Управление этапом",tint:.blue) {
                        stageManagementFields
                    }
                    editorSection(symbol:"calendar.badge.clock",title:"Плановый период",tint:.purple) {
                        plannedPeriodFields
                    }
                    editorSection(symbol:"checkmark.seal",title:"Критерии завершения",tint:.green) {
                        stageTextArea(
                            title:"Как понять, что этап завершён",
                            placeholder:"Например: сборка прошла тесты, документация обновлена, результат принят",
                            text:$input.definition_of_done,
                            limit:2000,
                            field:.definitionOfDone,
                            validationMessage:definitionValidationMessage
                        )
                        Text("Критерии не закрывают задачи автоматически — они помогают проверить результат перед переходом дальше.")
                            .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                    }
                    editorSection(symbol:"arrow.up.arrow.down",title:"Порядок",tint:.purple) {
                        Picker("Позиция в плане",selection:$position) {
                            ForEach(positionChoices,id:\.self) { value in
                                Text("\(value+1). \(positionChoiceTitle(value))").tag(value)
                            }
                        }
                        .pickerStyle(.menu).frame(maxWidth:.infinity,alignment:.leading)
                        Text(positionExplanation)
                            .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                    }
                    editorSection(symbol:"chart.bar.xaxis",title:"Состояние по задачам",tint:.teal) {
                        stageStateGrid
                        Text("Фактическая готовность и диапазон вычисляются по реальным задачам. Плановый период выше остаётся исходным ориентиром для сравнения.")
                            .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                    }
                    if let error {
                        Label(error,systemImage:"exclamationmark.triangle.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.red)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.red.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .textSelection(.enabled)
                    }
                    if !model.dataReady,model.startupError != nil {
                        Text("База перешла в режим восстановления. Введённые данные оставлены в редакторе: их можно скопировать перед закрытием.")
                            .plannerFont(size:10).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
                .padding(layout.scaled(22))
            }
            .disabled(saving || !authorizationAllowed)
            Divider()
            sheetFooter
        }
        .frame(
            width:min(layout.scaled(700),max(layout.scaled(620),layout.viewport.width-layout.scaled(80))),
            height:min(layout.scaled(750),max(layout.scaled(560),layout.viewport.height-layout.scaled(80)))
        )
        .onAppear(perform:load)
        .onChange(of:preparedInput) { _ in error = nil }
        .onChange(of:position) { _ in error = nil }
        .onChange(of:teamOwnerID) { _ in error = nil }
        .onChange(of:hasUnsavedChanges) { dirty in
            model.updateProjectEditorDirty(dirty,editorID:item.id)
        }
        .onDisappear { model.projectEditorDidDisappear(editorID:item.id) }
        .interactiveDismissDisabled(hasUnsavedChanges || saving)
        .onExitCommand(perform:requestDismiss)
        .confirmationDialog("Закрыть без сохранения?",isPresented:$confirmDiscard,titleVisibility:.visible) {
            Button("Не сохранять",role:.destructive) { dismiss() }.disabled(saving)
            Button("Продолжить редактирование",role:.cancel) {}
        } message: {
            Text("Название, состояние, плановый период, критерии и положение этапа останутся без изменений.")
        }
    }

    private var sheetHeader:some View {
        HStack(spacing:layout.scaled(12)) {
            IconTile(
                symbol:item.stage == nil ? "square.stack.3d.up.badge.plus" : "slider.horizontal.3",
                tint:model.projectTint(named:project),
                size:38
            )
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(item.stage == nil ? "Новый этап" : "Настроить этап")
                    .plannerFont(size:21,weight:.semibold)
                Text(item.stage == nil
                     ? "Определи цель и условия перехода к следующей части проекта."
                     : "Уточни назначение этапа и его место в плане проекта.")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength:layout.scaled(12))
            if saving { ProgressView().controlSize(.small) }
            Button { requestDismiss() } label: {
                Image(systemName:"xmark.circle.fill")
                    .foregroundStyle(.secondary).plannerFont(size:20)
            }
            .buttonStyle(.plain).accessibilityLabel("Закрыть редактор этапа").disabled(saving)
        }
        .padding(layout.scaled(22))
    }

    private var nameField:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            HStack(alignment:.firstTextBaseline) {
                Text("Название").plannerFont(size:12).foregroundStyle(.secondary)
                Spacer()
                Text("\(trimmedName.unicodeScalars.count)/60")
                    .plannerFont(size:9,weight:.medium).monospacedDigit()
                    .foregroundStyle(trimmedName.unicodeScalars.count > 60 ? Color.orange : Color.secondary)
            }
            TextField("Например, Исследование и требования",text:$input.name)
                .textFieldStyle(.roundedBorder).plannerFont(size:13)
                .focused($focusedField,equals:.name)
                .accessibilityLabel("Название этапа")
            if let visibleNameValidationMessage {
                Label(visibleNameValidationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }
    }

    private func stageTextArea(title:String,placeholder:String,text:Binding<String>,limit:Int,
                               field:EditorField,validationMessage:String?) -> some View {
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
            }
            .frame(height:layout.scaled(105)*textAreaHeightScale)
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

    private var stageManagementFields:some View {
        VStack(alignment:.leading,spacing:layout.scaled(14)) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(14)) {
                    stageStateField
                    wipLimitField
                }
                VStack(alignment:.leading,spacing:layout.scaled(14)) {
                    stageStateField
                    wipLimitField
                }
            }
            VStack(alignment:.leading,spacing:layout.scaled(7)) {
                Text("Ответственный").plannerFont(size:11).foregroundStyle(.secondary)
                if !hasStructuredTeamContext {
                    TextField("Человек или команда (необязательно)",text:$input.owner)
                        .textFieldStyle(.roundedBorder).plannerFont(size:12)
                        .focused($focusedField,equals:.owner)
                        .accessibilityLabel("Ответственный за этап")
                } else {
                    Picker("Ответственный за этап",selection:$teamOwnerID) {
                        Text("Не назначен").tag(TeamEntityID?.none)
                        ForEach(workTeamMembers) { member in
                            Text(stageTeamMemberTitle(member)).tag(Optional(member.id))
                        }
                        if let inactiveTeamOwner {
                            Divider()
                            Text(stageTeamMemberTitle(inactiveTeamOwner))
                                .tag(Optional(inactiveTeamOwner.id))
                                .disabled(true)
                        }
                    }
                    .pickerStyle(.menu).labelsHidden().frame(maxWidth:.infinity,alignment:.leading)
                    .disabled(assignmentAuthorizationReason != nil)
                    .help(assignmentAuthorizationReason ?? "Назначить ответственного за этап")
                    .accessibilityHint(assignmentAuthorizationReason ?? "Выбирает ответственного из команды проекта")
                    .accessibilityValue(teamOwnerID.flatMap { model.teamMember(id:$0) }
                        .map(stageTeamMemberTitle) ?? "Не назначен")
                    .accessibilityIdentifier("planner.stageEditor.owner")
                    if let inactiveTeamOwner {
                        InactiveTeamAssignmentNotice(
                            member:inactiveTeamOwner,role:"Ответственный за этап",
                            identifier:"planner.stageEditor.owner.inactive.\(inactiveTeamOwner.id.storageValue)"
                        )
                    }
                }
                if let ownerValidationMessage {
                    Label(ownerValidationMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                }
            }
            VStack(alignment:.leading,spacing:layout.scaled(8)) {
                Text("Цвет на графике").plannerFont(size:11).foregroundStyle(.secondary)
                HStack(spacing:layout.scaled(9)) {
                    ForEach(ProjectStageAccent.allCases) { accent in
                        Button {
                            input.accent = accent
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(projectStageAccentColor(accent,stageID:item.stage?.id ?? 0))
                                    .frame(width:layout.scaled(24),height:layout.scaled(24))
                                if input.accent == accent {
                                    Image(systemName:"checkmark")
                                        .plannerFont(size:9,weight:.bold).foregroundStyle(.white)
                                }
                                if accent == .automatic {
                                    Circle().strokeBorder(Color.primary.opacity(0.25),lineWidth:1)
                                }
                            }
                            .frame(width:layout.scaled(34),height:layout.scaled(34))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(stageAccentTitle(accent))
                        .accessibilityValue(input.accent == accent ? "Выбрано" : "")
                        .help(stageAccentTitle(accent))
                    }
                }
            }
            Text(stageStateExplanation)
                .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            if let stageStateWarning {
                Label(stageStateWarning,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                    .padding(layout.scaled(9)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.orange.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            }
        }
    }

    private var stageStateField:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Text("Состояние").plannerFont(size:11).foregroundStyle(.secondary)
            Picker("Состояние этапа",selection:$input.state) {
                ForEach(ProjectStageState.allCases) { state in
                    Label(stageStateTitle(state),systemImage:stageStateSymbol(state)).tag(state)
                }
            }
            .pickerStyle(.menu).labelsHidden().frame(maxWidth:.infinity,alignment:.leading)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var wipLimitField:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Toggle("Мягкий WIP-лимит",isOn:Binding(
                get:{ input.wip_limit > 0 },
                set:{ input.wip_limit = $0 ? max(1,input.wip_limit) : 0 }
            ))
            .toggleStyle(.switch).controlSize(layout.controlSize)
            if input.wip_limit > 0 {
                Stepper("Не более \(input.wip_limit)",value:$input.wip_limit,in:1...99)
                    .plannerFont(size:11,weight:.medium)
                Text(wipPreviewText)
                    .plannerFont(size:9,weight:.medium)
                    .foregroundStyle(wipLimitExceeded ? Color.orange : Color.secondary)
            } else {
                Text("Без лимита — параллельная работа не контролируется. При превышении лимита приложение предупредит, но не заблокирует сохранение.")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var plannedPeriodFields:some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(18)) {
                    plannedDateField(title:"Начало",enabled:$includesPlannedStart,date:$plannedStart)
                    plannedDateField(title:"Окончание",enabled:$includesPlannedEnd,date:$plannedEnd)
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    plannedDateField(title:"Начало",enabled:$includesPlannedStart,date:$plannedStart)
                    plannedDateField(title:"Окончание",enabled:$includesPlannedEnd,date:$plannedEnd)
                }
            }
            if let plannedPeriodValidationMessage {
                Label(plannedPeriodValidationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            } else {
                Text("Это целевой baseline этапа. Даты отдельных задач не будут изменены автоматически.")
                    .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            }
        }
    }

    private func plannedDateField(title:String,enabled:Binding<Bool>,date:Binding<Date>) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Toggle(title,isOn:enabled).toggleStyle(.switch).controlSize(layout.controlSize)
            DatePicker(title,selection:date,displayedComponents:.date)
                .labelsHidden().disabled(!enabled.wrappedValue)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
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
        .padding(layout.scaled(15)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.07)))
    }

    private var stageStateGrid:some View {
        LazyVGrid(
            columns:[GridItem(.adaptive(minimum:layout.scaled(112)),spacing:layout.scaled(9))],
            spacing:layout.scaled(9)
        ) {
            stageStat(symbol:"list.bullet",title:"Исполнимых",value:"\(executionTasks.count)",tint:.blue)
            stageStat(symbol:"checkmark.circle.fill",title:"Готово",value:"\(completedTaskCount)",tint:.green)
            stageStat(symbol:"lock.fill",title:"Заблокировано",value:"\(blockedTaskCount)",tint:.orange)
            stageStat(symbol:"calendar",title:"Диапазон",value:stageDateRange,tint:.purple)
        }
    }

    private func stageStat(symbol:String,title:String,value:String,tint:Color) -> some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:symbol).plannerFont(size:12,weight:.medium).foregroundStyle(tint)
                .frame(width:layout.scaled(27),height:layout.scaled(27))
                .background(tint.opacity(0.09),in:RoundedRectangle(cornerRadius:layout.scaled(8)))
            VStack(alignment:.leading,spacing:layout.scaled(2)) {
                Text(value).plannerFont(size:11,weight:.semibold).lineLimit(2)
                Text(title).plannerFont(size:8).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength:0)
        }
        .padding(layout.scaled(9)).frame(maxWidth:.infinity,minHeight:layout.scaled(48),alignment:.leading)
        .background(tint.opacity(0.045),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
        .accessibilityElement(children:.combine)
    }

    private var sheetFooter:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(10)) {
                Text("Сохраняется только на этом Mac")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                Spacer(minLength:layout.scaled(10))
                stageActionButtons
            }
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                Text("Сохраняется только на этом Mac")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                HStack { Spacer(minLength:0); stageActionButtons }
            }
        }
        .padding(layout.scaled(18))
    }

    private var stageActionButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button(role:.cancel,action:requestDismiss) {
                ZStack {
                    Text(stageSaveTitle).hidden()
                    Text("Отмена")
                }
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction).disabled(saving)

            Button(action:save) {
                ZStack {
                    Text(stageSaveTitle).hidden()
                    if saving {
                        HStack(spacing:layout.scaled(7)) {
                            ProgressView().controlSize(.small)
                            Text("Сохраняю…")
                        }
                    } else {
                        Text(stageSaveTitle)
                    }
                }
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction)
            .disabled(!canSave)
            .help(saveAuthorizationReason ?? stageSaveTitle)
            .accessibilityLabel(saving ? "Сохраняю этап" : stageSaveTitle)
            .accessibilityHint(saveAuthorizationReason ?? "Сохраняет настройки этапа")
        }
    }

    private var assignedTasks:[PlannerTask] {
        guard let stage = item.stage else { return [] }
        let tasks = model.projectPlanning(named:project)?.tasks ?? model.tasks.filter { $0.project == project }
        return projectTimelineEligibleTasks(tasks).filter { model.effectiveStageID(for:$0) == stage.id }
    }
    private var executionTasks:[PlannerTask] { projectExecutionLeafTasks(assignedTasks) }
    private var completedTaskCount:Int { executionTasks.filter { $0.status == "done" }.count }
    private var blockedTaskCount:Int {
        executionTasks.filter { $0.status == "todo" && model.blockedState(for:$0).isBlocked }.count
    }
    private var activeTaskCount:Int {
        executionTasks.filter { projectTaskCountsTowardWIP($0,model:model) }.count
    }
    private var unfinishedTaskCount:Int {
        projectUnfinishedExecutionTaskCount(assignedTasks)
    }
    private var wipLimitExceeded:Bool { input.wip_limit > 0 && activeTaskCount > input.wip_limit }
    private var wipPreviewText:String {
        guard input.wip_limit > 0 else { return "" }
        return wipLimitExceeded
            ? "Сейчас \(activeTaskCount) в работе — лимит превышен на \(activeTaskCount-input.wip_limit)."
            : "Сейчас \(activeTaskCount) в работе из \(input.wip_limit) допустимых."
    }
    private var stageStateExplanation:String {
        switch input.state {
        case .automatic:
            return "Состояние определяется по задачам: пустой этап или работа в бэклоге запланированы, выполняемая работа делает этап активным, полностью готовый этап — завершённым."
        case .planned:
            return "Этап подготовлен, но активная работа по нему ещё не началась."
        case .active:
            return "Этап выполняется сейчас. Допускается несколько параллельных активных этапов."
        case .paused:
            return "Работа временно остановлена; задачи этапа не попадут в новый план дня."
        case .completed:
            return "Результат этапа принят. Незавершённые задачи сохранятся и будут отмечены как несоответствие."
        case .skipped:
            return "Этап пропущен без удаления его задач, заметок и истории."
        }
    }
    private var stageStateWarning:String? {
        guard (input.state == .completed || input.state == .skipped),unfinishedTaskCount > 0 else { return nil }
        return "В этапе остаётся \(unfinishedTaskCount) незавершённых \(taskWord(unfinishedTaskCount)). Их состояние не изменится автоматически."
    }
    private var stageDateRange:String {
        let dates = assignedTasks.flatMap { task in
            [model.planning(for:task)?.start_date ?? "",task.due_date].compactMap(canonicalProjectDate)
        }
        guard let start = dates.min(),let end = dates.max() else { return "Не задан" }
        if Calendar.current.isDate(start,inSameDayAs:end) {
            return PlannerTheme.dateLabel(start,format:"d MMM")
        }
        return "\(PlannerTheme.dateLabel(start,format:"d MMM")) – \(PlannerTheme.dateLabel(end,format:"d MMM"))"
    }

    private var stageSaveTitle:String { item.stage == nil ? "Создать этап" : "Сохранить изменения" }
    private var trimmedName:String { input.name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var trimmedGoal:String { input.goal.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var trimmedDefinition:String {
        input.definition_of_done.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private var nameValidationMessage:String? {
        if trimmedName.isEmpty { return "Укажи название этапа." }
        if input.name.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedName.unicodeScalars.count > 60 { return "Сократи название до 60 символов." }
        if model.stages(in:project).contains(where:{
            $0.id != item.stage?.id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) { return "Этап с таким названием уже существует." }
        return nil
    }
    private var visibleNameValidationMessage:String? {
        guard let message = nameValidationMessage else { return nil }
        // A blank field is already reflected by the disabled save action. Avoid
        // greeting the user with an error before they have entered anything.
        if input.name.isEmpty { return nil }
        return message
    }
    private var goalValidationMessage:String? {
        if input.goal.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedGoal.unicodeScalars.count > 1200 { return "Сократи цель этапа до 1200 символов." }
        return nil
    }
    private var definitionValidationMessage:String? {
        if input.definition_of_done.contains("\0") { return "Нулевой символ использовать нельзя." }
        if trimmedDefinition.unicodeScalars.count > 2000 { return "Сократи критерии до 2000 символов." }
        return nil
    }
    private var ownerValidationMessage:String? {
        if input.owner.contains("\0") { return "Нулевой символ использовать нельзя." }
        if input.owner.trimmingCharacters(in:.whitespacesAndNewlines).unicodeScalars.count > 120 {
            return "Сократи имя ответственного до 120 символов."
        }
        return nil
    }
    private var plannedPeriodValidationMessage:String? {
        if includesPlannedStart && includesPlannedEnd &&
            Calendar.current.compare(plannedStart,to:plannedEnd,toGranularity:.day) == .orderedDescending {
            return "Плановое начало не может быть позже окончания."
        }
        return nil
    }
    private var formValidationMessage:String? {
        nameValidationMessage ?? goalValidationMessage ?? definitionValidationMessage ?? ownerValidationMessage ??
            plannedPeriodValidationMessage
    }
    private var stageCount:Int { model.stages(in:project).count }
    private var projectTeamMembers:[TeamMember] { model.teamMembers(in:project) }
    private var workTeamMembers:[TeamMember] {
        guard let projectID = model.projectRecord(named:project)?.id else { return [] }
        let permitted = Set(model.teamMemberships(in:projectID)
            .filter { $0.role != .viewer }.map(\.memberID))
        return projectTeamMembers.filter { permitted.contains($0.id) }
    }
    private var inactiveTeamOwner:TeamMember? {
        guard let teamOwnerID,let member = model.teamMember(id:teamOwnerID),!member.isActive else {
            return nil
        }
        return member
    }
    private var hasStructuredTeamContext:Bool {
        !projectTeamMembers.isEmpty || originalTeamOwnerID != nil
    }
    private var originalTeamOwnerID:TeamEntityID? {
        item.stage.flatMap { model.stageTeamOwner(stageID:$0.id)?.id }
    }
    private func stageTeamMemberTitle(_ member:TeamMember) -> String {
        var parts = [member.displayName]
        if !member.jobTitle.isEmpty { parts.append(member.jobTitle) }
        if !member.isActive { parts.append("деактивирован") }
        return parts.joined(separator:" · ")
    }
    private var positionChoices:[Int] {
        let upperBound = item.stage == nil ? stageCount+1 : max(stageCount,1)
        return Array(0..<upperBound)
    }
    private func positionChoiceTitle(_ value:Int) -> String {
        if stageCount == 0 { return "Первый этап" }
        if value == 0 { return "В начале плана" }
        if value == positionChoices.last { return "В конце плана" }
        return "Позиция в плане"
    }
    private var positionExplanation:String {
        var stages = model.stages(in:project)
        stages.removeAll { $0.id == item.stage?.id }
        let insertion = min(max(0,position),stages.count)
        let previous = insertion > 0 ? stages[insertion-1].name : nil
        let next = insertion < stages.count ? stages[insertion].name : nil
        switch (previous,next) {
        case let (previous?,next?):return "Этап будет расположен после «\(previous)» и перед «\(next)»."
        case let (previous?,nil):return "Этап будет расположен после «\(previous)», в конце плана."
        case let (nil,next?):return "Этап будет расположен перед «\(next)», в начале плана."
        case (nil,nil):return "Это будет первый этап проекта."
        }
    }
    private var preparedInput:ProjectStageInput {
        var value = input
        value.planned_start_date = includesPlannedStart ? PlannerClock.day(plannedStart) : ""
        value.planned_end_date = includesPlannedEnd ? PlannerClock.day(plannedEnd) : ""
        return value
    }
    private var originalInput:ProjectStageInput {
        item.stage?.input ?? ProjectStageInput()
    }
    private var originalPosition:Int { Int(item.stage?.position ?? Int64(stageCount)) }
    private var hasUnsavedChanges:Bool {
        didLoad && (preparedInput != originalInput || position != originalPosition ||
                    teamOwnerID != originalTeamOwnerID)
    }
    private var teamOwnerChanged:Bool { teamOwnerID != originalTeamOwnerID }
    private var canSave:Bool {
        didLoad && saveAuthorizationReason == nil && !saving && model.dataReady &&
            model.projectRecord(named:project)?.isArchived != true &&
            !model.isPlanningPending(project:project) && formValidationMessage == nil &&
            (item.stage == nil || hasUnsavedChanges)
    }
    private var projectID:Int64? { model.projectRecord(named:project)?.id }
    private var authorizationAllowed:Bool {
        projectID.map { model.can(.manageProjectStages,projectID:$0) } ?? false
    }
    private var authorizationReason:String? {
        projectID.flatMap { model.authorizationReason(for:.manageProjectStages,projectID:$0) }
    }
    private var assignmentAuthorizationReason:String? {
        projectID.flatMap { model.authorizationReason(for:.manageTaskAssignments,projectID:$0) }
    }
    private var saveAuthorizationReason:String? {
        authorizationReason ?? (teamOwnerChanged ? assignmentAuthorizationReason : nil)
    }

    private func load() {
        guard !didLoad else { return }
        if item.stage == nil { position = stageCount }
        if let stage = item.stage { teamOwnerID = model.stageTeamOwner(stageID:stage.id)?.id }
        didLoad = true
        model.updateProjectEditorDirty(hasUnsavedChanges,editorID:item.id)
        DispatchQueue.main.async { focusedField = .name }
    }
    private func requestDismiss() {
        guard !saving else { return }
        if hasUnsavedChanges { confirmDiscard = true }
        else { dismiss() }
    }
    private func focusFirstInvalidField() {
        if nameValidationMessage != nil { focusedField = .name }
        else if goalValidationMessage != nil { focusedField = .goal }
        else if definitionValidationMessage != nil { focusedField = .definitionOfDone }
        else if ownerValidationMessage != nil { focusedField = .owner }
    }
    private func save() {
        guard !saving else { return }
        guard saveAuthorizationReason == nil else {
            error = saveAuthorizationReason ?? "Недостаточно прав для изменения этапа."
            return
        }
        do {
            if let formValidationMessage {
                error = formValidationMessage
                focusFirstInvalidField()
                return
            }
            let validated = try preparedInput.validated()
            saving = true
            Task { @MainActor in
                defer { saving = false }
                do {
                    if hasStructuredTeamContext {
                        _ = try await model.saveProjectStageWithTeam(
                            in:project,stage:item.stage,input:validated,at:position,
                            ownerID:teamOwnerID
                        )
                    } else {
                        _ = try await model.saveProjectStage(
                            in:project,stage:item.stage,input:validated,at:position
                        )
                    }
                    model.updateProjectEditorDirty(false,editorID:item.id)
                    dismiss()
                } catch is CancellationError {
                    self.error = "Сохранение отменено из-за изменения хранилища. Настройки этапа оставлены в редакторе."
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } catch {
            self.error = error.localizedDescription
            focusFirstInvalidField()
        }
    }
}

@MainActor private struct ProjectTaskPlanningSheet:View {
    private struct FormState:Equatable {
        let stageID:Int64?
        let startDate:String
        let dueDate:String
        let manualBlockReason:String
        let predecessorIDs:[Int64]
        let details:TaskPlanningDetailsInput
        let remainingMinutes:Int
        let priority:Int
        let teamAssignment:TaskTeamAssignment
    }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @ScaledMetric(relativeTo:.body) private var textAreaHeightScale:CGFloat = 1
    let taskID:Int64
    let project:String
    @State private var editorID = UUID()
    @State private var didLoad = false
    @State private var stageID:Int64?
    @State private var includesStart = false
    @State private var startDate = Date()
    @State private var includesDue = false
    @State private var dueDate = Date()
    @State private var isManuallyBlocked = false
    @State private var manualReason = ""
    @State private var predecessorIDs:Set<Int64> = []
    @State private var details = TaskPlanningDetailsInput()
    @State private var labelsText = ""
    @State private var remainingMinutes = 30
    @State private var priority = 2
    @State private var primaryAssigneeID:TeamEntityID?
    @State private var collaboratorIDs:Set<TeamEntityID> = []
    @State private var watcherIDs:Set<TeamEntityID> = []
    @State private var dependencySearch = ""
    @State private var baseline:FormState?
    @State private var saving = false
    @State private var error:String?
    @State private var confirmDiscard = false

    private var task:PlannerTask? { model.task(id:taskID) }
    private var projectID:Int64? { model.projectRecord(named:project)?.id }
    private var authorizationAllowed:Bool {
        projectID.map { model.can(.editTaskPlanning,projectID:$0) } ?? false
    }
    private var authorizationReason:String? {
        projectID.flatMap { model.authorizationReason(for:.editTaskPlanning,projectID:$0) }
    }
    private var canManageAssignments:Bool {
        projectID.map { model.can(.manageTaskAssignments,projectID:$0) } ?? false
    }
    private var assignmentDenialReason:String? {
        projectID.flatMap { model.authorizationReason(for:.manageTaskAssignments,projectID:$0) }
    }
    private var stages:[ProjectStage] { model.stages(in:project) }
    private var predecessorChoices:[PlannerTask] {
        guard let task else { return [] }
        let combined = model.availablePredecessors(for:task)+model.predecessors(of:task)
        var seen:Set<Int64> = []
        return combined.filter { seen.insert($0.id).inserted }.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
    private var visiblePredecessorChoices:[PlannerTask] {
        let ordered = predecessorChoices.sorted {
            if predecessorIDs.contains($0.id) != predecessorIDs.contains($1.id) {
                return predecessorIDs.contains($0.id)
            }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        let query = dependencySearch.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !query.isEmpty else { return ordered }
        return ordered.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                $0.result.localizedCaseInsensitiveContains(query)
        }
    }
    private var projectMemberships:[ProjectMembership] {
        guard let projectID = model.projectRecord(named:project)?.id else { return [] }
        return model.teamMemberships(in:projectID)
    }
    private var projectTeamMembers:[TeamMember] { model.teamMembers(in:project) }
    private var workTeamMembers:[TeamMember] {
        let permitted = Set(projectMemberships.filter { $0.role != .viewer }.map(\.memberID))
        return projectTeamMembers.filter { permitted.contains($0.id) }
    }
    private var originalTeamAssignment:TaskTeamAssignment {
        model.taskTeamAssignment(taskID:taskID)
    }
    private var hasStructuredTeamContext:Bool {
        let assignment = originalTeamAssignment
        return !projectTeamMembers.isEmpty || assignment.primaryAssigneeID != nil ||
            !assignment.collaboratorIDs.isEmpty || !assignment.watcherIDs.isEmpty
    }
    private var inactivePrimaryAssignee:TeamMember? {
        guard let primaryAssigneeID,
              let member = model.teamMember(id:primaryAssigneeID),!member.isActive else { return nil }
        return member
    }

    var body:some View {
        VStack(spacing:0) {
            sheetHeader
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(18)) {
                    if !authorizationAllowed,let authorizationReason {
                        Label(authorizationReason,systemImage:"lock.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    }
                    if didLoad { planEligibilityPreview }
                    workItemSection
                    stageSection
                    effortSection
                    scheduleSection
                    blockingSection
                    dependenciesSection
                    if let error {
                        Label(error,systemImage:"exclamationmark.triangle.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.red)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.red.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .textSelection(.enabled)
                    }
                }
                .padding(layout.scaled(22))
            }
            .disabled(saving || !authorizationAllowed)
            Divider()
            sheetActions
        }
        .frame(
            width:min(layout.scaled(720),max(layout.scaled(640),layout.viewport.width-layout.scaled(80))),
            height:min(layout.scaled(780),max(layout.scaled(570),layout.viewport.height-layout.scaled(80)))
        )
        .onAppear(perform:load)
        .onChange(of:formState) { _ in
            error = nil
            model.updateProjectEditorDirty(hasUnsavedChanges,editorID:editorID)
        }
        .onDisappear { model.projectEditorDidDisappear(editorID:editorID) }
        .interactiveDismissDisabled(hasUnsavedChanges || saving)
        .onExitCommand(perform:requestDismiss)
        .confirmationDialog("Закрыть без сохранения?",isPresented:$confirmDiscard,titleVisibility:.visible) {
            Button("Не сохранять",role:.destructive) { dismiss() }.disabled(saving)
            Button("Продолжить редактирование",role:.cancel) {}
        } message: {
            Text("Изменения организации, сроков и связей задачи не будут сохранены.")
        }
    }

    private var sheetHeader:some View {
        HStack(spacing:layout.scaled(13)) {
            IconTile(symbol:"calendar.badge.clock",tint:model.projectTint(named:project),size:44)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("Планирование задачи").plannerFont(size:19,weight:.bold)
                Text(task?.title ?? "Задача недоступна").plannerFont(size:11).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if let task,model.isPlanningPending(task:task) { ProgressView().controlSize(.small) }
            Button { requestDismiss() } label: {
                Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary).plannerFont(size:20)
            }
            .buttonStyle(.plain).accessibilityLabel("Закрыть планирование задачи").disabled(saving)
        }.padding(layout.scaled(22))
    }

    private var planEligibilityPreview:some View {
        let reasons = livePlanExclusionReasons
        return HStack(alignment:.top,spacing:layout.scaled(10)) {
            Image(systemName:reasons.isEmpty ? "checkmark.circle.fill" : "calendar.badge.exclamationmark")
                .plannerFont(size:13,weight:.semibold)
                .foregroundStyle(reasons.isEmpty ? Color.green : Color.orange)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(reasons.isEmpty ? "Можно добавить в план дня" : "Не попадёт в новый план дня")
                    .plannerFont(size:11,weight:.semibold)
                if reasons.isEmpty {
                    Text("Задача доступна планировщику с учётом текущих настроек.")
                        .plannerFont(size:9).foregroundStyle(.secondary)
                } else {
                    Text(reasons.joined(separator:" · "))
                        .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(2))
                }
            }
            Spacer(minLength:0)
        }
        .padding(layout.scaled(12)).frame(maxWidth:.infinity,alignment:.leading)
        .background(
            (reasons.isEmpty ? Color.green : Color.orange).opacity(0.06),
            in:RoundedRectangle(cornerRadius:layout.scaled(10))
        )
        .accessibilityElement(children:.combine)
    }

    private var livePlanExclusionReasons:[String] {
        guard let task else { return ["Задача недоступна"] }
        if task.status == "done" { return ["задача уже завершена"] }
        if task.status == "archived" { return ["задача находится в архиве"] }
        if task.parent_task_id == nil,!model.subtasks(of:task).isEmpty {
            return ["в план дня попадают незавершённые подзадачи"]
        }
        var reasons:[String] = []
        if isManuallyBlocked { reasons.append("ручная блокировка") }
        if includesStart,
           Calendar.current.compare(startDate,to:Date(),toGranularity:.day) == .orderedDescending {
            reasons.append("старт \(PlannerTheme.dateLabel(startDate,format:"d MMM"))")
        }
        switch details.state {
        case .backlog:reasons.append("состояние «Бэклог»")
        case .paused:reasons.append("рабочее состояние на паузе")
        case .automatic,.ready,.in_progress,.review,.testing:break
        }
        if details.schedule_mode == .milestone { reasons.append("это контрольная точка") }
        if let stage = selectedStage {
            switch stage.state {
            case .automatic,.active:break
            case .planned:reasons.append("этап ещё запланирован")
            case .paused:reasons.append("этап на паузе")
            case .completed:reasons.append("этап завершён")
            case .skipped:reasons.append("этап пропущен")
            }
        }
        let unfinished = predecessorIDs.compactMap { model.task(id:$0) }.filter { $0.status != "done" }
        if unfinished.count == 1 { reasons.append("ждёт «\(unfinished[0].title)»") }
        else if !unfinished.isEmpty { reasons.append("ждёт \(unfinished.count) связанных задач") }
        return reasons
    }

    @ViewBuilder private var primaryAssigneeField:some View {
        if !hasStructuredTeamContext {
            planningTextField(
                title:"Ответственный",placeholder:"Человек или команда",text:$details.assignee
            )
            .disabled(!canManageAssignments)
            .help(assignmentDenialReason ?? "Назначить ответственного")
        } else {
            planningPickerField("Основной исполнитель") {
                Picker("Основной исполнитель",selection:$primaryAssigneeID) {
                    Text("Не назначен").tag(TeamEntityID?.none)
                    ForEach(workTeamMembers) { member in
                        Text(teamMemberTitle(member)).tag(Optional(member.id))
                    }
                    if let inactivePrimaryAssignee {
                        Divider()
                        Text(teamMemberTitle(inactivePrimaryAssignee))
                            .tag(Optional(inactivePrimaryAssignee.id))
                            .disabled(true)
                    }
                }
                .pickerStyle(.menu).labelsHidden()
                .accessibilityLabel("Основной исполнитель")
                .accessibilityValue(primaryAssigneeID.flatMap { model.teamMember(id:$0) }
                    .map(teamMemberTitle) ?? "Не назначен")
                .accessibilityIdentifier("planner.memberPicker.primary")
                .disabled(!canManageAssignments)
                .help(assignmentDenialReason ?? "Назначить основного исполнителя")
                .onChange(of:primaryAssigneeID) { selected in
                    if let selected { collaboratorIDs.remove(selected) }
                }
                if let inactivePrimaryAssignee {
                    InactiveTeamAssignmentNotice(
                        member:inactivePrimaryAssignee,role:"Основной исполнитель",
                        identifier:"planner.memberPicker.primary.inactive.\(inactivePrimaryAssignee.id.storageValue)"
                    )
                }
            }
        }
    }
    private func multiMemberMenu(
        title:String,selection:Binding<Set<TeamEntityID>>,candidates:[TeamMember],identifier:String
    ) -> some View {
        let inactiveMembers = inactiveSelectedMembers(in:selection.wrappedValue)
        return VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Menu {
                if candidates.isEmpty && inactiveMembers.isEmpty {
                    Text("Нет доступных участников")
                } else {
                    ForEach(candidates) { member in
                        Button {
                            if selection.wrappedValue.contains(member.id) {
                                selection.wrappedValue.remove(member.id)
                            } else {
                                selection.wrappedValue.insert(member.id)
                            }
                        } label: {
                            Label(
                                teamMemberTitle(member),
                                systemImage:selection.wrappedValue.contains(member.id)
                                    ? "checkmark.circle.fill" : "circle"
                            )
                        }
                        .accessibilityValue(
                            selection.wrappedValue.contains(member.id) ? "Выбрано" : "Не выбрано"
                        )
                        .accessibilityIdentifier("\(identifier).member.\(member.id.storageValue)")
                    }
                    if !inactiveMembers.isEmpty {
                        Divider()
                        ForEach(inactiveMembers) { member in
                            Label(teamMemberTitle(member),systemImage:"archivebox")
                                .accessibilityLabel("\(member.displayName), деактивирован, только просмотр")
                        }
                    }
                }
            } label: {
                HStack(spacing:layout.scaled(8)) {
                    Text(selection.wrappedValue.isEmpty
                         ? "Не выбраны" : "Выбрано: \(selection.wrappedValue.count)")
                        .plannerFont(size:11)
                    Spacer(minLength:layout.scaled(8))
                    Image(systemName:"chevron.up.chevron.down")
                        .plannerFont(size:8,weight:.semibold).foregroundStyle(.secondary)
                }
                .padding(.horizontal,layout.scaled(10)).frame(minHeight:layout.scaled(32))
                .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(7)))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(7))
                    .strokeBorder(Color.primary.opacity(0.1)))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .disabled(!canManageAssignments)
            .help(assignmentDenialReason ?? title)
            .accessibilityLabel(title)
            .accessibilityValue(memberSelectionAccessibilityValue(selection.wrappedValue))
            .accessibilityHint(assignmentDenialReason ?? "Выбирает участников задачи")
            .accessibilityIdentifier(identifier)
            ForEach(inactiveMembers) { member in
                InactiveTeamAssignmentNotice(
                    member:member,role:title,
                    identifier:"\(identifier).inactive.\(member.id.storageValue)"
                )
            }
        }
    }
    private func teamMemberTitle(_ member:TeamMember) -> String {
        var parts = [member.displayName]
        if !member.jobTitle.isEmpty { parts.append(member.jobTitle) }
        if !member.isActive { parts.append("деактивирован") }
        return parts.joined(separator:" · ")
    }
    private func inactiveSelectedMembers(in identifiers:Set<TeamEntityID>) -> [TeamMember] {
        identifiers.compactMap { model.teamMember(id:$0) }.filter { !$0.isActive }.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }
    private func memberSelectionAccessibilityValue(_ identifiers:Set<TeamEntityID>) -> String {
        guard !identifiers.isEmpty else { return "Не выбраны" }
        let names = identifiers.compactMap { model.teamMember(id:$0) }.map(teamMemberTitle).sorted()
        return names.isEmpty ? "Выбрано: \(identifiers.count)" : names.joined(separator:", ")
    }

    private var workItemSection:some View {
        planningSection(symbol:"shippingbox",title:"Рабочий элемент",tint:.blue) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.top,spacing:layout.scaled(14)) {
                        planningPickerField("Тип") {
                            Picker("Тип работы",selection:$details.kind) {
                                ForEach(ProjectWorkItemKind.allCases) { kind in
                                    Label(workItemKindTitle(kind),systemImage:workItemKindSymbol(kind)).tag(kind)
                                }
                            }.pickerStyle(.menu).labelsHidden()
                        }
                        planningPickerField("Стадия процесса") {
                            Picker("Стадия процесса",selection:$details.state) {
                                ForEach(ProjectWorkflowState.allCases) { state in
                                    Label(workflowStateTitle(state),systemImage:workflowStateSymbol(state)).tag(state)
                                }
                            }.pickerStyle(.menu).labelsHidden()
                        }
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        planningPickerField("Тип") {
                            Picker("Тип работы",selection:$details.kind) {
                                ForEach(ProjectWorkItemKind.allCases) { kind in
                                    Label(workItemKindTitle(kind),systemImage:workItemKindSymbol(kind)).tag(kind)
                                }
                            }.pickerStyle(.menu).labelsHidden()
                        }
                        planningPickerField("Стадия процесса") {
                            Picker("Стадия процесса",selection:$details.state) {
                                ForEach(ProjectWorkflowState.allCases) { state in
                                    Label(workflowStateTitle(state),systemImage:workflowStateSymbol(state)).tag(state)
                                }
                            }.pickerStyle(.menu).labelsHidden()
                        }
                    }
                }
                if let task,task.status != "todo" {
                    Label(
                        task.status == "done"
                            ? "Задача уже завершена. Фактический статус имеет приоритет над рабочим состоянием."
                            : "Задача находится в архиве. Фактический статус имеет приоритет над рабочим состоянием.",
                        systemImage:task.status == "done" ? "checkmark.circle.fill" : "archivebox.fill"
                    )
                    .plannerFont(size:9,weight:.medium)
                    .foregroundStyle(task.status == "done" ? Color.green : Color.secondary)
                }
                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.top,spacing:layout.scaled(14)) {
                        primaryAssigneeField
                        planningPickerField("Story points") {
                            Picker("Story points",selection:$details.story_points) {
                                ForEach([0,1,2,3,5,8,13,20,40,100],id:\.self) { value in
                                    Text(value == 0 ? "Не указаны" : "\(value)").tag(value)
                                }
                            }.pickerStyle(.menu).labelsHidden()
                        }
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        primaryAssigneeField
                        planningPickerField("Story points") {
                            Picker("Story points",selection:$details.story_points) {
                                ForEach([0,1,2,3,5,8,13,20,40,100],id:\.self) { value in
                                    Text(value == 0 ? "Не указаны" : "\(value)").tag(value)
                                }
                            }.pickerStyle(.menu).labelsHidden()
                        }
                    }
                }
                if hasStructuredTeamContext {
                    ViewThatFits(in:.horizontal) {
                        HStack(alignment:.top,spacing:layout.scaled(14)) {
                            planningPickerField("Соисполнители") {
                                multiMemberMenu(
                                    title:"Соисполнители",selection:$collaboratorIDs,
                                    candidates:workTeamMembers.filter { $0.id != primaryAssigneeID },
                                    identifier:"planner.memberPicker.collaborators"
                                )
                            }
                            planningPickerField("Наблюдатели") {
                                multiMemberMenu(
                                    title:"Наблюдатели",selection:$watcherIDs,
                                    candidates:projectTeamMembers,
                                    identifier:"planner.memberPicker.watchers"
                                )
                            }
                        }
                        VStack(alignment:.leading,spacing:layout.scaled(12)) {
                            planningPickerField("Соисполнители") {
                                multiMemberMenu(
                                    title:"Соисполнители",selection:$collaboratorIDs,
                                    candidates:workTeamMembers.filter { $0.id != primaryAssigneeID },
                                    identifier:"planner.memberPicker.collaborators"
                                )
                            }
                            planningPickerField("Наблюдатели") {
                                multiMemberMenu(
                                    title:"Наблюдатели",selection:$watcherIDs,
                                    candidates:projectTeamMembers,
                                    identifier:"planner.memberPicker.watchers"
                                )
                            }
                        }
                    }
                    Text("Роли проекта определяют доступ. Исполнитель отвечает за результат; наблюдатели следят за изменениями.")
                        .plannerFont(size:9).foregroundStyle(.secondary)
                }
                VStack(alignment:.leading,spacing:layout.scaled(7)) {
                    HStack {
                        Text("Контекст и детали").plannerFont(size:10).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(details.description.unicodeScalars.count)/5000")
                            .plannerFont(size:8,weight:.medium).monospacedDigit().foregroundStyle(.secondary)
                    }
                    ZStack(alignment:.topLeading) {
                        if details.description.isEmpty {
                            Text("Опиши технический контекст, ограничения, ссылки или важные детали")
                                .plannerFont(size:11).foregroundStyle(.tertiary)
                                .padding(.horizontal,layout.scaled(11)).padding(.vertical,layout.scaled(9))
                                .allowsHitTesting(false)
                        }
                        TextEditor(text:$details.description)
                            .plannerFont(size:11).scrollContentBackground(.hidden)
                            .padding(.horizontal,layout.scaled(5)).padding(.vertical,layout.scaled(4))
                    }
                    .frame(height:layout.scaled(92)*textAreaHeightScale)
                    .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    .overlay(RoundedRectangle(cornerRadius:layout.scaled(9))
                        .strokeBorder(Color.primary.opacity(0.09)))
                }
                planningTextField(
                    title:"Метки",
                    placeholder:"frontend, api, release — через запятую",
                    text:$labelsText
                )
                if let detailsValidationMessage {
                    Label(detailsValidationMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                }
            }
        }
    }

    private var effortSection:some View {
        planningSection(symbol:"gauge.with.dots.needle.33percent",title:"Оценка и приоритет",tint:.purple) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(16)) {
                    VStack(alignment:.leading,spacing:layout.scaled(8)) {
                        Text("Осталось работы").plannerFont(size:10).foregroundStyle(.secondary)
                        Stepper(PlannerTheme.duration(remainingMinutes),value:$remainingMinutes,in:5...480,step:5)
                            .plannerFont(size:11,weight:.medium)
                    }
                    .frame(maxWidth:.infinity,alignment:.leading)
                    VStack(alignment:.leading,spacing:layout.scaled(8)) {
                        Text("Приоритет").plannerFont(size:10).foregroundStyle(.secondary)
                        Picker("Приоритет",selection:$priority) {
                            Text("Высокий").tag(1)
                            Text("Обычный").tag(2)
                            Text("Низкий").tag(3)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                    }
                    .frame(maxWidth:.infinity,alignment:.leading)
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    Stepper("Осталось: \(PlannerTheme.duration(remainingMinutes))",
                            value:$remainingMinutes,in:5...480,step:5)
                    Picker("Приоритет",selection:$priority) {
                        Text("Высокий").tag(1)
                        Text("Обычный").tag(2)
                        Text("Низкий").tag(3)
                    }.pickerStyle(.segmented)
                }
            }
            HStack(spacing:layout.scaled(6)) {
                ForEach([15,30,60,90,120,240],id:\.self) { value in
                    Button { remainingMinutes = value } label: {
                        Text(PlannerTheme.duration(value))
                            .plannerFont(size:9,weight:.medium)
                            .foregroundStyle(remainingMinutes == value ? Color.white : Color.secondary)
                            .padding(.horizontal,layout.scaled(9)).padding(.vertical,layout.scaled(6))
                            .background(remainingMinutes == value ? PlannerTheme.blue : Color.primary.opacity(0.05),
                                        in:Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Установить оставшееся время: \(PlannerTheme.duration(value))")
                    .accessibilityValue(remainingMinutes == value ? "Выбрано" : "Не выбрано")
                    .accessibilityAddTraits(remainingMinutes == value ? .isSelected : [])
                }
            }
        }
    }

    private func planningPickerField<Content:View>(
        _ title:String,@ViewBuilder content:()->Content
    ) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Text(title).plannerFont(size:10).foregroundStyle(.secondary)
            content().frame(maxWidth:.infinity,alignment:.leading)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private func planningTextField(title:String,placeholder:String,text:Binding<String>) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Text(title).plannerFont(size:10).foregroundStyle(.secondary)
            TextField(placeholder,text:text).textFieldStyle(.roundedBorder).plannerFont(size:11)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var stageSection:some View {
        planningSection(symbol:"square.stack.3d.up",title:"Этап",tint:.blue) {
            Picker("Этап проекта",selection:$stageID) {
                Text(inheritedParentStage.map { "Наследовать: \($0.name)" } ?? "Без этапа")
                    .tag(Int64?.none)
                ForEach(stages) { stage in
                    Text("\(stage.name) · \(stageStateTitle(effectiveProjectStageState(stage,tasks:stageTasks(stage),model:model)))")
                        .tag(Optional(stage.id))
                }
            }
            .labelsHidden().frame(maxWidth:.infinity)
            if let selectedStage {
                if stageID == nil,let task,let parent = model.parent(of:task),inheritedParentStage != nil {
                    Label("Этап наследуется от родительской задачи «\(parent.title)».",
                          systemImage:"arrow.triangle.branch")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
                }
                HStack(spacing:layout.scaled(8)) {
                    Circle().fill(projectStageTint(selectedStage))
                        .frame(width:layout.scaled(8),height:layout.scaled(8))
                    Text(stagePlanningSummary(selectedStage))
                        .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(2)
                }
                if let warning = selectedStageEligibilityWarning {
                    Label(warning,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                }
                if let warning = selectedStageDateWarning {
                    Label(warning,systemImage:"calendar.badge.exclamationmark")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                }
                if let warning = selectedStageWIPWarning {
                    Label(warning,systemImage:"gauge.with.dots.needle.67percent")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                }
            } else {
                Text(stages.isEmpty
                     ? "Сначала создай этап через «Управление этапами» или оставь задачу без этапа."
                     : "Без этапа задача останется в общем разделе проекта.")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            }
        }
    }

    private var scheduleSection:some View {
        planningSection(symbol:"calendar",title:"Сроки и отображение",tint:.purple) {
            VStack(spacing:layout.scaled(12)) {
                VStack(alignment:.leading,spacing:layout.scaled(7)) {
                    Text("Отображение на графике").plannerFont(size:10).foregroundStyle(.secondary)
                    Picker("Отображение на графике",selection:$details.schedule_mode) {
                        Text("Обычная задача").tag(ProjectScheduleMode.task)
                        Text("Контрольная точка").tag(ProjectScheduleMode.milestone)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .onChange(of:details.schedule_mode) { mode in
                        if mode == .milestone { includesStart = false }
                    }
                }
                HStack {
                    Toggle("Дата начала",isOn:$includesStart)
                        .disabled(details.schedule_mode == .milestone)
                    Spacer()
                    DatePicker("Начало",selection:$startDate,displayedComponents:.date)
                        .labelsHidden().disabled(!includesStart || details.schedule_mode == .milestone)
                }
                HStack {
                    Toggle("Срок / окончание",isOn:$includesDue)
                    Spacer()
                    DatePicker("Окончание",selection:$dueDate,displayedComponents:.date)
                        .labelsHidden().disabled(!includesDue)
                }
                if !scheduleValidationMessage.isEmpty {
                    Label(scheduleValidationMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                        .frame(maxWidth:.infinity,alignment:.leading)
                } else {
                    Text(scheduleExplanation).plannerFont(size:9).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
            }
        }
    }

    private var blockingSection:some View {
        planningSection(symbol:"lock",title:"Ручная блокировка",tint:.orange) {
            Toggle("Задача заблокирована вручную",isOn:$isManuallyBlocked)
            if isManuallyBlocked {
                TextField("Причина блокировки",text:$manualReason,axis:.vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...4)
                    .accessibilityHint("Опиши, что мешает продолжить работу")
                HStack {
                    Text(trimmedManualReason.isEmpty
                         ? "Причина обязательна." : "Причина будет видна прямо на графике.")
                        .foregroundStyle(trimmedManualReason.isEmpty ? Color.orange : Color.secondary)
                    Spacer()
                    Text("\(trimmedManualReason.unicodeScalars.count)/600").foregroundStyle(.secondary)
                }.plannerFont(size:9)
            }
        }
    }

    private var dependenciesSection:some View {
        planningSection(symbol:"link",title:"Зависимости",tint:.teal) {
            if predecessorChoices.isEmpty {
                Text("Нет других задач, которые можно назначить предшественниками.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
            } else {
                TextField("Найти задачу",text:$dependencySearch)
                    .textFieldStyle(.roundedBorder).plannerFont(size:11)
                if visiblePredecessorChoices.isEmpty {
                    Text("По этому запросу задач не найдено.")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(visiblePredecessorChoices) { predecessor in
                            Toggle(isOn:predecessorBinding(predecessor.id)) {
                                HStack(spacing:layout.scaled(9)) {
                                    Image(systemName:predecessor.status == "done" ? "checkmark.circle.fill" : "circle.dotted")
                                        .foregroundStyle(predecessor.status == "done" ? Color.green : Color.orange)
                                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                                        Text(predecessor.title).plannerFont(size:10,weight:.medium).lineLimit(2)
                                        Text(predecessorStatus(predecessor)).plannerFont(size:8).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            .padding(.vertical,layout.scaled(8))
                            .frame(maxWidth:.infinity,alignment:.leading)
                            if predecessor.id != visiblePredecessorChoices.last?.id { Divider() }
                        }
                    }
                }
                .frame(maxHeight:layout.scaled(250))
            }
            if let conflict = dependencyDateConflict {
                HStack(alignment:.top,spacing:layout.scaled(10)) {
                    Image(systemName:"calendar.badge.exclamationmark")
                        .plannerFont(size:12,weight:.semibold).foregroundStyle(.orange)
                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                        Text("Сроки противоречат зависимости")
                            .plannerFont(size:10,weight:.semibold)
                        Text(conflict.message)
                            .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(2))
                    }
                    Spacer(minLength:layout.scaled(8))
                    Button("Согласовать даты") { alignScheduleWithDependencies(conflict.latestPredecessorEnd) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.orange.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            }
            if let preview = liveBlockedPreview {
                Label(preview,systemImage:"lock.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                    .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    .accessibilityLabel("После сохранения задача будет заблокирована. \(preview)")
            } else {
                Label("После сохранения задача не будет заблокирована",systemImage:"checkmark.shield.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.green)
                    .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.green.opacity(0.055),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            }
            if successorTasks.isEmpty {
                Text("Последующих задач нет.")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            } else {
                VStack(alignment:.leading,spacing:layout.scaled(6)) {
                    Text("Следующие задачи").plannerFont(size:10,weight:.semibold)
                    ForEach(successorTasks) { successor in
                        Label(successor.title,systemImage:"arrow.right.circle")
                            .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.top,layout.scaled(4))
            }
        }
    }

    private var sheetActions:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(10)) {
                Text("Изменения применяются ко всему проектному плану")
                    .plannerFont(size:9).foregroundStyle(.secondary)
                Spacer(minLength:layout.scaled(10))
                planningActionButtons
            }
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                Text("Изменения применяются ко всему проектному плану")
                    .plannerFont(size:9).foregroundStyle(.secondary)
                HStack { Spacer(minLength:0); planningActionButtons }
            }
        }
        .padding(layout.scaled(18))
    }

    private var planningActionButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button(role:.cancel,action:requestDismiss) {
                ZStack {
                    Text("Сохранить планирование").hidden()
                    Text("Отмена")
                }
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction).disabled(saving)

            Button(action:save) {
                ZStack {
                    Text("Сохранить планирование").hidden()
                    if saving {
                        HStack(spacing:layout.scaled(7)) {
                            ProgressView().controlSize(.small)
                            Text("Сохраняю…")
                        }
                    } else {
                        Text("Сохранить планирование")
                    }
                }
                .lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction)
            .disabled(!canSave)
            .help(authorizationReason ?? "Сохранить планирование")
            .accessibilityLabel(saving ? "Сохраняю планирование" : "Сохранить планирование")
            .accessibilityHint(authorizationReason ?? "Сохраняет сроки, зависимости и параметры задачи")
        }
    }

    private func planningSection<Content:View>(symbol:String,title:String,tint:Color,
                                               @ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            HStack(spacing:layout.scaled(9)) {
                IconTile(symbol:symbol,tint:tint,size:30)
                Text(title).plannerFont(size:13,weight:.semibold)
            }
            content()
        }
        .padding(layout.scaled(15)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(13)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(13)).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func predecessorBinding(_ id:Int64) -> Binding<Bool> {
        Binding(
            get:{ predecessorIDs.contains(id) },
            set:{ selected in
                if selected { predecessorIDs.insert(id) }
                else { predecessorIDs.remove(id) }
            }
        )
    }
    private var successorTasks:[PlannerTask] {
        guard let task else { return [] }
        return model.successors(of:task).sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
    private var dependencyDateConflict:(message:String,latestPredecessorEnd:Date)? {
        let selected = predecessorIDs.compactMap { id in
            predecessorChoices.first(where:{ $0.id == id })
        }
        let predecessorEnds = selected.compactMap { predecessor -> Date? in
            if let due = canonicalProjectDate(predecessor.due_date) { return due }
            return canonicalProjectDate(model.planning(for:predecessor)?.start_date ?? "")
        }
        guard let latest = predecessorEnds.max() else { return nil }
        let taskAnchor:Date?
        if includesStart,details.schedule_mode != .milestone { taskAnchor = startDate }
        else if includesDue { taskAnchor = dueDate }
        else { taskAnchor = nil }
        guard let taskAnchor,
              Calendar.current.compare(taskAnchor,to:latest,toGranularity:.day) == .orderedAscending else { return nil }
        let date = PlannerTheme.dateLabel(latest,format:"d MMM yyyy")
        return (
            "Работа запланирована раньше окончания предшественника (\(date)). График покажет обратную связь.",
            latest
        )
    }
    private func alignScheduleWithDependencies(_ date:Date) {
        if details.schedule_mode == .milestone {
            includesDue = true
            dueDate = date
            return
        }
        includesStart = true
        startDate = date
        if includesDue,
           Calendar.current.compare(dueDate,to:date,toGranularity:.day) == .orderedAscending {
            dueDate = date
        }
    }
    private var selectedStage:ProjectStage? {
        if let stageID { return stages.first { $0.id == stageID } }
        return inheritedParentStage
    }
    private var inheritedParentStage:ProjectStage? {
        guard let task,let parent = model.parent(of:task),
              let stageID = model.effectiveStageID(for:parent) else { return nil }
        return stages.first { $0.id == stageID }
    }
    private func stageTasks(_ stage:ProjectStage) -> [PlannerTask] {
        let projectTasks = model.projectPlanning(named:project)?.tasks ?? []
        return projectTasks.filter { model.effectiveStageID(for:$0) == stage.id }
    }
    private func stagePlanningSummary(_ stage:ProjectStage) -> String {
        var parts = [stageStateTitle(effectiveProjectStageState(stage,tasks:stageTasks(stage),model:model))]
        let typedOwner = model.stageTeamOwner(stageID:stage.id)
        if let typedOwner {
            parts.append(
                "ответственный: \(typedOwner.displayName)\(typedOwner.isActive ? "" : " (деактивирован)")"
            )
        } else if !model.hasTeamAssignmentHistory(
            targetKind:.stage,targetID:stage.id,responsibilities:[.stageOwner]
        ),!stage.owner.isEmpty {
            parts.append("ответственный: \(stage.owner)")
        }
        if !stage.planned_start_date.isEmpty || !stage.planned_end_date.isEmpty {
            parts.append("план \(stagePlannedPeriodText(stage))")
        }
        if stage.wip_limit > 0 { parts.append("WIP до \(stage.wip_limit)") }
        return parts.joined(separator:" · ")
    }
    private var selectedStageDateWarning:String? {
        guard let stage = selectedStage else { return nil }
        let taskStart = includesStart && details.schedule_mode != .milestone ? PlannerClock.day(startDate) : ""
        let taskEnd = includesDue ? PlannerClock.day(dueDate) : ""
        if !stage.planned_start_date.isEmpty,!taskStart.isEmpty,taskStart < stage.planned_start_date {
            return "Задача начинается раньше планового периода этапа."
        }
        if !stage.planned_end_date.isEmpty,!taskEnd.isEmpty,taskEnd > stage.planned_end_date {
            return "Задача заканчивается позже планового периода этапа."
        }
        return nil
    }
    private var selectedStageEligibilityWarning:String? {
        guard let state = selectedStage?.state else { return nil }
        switch state {
        case .automatic,.active:
            return nil
        case .planned:
            return "Этап ещё запланирован: задача не попадёт в новый план дня до его активации."
        case .paused:
            return "Этап на паузе: задача не попадёт в новый план дня до возобновления работы."
        case .completed:
            return "Этап уже завершён: задача не попадёт в новый план дня. Проверь выбор этапа."
        case .skipped:
            return "Этап пропущен: задача не попадёт в новый план дня. Проверь выбор этапа."
        }
    }
    private var selectedStageWIPWarning:String? {
        guard let stage = selectedStage,stage.wip_limit > 0,task?.status == "todo" else { return nil }
        let countsTowardWIP:Bool
        switch details.state {
        case .automatic,.in_progress,.review,.testing:countsTowardWIP = true
        case .backlog,.ready,.paused:countsTowardWIP = false
        }
        guard countsTowardWIP else { return nil }
        let existing = stageTasks(stage)
            .filter { $0.id != taskID && projectTaskCountsTowardWIP($0,model:model) }
            .count
        guard existing+1 > stage.wip_limit else { return nil }
        return "WIP-лимит этапа будет превышен: \(existing+1) из \(stage.wip_limit)."
    }

    private var parsedLabels:[String] {
        labelsText
            .components(separatedBy:CharacterSet(charactersIn:",;\n"))
            .map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
    private var detailsForSaving:TaskPlanningDetailsInput {
        var value = details
        value.labels = parsedLabels
        return value
    }
    private var teamAssignmentForSaving:TaskTeamAssignment {
        TaskTeamAssignment(
            primaryAssigneeID:primaryAssigneeID,
            collaboratorIDs:collaboratorIDs.filter { $0 != primaryAssigneeID }.sorted(),
            watcherIDs:watcherIDs.sorted()
        )
    }
    private var detailsValidationMessage:String? {
        do {
            _ = try detailsForSaving.validated()
            return nil
        } catch {
            return error.localizedDescription
        }
    }
    private var formState:FormState {
        FormState(
            stageID:stageID,
            startDate:includesStart && details.schedule_mode != .milestone
                ? PlannerClock.day(startDate) : "",
            dueDate:includesDue ? PlannerClock.day(dueDate) : "",
            manualBlockReason:isManuallyBlocked ? trimmedManualReason : "",
            predecessorIDs:predecessorIDs.sorted(),
            details:detailsForSaving,
            remainingMinutes:remainingMinutes,
            priority:priority,
            teamAssignment:teamAssignmentForSaving
        )
    }
    private var hasUnsavedChanges:Bool {
        guard didLoad,let baseline else { return false }
        return baseline != formState
    }

    private func load() {
        guard !didLoad,let task else { return }
        let planning = model.planning(for:task)
        var loadedDetails = planning?.detailsInput ?? TaskPlanningDetailsInput()
        if loadedDetails.schedule_mode == .automatic { loadedDetails.schedule_mode = .task }
        let loadedStageID = planning?.stage_id
        let loadedStart = canonicalProjectDate(planning?.start_date ?? "")
        let loadedDue = canonicalProjectDate(planning?.due_date ?? task.due_date)
        let reason = planning?.manual_block_reason ?? ""
        let loadedPredecessors = (planning?.predecessor_ids ?? model.predecessors(of:task).map(\.id)).sorted()

        stageID = loadedStageID
        includesStart = loadedStart != nil && loadedDetails.schedule_mode != .milestone
        if let loadedStart { startDate = loadedStart }
        includesDue = loadedDue != nil
        if let loadedDue { dueDate = loadedDue }
        isManuallyBlocked = !reason.isEmpty
        manualReason = reason
        predecessorIDs = Set(loadedPredecessors)
        details = loadedDetails
        let loadedTeam = model.taskTeamAssignment(taskID:task.id)
        primaryAssigneeID = loadedTeam.primaryAssigneeID
        collaboratorIDs = Set(loadedTeam.collaboratorIDs)
        watcherIDs = Set(loadedTeam.watcherIDs)
        labelsText = loadedDetails.labels.joined(separator:", ")
        remainingMinutes = task.minutes
        priority = task.priority
        baseline = FormState(
            stageID:loadedStageID,
            startDate:loadedStart != nil && loadedDetails.schedule_mode != .milestone
                ? PlannerClock.day(loadedStart!) : "",
            dueDate:loadedDue.map(PlannerClock.day) ?? "",
            manualBlockReason:reason.trimmingCharacters(in:.whitespacesAndNewlines),
            predecessorIDs:loadedPredecessors,
            details:loadedDetails,
            remainingMinutes:task.minutes,
            priority:task.priority,
            teamAssignment:loadedTeam
        )
        didLoad = true
        model.updateProjectEditorDirty(false,editorID:editorID)
    }

    private func save() {
        guard let task,canSave,!saving else { return }
        let snapshot = formState
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                _ = try await model.saveTaskPlanning(
                    task,stageID:snapshot.stageID,startDate:snapshot.startDate,dueDate:snapshot.dueDate,
                    manualBlockReason:snapshot.manualBlockReason,
                    predecessorIDs:snapshot.predecessorIDs,details:snapshot.details,
                    remainingMinutes:snapshot.remainingMinutes,priority:snapshot.priority,
                    teamAssignment:hasStructuredTeamContext ? snapshot.teamAssignment : nil
                )
                baseline = snapshot
                model.updateProjectEditorDirty(false,editorID:editorID)
                dismiss()
            } catch is CancellationError {
                self.error = "Сохранение отменено из-за изменения хранилища. Планирование оставлено в редакторе."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
    private func requestDismiss() {
        guard !saving else { return }
        if hasUnsavedChanges { confirmDiscard = true }
        else { dismiss() }
    }

    private var scheduleValidationMessage:String {
        if details.schedule_mode == .milestone && !includesDue {
            return "Для контрольной точки укажи дату."
        }
        if includesStart && !includesDue { return "Для интервала укажи дату окончания." }
        if includesStart && includesDue && Calendar.current.compare(startDate,to:dueDate,toGranularity:.day) == .orderedDescending {
            return "Начало не может быть позже окончания."
        }
        return ""
    }
    private var scheduleExplanation:String {
        if details.schedule_mode == .milestone {
            return "Контрольная точка — отдельное событие без длительности."
        }
        if includesStart && includesDue { return "На графике задача будет показана полосой от начала до окончания." }
        if includesDue && details.schedule_mode == .task {
            return "Обычный срок будет показан компактной полосой, а не контрольной точкой."
        }
        if includesDue { return "В автоматическом режиме срок без начала показан как контрольная точка для совместимости." }
        return "Без дат задача останется в этапе, но не займёт место на календаре."
    }
    private var canSave:Bool {
        guard let task else { return false }
        let reason = trimmedManualReason
        return didLoad && authorizationAllowed && hasUnsavedChanges && !saving && model.canMutatePlanning(
            project:project,taskIDs:Set([task.id]).union(predecessorIDs)
        ) &&
            !model.isPlanningPending(task:task) && scheduleValidationMessage.isEmpty &&
            detailsValidationMessage == nil &&
            (!isManuallyBlocked || (!reason.isEmpty && reason.unicodeScalars.count <= 600))
    }
    private func predecessorStatus(_ predecessor:PlannerTask) -> String {
        if predecessor.status == "done" { return "Завершена — не блокирует" }
        if predecessor.status == "archived" { return "В архиве и не завершена — блокирует" }
        return "Не завершена — блокирует"
    }
    private var liveBlockedPreview:String? {
        let reason = isManuallyBlocked ? trimmedManualReason : ""
        let unfinishedIDs = predecessorChoices.filter {
            predecessorIDs.contains($0.id) && $0.status != "done"
        }.map(\.id)
        let dependencyText = dependencyBlockSummary(unfinishedIDs,model:model)
        if reason.isEmpty { return dependencyText.isEmpty ? nil : dependencyText }
        return dependencyText.isEmpty ? "Ручная блокировка: \(reason)" : "\(reason) · \(dependencyText)"
    }
    private var trimmedManualReason:String {
        manualReason.trimmingCharacters(in:.whitespacesAndNewlines)
    }
}

private struct ProjectScopeCard:View {
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let scope:ProjectTaskScope
    let count:Int
    let isSelected:Bool
    let tint:Color
    let action:()->Void

    var body:some View {
        Button(action:action) {
            PlannerCard(padding:15) {
                HStack(spacing:layout.scaled(11)) {
                    Image(systemName:symbol).plannerFont(size:17,weight:.medium).foregroundStyle(tint)
                        .frame(width:layout.scaled(34),height:layout.scaled(34))
                        .background(tint.opacity(0.1),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
                        .accessibilityHidden(true)
                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                        HStack(spacing:layout.scaled(6)) {
                            Text(scope.rawValue).plannerFont(size:12,weight:.semibold)
                                .lineLimit(1).layoutPriority(1)
                            Text("\(count)").plannerFont(size:11,weight:.semibold).foregroundStyle(tint).fixedSize()
                        }
                        Text(caption).plannerFont(size:9).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength:0)
                    if isSelected && differentiateWithoutColor {
                        Image(systemName:"checkmark.circle.fill")
                            .plannerFont(size:14,weight:.semibold).foregroundStyle(tint)
                            .accessibilityHidden(true)
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(21),style:.continuous)
                .strokeBorder(isSelected ? tint.opacity(0.75) : Color.clear,lineWidth:layout.scaled(1.5)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(scope.rawValue): \(count)")
        .accessibilityValue(isSelected ? "Выбрано" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var symbol:String {
        switch scope {
        case .all:return "list.bullet.rectangle"
        case .active:return "circle.dotted"
        case .completed:return "checkmark.circle.fill"
        case .withoutDeadline:return "calendar.badge.exclamationmark"
        case .invalidDeadline:return "exclamationmark.triangle.fill"
        }
    }
    private var caption:String {
        switch scope {
        case .all:return "текущие задачи"
        case .active:return "ожидают выполнения"
        case .completed:return "готовые задачи"
        case .withoutDeadline:return "задачи без даты"
        case .invalidDeadline:return "некорректные сроки"
        }
    }
}

enum ProjectTimelineZoom:String,CaseIterable,Identifiable,Sendable {
    case days = "Дни"
    case weeks = "Недели"
    case months = "Месяцы"
    var id:String { rawValue }
}

struct ProjectTimelineSegment:Identifiable,Equatable,Sendable {
    let startDay:String
    let endDay:String
    let startOffset:Int
    let dayCount:Int
    var id:String { startDay }
    var endOffsetExclusive:Int { startOffset+dayCount }
}

struct ProjectTimelineWindow:Equatable,Sendable {
    let zoom:ProjectTimelineZoom
    let today:String
    let startDay:String
    let endDay:String
    let dayCount:Int
    let validDueDates:[String]
    let segments:[ProjectTimelineSegment]

    init?(dueDates:[String],today:String,zoom:ProjectTimelineZoom) {
        guard let todayDate = Self.parseDay(today) else { return nil }
        let validDueDates = Array(Set(dueDates.filter { Self.parseDay($0) != nil })).sorted()
        let dueDateValues = validDueDates.compactMap(Self.parseDay)
        let rawStart = ([todayDate]+dueDateValues).min() ?? todayDate
        let rawEnd = ([todayDate]+dueDateValues).max() ?? todayDate
        let calendar = Self.calendar
        guard let rawDifference = calendar.dateComponents([.day],from:rawStart,to:rawEnd).day,
              rawDifference >= 0,
              rawDifference+1 <= Self.maximumDayCount(for:zoom) else { return nil }
        let start:Date
        let end:Date

        switch zoom {
        case .days:
            start = rawStart
            guard let minimumEnd = calendar.date(byAdding:.day,value:13,to:start) else { return nil }
            end = max(rawEnd,minimumEnd)
        case .weeks:
            guard let weekStart = Self.startOfWeek(containing:rawStart),
                  let naturalEnd = Self.endOfWeek(containing:rawEnd),
                  let minimumEnd = calendar.date(byAdding:.day,value:34,to:weekStart) else { return nil }
            start = weekStart
            end = max(naturalEnd,minimumEnd)
        case .months:
            guard let monthStart = Self.startOfMonth(containing:rawStart),
                  let naturalEnd = Self.endOfMonth(containing:rawEnd),
                  let sixthMonth = calendar.date(byAdding:.month,value:5,to:monthStart),
                  let minimumEnd = Self.endOfMonth(containing:sixthMonth) else { return nil }
            start = monthStart
            end = max(naturalEnd,minimumEnd)
        }

        guard let difference = calendar.dateComponents([.day],from:start,to:end).day,
              difference >= 0,
              difference+1 <= Self.maximumDayCount(for:zoom) else { return nil }
        let startDay = Self.dayString(start)
        let endDay = Self.dayString(end)
        guard Self.parseDay(startDay) == start,
              Self.parseDay(endDay) == end,
              let segments = Self.makeSegments(start:start,end:end,zoom:zoom),
              !segments.isEmpty else { return nil }
        let dayCount = difference+1
        guard segments.reduce(0,{ $0+$1.dayCount }) == dayCount else { return nil }

        self.zoom = zoom
        self.today = today
        self.startDay = startDay
        self.endDay = endDay
        self.dayCount = dayCount
        self.validDueDates = validDueDates
        self.segments = segments
    }

    func dayOffset(for value:String) -> Int? {
        guard let start = Self.parseDay(startDay),let date = Self.parseDay(value),
              let offset = Self.calendar.dateComponents([.day],from:start,to:date).day,
              (0..<dayCount).contains(offset) else { return nil }
        return offset
    }

    func normalizedX(forDueDate value:String) -> Double? {
        guard let offset = dayOffset(for:value) else { return nil }
        return (Double(offset)+0.5)/Double(dayCount)
    }

    static func parseDay(_ value:String) -> Date? {
        guard (try? Validation.day(value)) == value else { return nil }
        let parts = value.split(separator:"-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from:DateComponents(
            timeZone:calendar.timeZone,
            year:parts[0],month:parts[1],day:parts[2],hour:12
        ))
    }

    private static var calendar:Calendar {
        var value = Calendar(identifier:.gregorian)
        value.locale = Locale(identifier:"en_US_POSIX")
        value.timeZone = TimeZone(secondsFromGMT:0)!
        value.firstWeekday = 2
        value.minimumDaysInFirstWeek = 4
        return value
    }

    private static func maximumDayCount(for zoom:ProjectTimelineZoom) -> Int {
        switch zoom {
        case .days:return 366
        case .weeks:return 1_830
        case .months:return 7_320
        }
    }

    private static func dayString(_ date:Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from:date)
    }

    private static func startOfWeek(containing date:Date) -> Date? {
        let weekday = calendar.component(.weekday,from:date)
        let distance = (weekday-calendar.firstWeekday+7)%7
        return calendar.date(byAdding:.day,value:-distance,to:date)
    }

    private static func endOfWeek(containing date:Date) -> Date? {
        guard let start = startOfWeek(containing:date) else { return nil }
        return calendar.date(byAdding:.day,value:6,to:start)
    }

    private static func startOfMonth(containing date:Date) -> Date? {
        let components = calendar.dateComponents([.year,.month],from:date)
        return calendar.date(from:DateComponents(
            timeZone:calendar.timeZone,
            year:components.year,month:components.month,day:1,hour:12
        ))
    }

    private static func endOfMonth(containing date:Date) -> Date? {
        guard let start = startOfMonth(containing:date),
              let next = calendar.date(byAdding:.month,value:1,to:start) else { return nil }
        return calendar.date(byAdding:.day,value:-1,to:next)
    }

    private static func makeSegments(start:Date,end:Date,zoom:ProjectTimelineZoom) -> [ProjectTimelineSegment]? {
        var result:[ProjectTimelineSegment] = []
        var cursor = start
        var offset = 0
        while cursor <= end {
            let naturalEnd:Date
            switch zoom {
            case .days:
                naturalEnd = cursor
            case .weeks:
                guard let value = endOfWeek(containing:cursor) else { return nil }
                naturalEnd = value
            case .months:
                guard let value = endOfMonth(containing:cursor) else { return nil }
                naturalEnd = value
            }
            let segmentEnd = min(naturalEnd,end)
            guard let distance = calendar.dateComponents([.day],from:cursor,to:segmentEnd).day else { return nil }
            let count = distance+1
            result.append(ProjectTimelineSegment(
                startDay:dayString(cursor),
                endDay:dayString(segmentEnd),
                startOffset:offset,
                dayCount:count
            ))
            offset += count
            if segmentEnd == end { break }
            guard let next = calendar.date(byAdding:.day,value:1,to:segmentEnd),next > cursor else { return nil }
            cursor = next
        }
        return result
    }
}

enum ProjectDeadlineBucket:Int,CaseIterable,Identifiable {
    case past, today, soon, later, withoutDeadline, invalidDeadline
    var id:Int { rawValue }
    var title:String {
        switch self {
        case .past:return "До сегодня"
        case .today:return "Сегодня"
        case .soon:return "7 дней"
        case .later:return "Позже"
        case .withoutDeadline:return "Без срока"
        case .invalidDeadline:return "Проверить дату"
        }
    }
}

@MainActor private struct ProjectDeadlineBoard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let tasks:[PlannerTask]
    let today:String
    let project:String
    let zoom:ProjectTimelineZoom
    let onPlanTask:(PlannerTask)->Void
    let onRenameStage:(ProjectStage)->Void
    let onDeleteStage:(ProjectStage)->Void

    var body:some View {
        VStack(spacing:0) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:layout.scaled(18)) {
                    ProjectTimelineLegendItem(symbol:"minus",title:"Диапазон этапа",tint:.purple)
                    ProjectTimelineLegendItem(symbol:"capsule.fill",title:"Интервал задачи",tint:.blue)
                    ProjectTimelineLegendItem(symbol:"diamond.fill",title:"Контрольная точка",tint:.blue)
                    ProjectTimelineLegendItem(symbol:"link",title:"Зависимость",tint:.teal)
                    ProjectTimelineLegendItem(symbol:"lock.fill",title:"Заблокировано",tint:.orange)
                    Spacer(minLength:0)
                    Text("Удерживай полосу или точку, затем тяни по горизонтали")
                        .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
                }
                .padding(.horizontal,layout.scaled(18)).padding(.vertical,layout.scaled(12))
            }
            .background(Color.primary.opacity(0.012))
            Divider()
            if tasks.isEmpty {
                HStack(spacing:layout.scaled(12)) {
                    IconTile(symbol:"square.stack.3d.up",tint:model.projectTint(named:project),size:34)
                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                        Text(model.stages(in:project).isEmpty ? "План пока пуст" : "В выбранном представлении нет задач")
                            .plannerFont(size:12,weight:.semibold)
                        Text(model.stages(in:project).isEmpty
                             ? "Создай первый этап или добавь задачу — календарь сформируется автоматически."
                             : "Пустые этапы сохранены ниже; выбери другой фильтр, чтобы увидеть задачи.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                    }
                }
                .padding(layout.scaled(18)).frame(maxWidth:.infinity,alignment:.leading)
            }
            // A single ordered row model drives the label column and calendar
            // surface. This keeps stage bands, tasks and grid lines aligned at
            // every window size, including fullscreen.
            ProjectTimelineTable(
                tasks:tasks,
                today:today,
                project:project,
                zoom:zoom,
                onPlanTask:onPlanTask,
                onRenameStage:onRenameStage,
                onDeleteStage:onDeleteStage
            )
        }
    }
}

private struct ProjectTimelineLegendItem:View {
    @Environment(\.plannerLayout) private var layout
    let symbol:String
    let title:String
    let tint:Color
    var body:some View {
        Label {
            Text(title).plannerFont(size:9.5,weight:.medium).foregroundStyle(.secondary)
        } icon: {
            Image(systemName:symbol).plannerFont(size:9.5,weight:.semibold).foregroundStyle(tint)
        }
        .fixedSize().accessibilityElement(children:.combine)
    }
}

private enum ProjectTimelineBoardRowContent {
    case stage(ProjectStage,summaryTasks:[PlannerTask],index:Int,total:Int)
    case unassigned(tasks:[PlannerTask])
    case task(PlannerTask)
}

private struct ProjectTimelineBoardRow:Identifiable {
    let id:String
    let content:ProjectTimelineBoardRowContent
    var task:PlannerTask? {
        if case .task(let task) = content { return task }
        return nil
    }
    var isSection:Bool {
        switch content {
        case .stage,.unassigned:return true
        case .task:return false
        }
    }
}

private struct PositionedProjectTimelineRow:Identifiable {
    let row:ProjectTimelineBoardRow
    let top:CGFloat
    let height:CGFloat
    var id:String { row.id }
    var centerY:CGFloat { top+height/2 }
}

@MainActor private struct ProjectTimelineTable:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @ScaledMetric(relativeTo:.body) private var timelineTextScale:CGFloat = 1
    let tasks:[PlannerTask]
    let today:String
    let project:String
    let zoom:ProjectTimelineZoom
    let onPlanTask:(PlannerTask)->Void
    let onRenameStage:(ProjectStage)->Void
    let onDeleteStage:(ProjectStage)->Void

    private var rows:[ProjectTimelineBoardRow] {
        let stages = model.stages(in:project)
        let projectTasks = projectTimelineEligibleTasks(model.projectPlanning(named:project)?.tasks ?? tasks)
        let eligibleIDs = Set(projectTasks.map(\.id))
        let visibleTasks = tasks.filter { eligibleIDs.contains($0.id) }
        var result:[ProjectTimelineBoardRow] = []
        for (index,stage) in stages.enumerated() {
            let visibleStageTasks = visibleTasks.filter { model.effectiveStageID(for:$0) == stage.id }
            let summaryTasks = projectTasks.filter { model.effectiveStageID(for:$0) == stage.id }
            result.append(ProjectTimelineBoardRow(
                id:"stage-\(stage.id)",
                content:.stage(stage,summaryTasks:summaryTasks,index:index,total:stages.count)
            ))
            result.append(contentsOf:visibleStageTasks.map {
                ProjectTimelineBoardRow(id:"task-\($0.id)",content:.task($0))
            })
        }
        let stageIDs = Set(stages.map(\.id))
        let unassigned = visibleTasks.filter { task in
            guard let stageID = model.effectiveStageID(for:task) else { return true }
            return !stageIDs.contains(stageID)
        }
        if !unassigned.isEmpty {
            result.append(ProjectTimelineBoardRow(
                id:"unassigned",
                content:.unassigned(tasks:unassigned)
            ))
            result.append(contentsOf:unassigned.map {
                ProjectTimelineBoardRow(id:"task-\($0.id)",content:.task($0))
            })
        }
        return result
    }

    private var calendarDates:[String] {
        let allProjectTasks = projectTimelineEligibleTasks(model.projectPlanning(named:project)?.tasks ?? tasks)
        let taskDates = allProjectTasks.flatMap { task in
            [task.due_date,model.planning(for:task)?.start_date ?? ""]
        }
        let stageDates = model.stages(in:project).flatMap { [$0.planned_start_date,$0.planned_end_date] }
        return taskDates+stageDates
    }

    var body:some View {
        let checkboxWidth = min(layout.scaled(46),56)
        let actionWidth = min(layout.scaled(44),54)
        let headerHeight = layout.scaled(64)*timelineTextScale
        let rowHeight = layout.scaled(66)*timelineTextScale
        let sectionHeight = layout.scaled(74)*timelineTextScale
        let positionedRows = positioned(rows:rows,headerHeight:headerHeight,rowHeight:rowHeight,sectionHeight:sectionHeight)
        let totalHeight = positionedRows.last.map { $0.top+$0.height } ?? headerHeight
        if let window = ProjectTimelineWindow(dueDates:calendarDates,today:today,zoom:zoom) {
            GeometryReader { geometry in
                let labelWidth = min(min(layout.scaled(360),430),max(250,geometry.size.width*0.45))
                let viewportWidth = max(1,geometry.size.width-labelWidth-1)
                let edgeInset = layout.scaled(50)
                let calendarViewportWidth = max(1,viewportWidth-edgeInset*2)
                let naturalDayWidth = baseDayWidth
                let dayWidth = max(naturalDayWidth,calendarViewportWidth/CGFloat(window.dayCount))
                let calendarWidth = CGFloat(window.dayCount)*dayWidth
                let timelineWidth = calendarWidth+edgeInset*2
                let todayAnchorID = "project-timeline-today-\(zoom.rawValue)-\(window.startDay)-\(window.endDay)"
                HStack(alignment:.top,spacing:0) {
                    VStack(spacing:0) {
                        HStack(spacing:layout.scaled(8)) {
                            Image(systemName:"list.bullet").plannerFont(size:11,weight:.semibold)
                                .accessibilityHidden(true)
                            Text("Задачи").plannerFont(size:11,weight:.semibold)
                            Spacer(minLength:0)
                            Text("\(tasks.count)").plannerFont(size:10,weight:.semibold).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal,layout.scaled(12))
                        .frame(height:headerHeight)
                        .background(Color.primary.opacity(0.015))
                        .overlay(alignment:.bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height:1) }
                        ForEach(Array(positionedRows.enumerated()),id:\.element.id) { displayIndex,positioned in
                            switch positioned.row.content {
                            case .stage(let stage,let summaryTasks,let index,let total):
                                ProjectTimelineStageLabelRow(
                                    stage:stage,
                                    tasks:summaryTasks,
                                    project:project,
                                    index:index,
                                    total:total,
                                    height:positioned.height,
                                    onRename:{ onRenameStage(stage) },
                                    onDelete:{ onDeleteStage(stage) }
                                )
                            case .unassigned(let unassigned):
                                ProjectTimelineUnassignedLabelRow(tasks:unassigned,height:positioned.height)
                            case .task(let task):
                                ProjectTimelineTaskLabelRow(
                                    task:task,
                                    today:today,
                                    rowHeight:positioned.height,
                                    checkboxWidth:checkboxWidth,
                                    actionWidth:actionWidth,
                                    alternate:displayIndex.isMultiple(of:2) == false,
                                    onPlan:{ onPlanTask(task) }
                                )
                            }
                        }
                    }
                    .frame(width:labelWidth)

                    Rectangle().fill(Color.primary.opacity(0.1)).frame(width:1,height:totalHeight)

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal,showsIndicators:true) {
                            ZStack(alignment:.topLeading) {
                                ProjectTimelineGrid(
                                    window:window,
                                    dayWidth:dayWidth,
                                    leadingInset:edgeInset,
                                    headerHeight:headerHeight,
                                    rowHeight:rowHeight,
                                    rows:positionedRows
                                )
                                ProjectTimelineAxisHeader(
                                    window:window,
                                    dayWidth:dayWidth,
                                    leadingInset:edgeInset,
                                    timelineWidth:timelineWidth,
                                    height:headerHeight
                                )
                                ProjectTimelineScheduleLayer(
                                    rows:positionedRows,
                                    window:window,
                                    project:project,
                                    dayWidth:dayWidth,
                                    leadingInset:edgeInset,
                                    timelineWidth:timelineWidth,
                                    totalHeight:totalHeight,
                                    onPlanTask:onPlanTask
                                )
                                ProjectTimelineDependencyLayer(
                                    rows:positionedRows,
                                    window:window,
                                    dayWidth:dayWidth,
                                    leadingInset:edgeInset,
                                    timelineWidth:timelineWidth,
                                    totalHeight:totalHeight
                                )
                                ProjectTimelineTodayBadge(
                                    window:window,
                                    calendarWidth:calendarWidth,
                                    leadingInset:edgeInset,
                                    timelineWidth:timelineWidth,
                                    headerHeight:headerHeight
                                )
                                if let normalized = window.normalizedX(forDueDate:window.today) {
                                    Color.clear
                                        .frame(width:1,height:1)
                                        .position(
                                            x:edgeInset+CGFloat(normalized)*calendarWidth,
                                            y:1
                                        )
                                        .id(todayAnchorID)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(width:timelineWidth,height:totalHeight,alignment:.topLeading)
                        }
                        .id("scroll-\(todayAnchorID)")
                        .frame(width:viewportWidth,height:totalHeight)
                        .onAppear {
                            DispatchQueue.main.async {
                                proxy.scrollTo(todayAnchorID,anchor:.center)
                            }
                        }
                    }
                }
                .frame(width:geometry.size.width,height:totalHeight,alignment:.topLeading)
            }
            .frame(height:totalHeight)
        } else {
            ProjectTimelineRangeFallback(tasks:tasks,zoom:zoom)
        }
    }

    private var baseDayWidth:CGFloat {
        switch zoom {
        case .days:return layout.scaled(76)*timelineTextScale
        case .weeks:return layout.scaled(24)*timelineTextScale
        case .months:return layout.scaled(8)*timelineTextScale
        }
    }

    private func positioned(rows:[ProjectTimelineBoardRow],headerHeight:CGFloat,
                            rowHeight:CGFloat,sectionHeight:CGFloat) -> [PositionedProjectTimelineRow] {
        var top = headerHeight
        return rows.map { row in
            let height = row.isSection ? sectionHeight : rowHeight
            defer { top += height }
            return PositionedProjectTimelineRow(row:row,top:top,height:height)
        }
    }
}

@MainActor private struct ProjectTimelineStageLabelRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let stage:ProjectStage
    let tasks:[PlannerTask]
    let project:String
    let index:Int
    let total:Int
    let height:CGFloat
    let onRename:()->Void
    let onDelete:()->Void
    @State private var showStageInfo = false

    var body:some View {
        HStack(spacing:layout.scaled(10)) {
            RoundedRectangle(cornerRadius:3)
                .fill(projectStageTint(stage).opacity(0.9))
                .frame(width:layout.scaled(6),height:layout.scaled(34))
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                HStack(spacing:layout.scaled(7)) {
                    Text("\(index+1). \(stage.name)")
                        .plannerFont(size:12,weight:.semibold).lineLimit(1)
                    Text("\(completedCount)/\(executionTasks.count)")
                        .plannerFont(size:9,weight:.semibold).foregroundStyle(projectStageTint(stage))
                    MetadataBadge(text:stageStateTitle(displayState),color:stageStateColor(displayState))
                        .scaleEffect(0.9,anchor:.leading)
                    if hasStageInfo {
                        Button { showStageInfo.toggle() } label: {
                            Image(systemName:"checkmark.seal")
                                .plannerFont(size:11,weight:.semibold)
                                .foregroundStyle(projectStageTint(stage))
                                .frame(width:layout.scaled(24),height:layout.scaled(24))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Показать сведения об этапе \(stage.name)")
                        .help("Сведения об этапе")
                        .popover(isPresented:$showStageInfo,arrowEdge:.bottom) {
                            stageInfoPopover
                        }
                    }
                }
                if !stageGoal.isEmpty {
                    Text(stageGoal).plannerFont(size:9,weight:.medium).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(stageSubtitle)
                    .plannerFont(size:9).foregroundStyle(wipLimitExceeded ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            .help(stageHelpText)
            Spacer(minLength:layout.scaled(5))
            Button(action:onRename) {
                Image(systemName:"slider.horizontal.3")
                    .plannerFont(size:11,weight:.semibold)
                    .frame(width:layout.scaled(30),height:height)
            }
            .buttonStyle(.plain)
            .foregroundStyle(PlannerTheme.blue)
            .disabled(
                !model.dataReady || model.projectRecord(named:project)?.isArchived == true ||
                    model.isPlanningPending(project:project) || !canManageStages
            )
            .accessibilityLabel("Настроить этап \(stage.name)")
            .accessibilityHint(stageDenialReason ?? "Открывает настройки этапа")
            .help(stageDenialReason ?? "Настроить этап")
            Menu {
                Button("Переместить выше") { model.moveProjectStage(stage,direction:-1) }
                    .disabled(index == 0)
                Button("Переместить ниже") { model.moveProjectStage(stage,direction:1) }
                    .disabled(index+1 >= total)
                Divider()
                Button("Удалить этап…",role:.destructive,action:onDelete)
            } label: {
                Image(systemName:"ellipsis")
                    .plannerFont(size:12,weight:.semibold)
                    .frame(width:layout.scaled(32),height:height)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(
                !model.dataReady || model.projectRecord(named:project)?.isArchived == true ||
                    model.isPlanningPending(project:project) || !canManageStages
            )
            .help(stageDenialReason ?? "Действия с этапом")
            .accessibilityLabel("Действия с этапом \(stage.name)")
            .accessibilityHint(stageDenialReason ?? "Открывает доступные действия с этапом")
        }
        .padding(.leading,layout.scaled(12))
        .padding(.trailing,layout.scaled(6))
        .frame(height:height)
        .background(projectStageTint(stage).opacity(0.065))
        .overlay(alignment:.bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height:1) }
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Этап \(index+1): \(stage.name). \(stageStateTitle(displayState)). \(stageSubtitle). Выполнено \(completedCount) из \(executionTasks.count). \(stageAccessibilityDetails)")
    }
    private var projectID:Int64? { model.projectRecord(named:project)?.id }
    private var canManageStages:Bool {
        projectID.map { model.can(.manageProjectStages,projectID:$0) } ?? false
    }
    private var stageDenialReason:String? {
        projectID.flatMap { model.authorizationReason(for:.manageProjectStages,projectID:$0) }
    }

    private var stageInfoPopover:some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            HStack(spacing:layout.scaled(9)) {
                IconTile(symbol:"checkmark.seal",tint:projectStageTint(stage),size:30)
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text(stage.name).plannerFont(size:12,weight:.semibold).lineLimit(2)
                    Text(stageStateTitle(displayState)).plannerFont(size:9).foregroundStyle(.secondary)
                }
            }
            if !stageGoal.isEmpty {
                stageInfoBlock(title:"Цель",text:stageGoal)
            }
            if !stageDefinition.isEmpty {
                stageInfoBlock(title:"Критерии завершения",text:stageDefinition)
            }
            if !stageOwnerName.isEmpty {
                Label(stageOwnerName,systemImage:"person")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
            }
            if !historicalStageOwners.isEmpty {
                Label(
                    "Ранее: \(historicalStageOwners.joined(separator:", "))",
                    systemImage:"clock.arrow.circlepath"
                )
                .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
                .accessibilityIdentifier("planner.stage.teamHistory.\(stage.id)")
            }
            if !stage.planned_start_date.isEmpty || !stage.planned_end_date.isEmpty {
                Label("План: \(stagePlannedPeriodText(stage))",systemImage:"calendar")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
            }
        }
        .padding(layout.scaled(16))
        .frame(width:layout.scaled(340),alignment:.leading)
    }

    private func stageInfoBlock(title:String,text:String) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(4)) {
            Text(title).plannerFont(size:8,weight:.semibold).foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(text).plannerFont(size:10).lineSpacing(layout.scaled(3)).textSelection(.enabled)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var executionTasks:[PlannerTask] { projectExecutionLeafTasks(tasks) }
    private var completedCount:Int { executionTasks.filter { $0.status == "done" }.count }
    private var activeCount:Int {
        executionTasks.filter { projectTaskCountsTowardWIP($0,model:model) }.count
    }
    private var displayState:ProjectStageState { effectiveProjectStageState(stage,tasks:tasks,model:model) }
    private var stageGoal:String { stage.goal.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var stageDefinition:String {
        stage.definition_of_done.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private var stageOwnerName:String {
        if let member = model.stageTeamOwner(stageID:stage.id) {
            return member.isActive ? member.displayName : "\(member.displayName) (деактивирован)"
        }
        if model.hasTeamAssignmentHistory(
            targetKind:.stage,targetID:stage.id,responsibilities:[.stageOwner]
        ) { return "" }
        return stage.owner.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private var historicalStageOwners:[String] {
        model.inactiveHistoricalTeamMembers(
            targetKind:.stage,targetID:stage.id,responsibilities:[.stageOwner]
        ).map { "\($0.displayName) (деактивирован)" }
    }
    private var hasStageInfo:Bool {
        !stageGoal.isEmpty || !stageDefinition.isEmpty || !stageOwnerName.isEmpty ||
            !historicalStageOwners.isEmpty ||
            !stage.planned_start_date.isEmpty || !stage.planned_end_date.isEmpty
    }
    private var stageAccessibilityDetails:String {
        var parts:[String] = []
        if !stageGoal.isEmpty { parts.append("Цель: \(stageGoal)") }
        if !stageDefinition.isEmpty { parts.append("Критерии завершения: \(stageDefinition)") }
        if !stageOwnerName.isEmpty { parts.append("Ответственный: \(stageOwnerName)") }
        if !historicalStageOwners.isEmpty {
            parts.append("Ранее отвечали: \(historicalStageOwners.joined(separator:", "))")
        }
        return parts.joined(separator:". ")
    }
    private var stageHelpText:String {
        var text = projectStageHelp(stage)
        if !stageOwnerName.isEmpty,stage.owner.trimmingCharacters(in:.whitespacesAndNewlines) != stageOwnerName {
            text += "\n\nОтветственный: \(stageOwnerName)"
        }
        if !historicalStageOwners.isEmpty {
            text += "\n\nРанее отвечали: \(historicalStageOwners.joined(separator:", "))"
        }
        return text
    }
    private var wipLimitExceeded:Bool { stage.wip_limit > 0 && activeCount > stage.wip_limit }
    private var stageSubtitle:String {
        var parts:[String] = []
        if !stage.planned_start_date.isEmpty || !stage.planned_end_date.isEmpty {
            parts.append("План: \(stagePlannedPeriodText(stage))")
        }
        if wipLimitExceeded {
            parts.append("WIP \(activeCount)/\(stage.wip_limit) — превышен")
        } else if stage.wip_limit > 0 {
            parts.append("WIP \(activeCount)/\(stage.wip_limit)")
        }
        guard !executionTasks.isEmpty else {
            parts.append("нет исполнимых задач")
            return parts.joined(separator:" · ")
        }
        let dates = tasks.flatMap { task in
            [model.planning(for:task)?.start_date ?? "",task.due_date].compactMap(canonicalProjectDate)
        }
        guard let start = dates.min(),let end = dates.max() else {
            parts.append("\(executionTasks.count) \(taskWord(executionTasks.count)) · сроки задач не заданы")
            return parts.joined(separator:" · ")
        }
        if Calendar.current.isDate(start,inSameDayAs:end) {
            parts.append("\(executionTasks.count) \(taskWord(executionTasks.count)) · \(PlannerTheme.dateLabel(start,format:"d MMM"))")
            return parts.joined(separator:" · ")
        }
        parts.append("\(executionTasks.count) \(taskWord(executionTasks.count)) · \(PlannerTheme.dateLabel(start,format:"d MMM")) – \(PlannerTheme.dateLabel(end,format:"d MMM"))")
        return parts.joined(separator:" · ")
    }
}

private struct ProjectTimelineUnassignedLabelRow:View {
    @Environment(\.plannerLayout) private var layout
    let tasks:[PlannerTask]
    let height:CGFloat

    var body:some View {
        HStack(spacing:layout.scaled(10)) {
            Image(systemName:"tray")
                .plannerFont(size:12,weight:.semibold).foregroundStyle(.secondary)
                .frame(width:layout.scaled(24))
            VStack(alignment:.leading,spacing:layout.scaled(3)) {
                Text("Без этапа").plannerFont(size:12,weight:.semibold)
                Text("\(tasks.count) \(taskWord(tasks.count)) — назначь этап в настройках задачи")
                    .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength:0)
        }
        .padding(.horizontal,layout.scaled(12)).frame(height:height)
        .background(Color.secondary.opacity(0.055))
        .overlay(alignment:.bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height:1) }
        .accessibilityElement(children:.combine)
        .accessibilityLabel("Без этапа. \(tasks.count) \(taskWord(tasks.count))")
    }
}

@MainActor private struct ProjectTimelineTaskLabelRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask
    let today:String
    let rowHeight:CGFloat
    let checkboxWidth:CGFloat
    let actionWidth:CGFloat
    let alternate:Bool
    let onPlan:()->Void
    @State private var confirmArchive = false

    var body:some View {
        HStack(spacing:0) {
            if task.parent_task_id != nil {
                Image(systemName:"arrow.turn.down.right")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.tertiary)
                    .frame(width:layout.scaled(20),height:rowHeight)
                    .accessibilityHidden(true)
            }
            Button { model.toggle(task) } label: {
                Image(systemName:task.status == "done" ? "checkmark.circle.fill" : "circle")
                    .plannerFont(size:18,weight:.light)
                    .foregroundStyle(task.status == "done" ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width:checkboxWidth,height:rowHeight)
            }
            .buttonStyle(.plain)
            .disabled(mutationUnavailable)
            .help(mutationDenialReason ?? "Изменить состояние задачи")
            .accessibilityHint(mutationDenialReason ?? "Изменяет состояние задачи")
            .accessibilityLabel(
                task.status == "done"
                    ? "Вернуть задачу \(task.title) в работу"
                    : "Отметить задачу \(task.title) выполненной"
            )

            Button(action:onPlan) {
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    HStack(spacing:layout.scaled(5)) {
                        if let planning,planning.kind != .task {
                            Image(systemName:workItemKindSymbol(planning.kind))
                                .plannerFont(size:9,weight:.semibold)
                                .foregroundStyle(model.projectTint(named:task.project))
                                .accessibilityHidden(true)
                        }
                        Text(task.title).plannerFont(size:11,weight:.medium).lineLimit(1)
                            .strikethrough(task.status == "done")
                        if !model.predecessors(of:task).isEmpty {
                            HStack(spacing:2) {
                                Image(systemName:"link").plannerFont(size:8,weight:.semibold)
                                Text("\(model.predecessors(of:task).count)").plannerFont(size:8,weight:.semibold)
                            }
                            .foregroundStyle(.teal)
                            .accessibilityElement(children:.combine)
                            .accessibilityLabel("Предшественников: \(model.predecessors(of:task).count)")
                        }
                        if blockedState.isBlocked {
                            Image(systemName:"lock.fill").plannerFont(size:8,weight:.semibold).foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        }
                    }
                    Text(blockedState.isBlocked ? blockedSummary : secondaryText)
                        .plannerFont(size:9).foregroundStyle(blockedState.isBlocked ? Color.orange : Color.secondary).lineLimit(1)
                }
                .padding(.trailing,layout.scaled(8))
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .accessibilityLabel(taskAccessibilityLabel)
            .accessibilityRemoveTraits(.isSelected)
            .help(task.title)

            Menu {
                Button("Настроить планирование…",action:onPlan)
                    .disabled(mutationUnavailable)
                Button("Открыть карточку") { model.showTaskDetails(task) }
                Button("Изменить") { model.edit(task) }
                    .disabled(mutationUnavailable)
                if hasSchedule {
                    Divider()
                    Button("Сдвинуть на день раньше") { model.rescheduleTask(task,byDays:-1) }
                        .disabled(mutationUnavailable)
                    Button("Сдвинуть на день позже") { model.rescheduleTask(task,byDays:1) }
                        .disabled(mutationUnavailable)
                }
                Button(task.status == "done" ? "Вернуть в работу" : "Завершить") { model.toggle(task) }
                    .disabled(mutationUnavailable)
                Divider()
                Button("В архив…",role:.destructive) { confirmArchive = true }
                    .disabled(mutationUnavailable)
            } label: {
                Image(systemName:"ellipsis").plannerFont(size:13)
                    .frame(width:actionWidth,height:rowHeight)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width:actionWidth,height:rowHeight)
            .accessibilityLabel("Действия с задачей \(task.title)")
            .help(mutationDenialReason ?? "Действия с задачей")
            .accessibilityHint(mutationDenialReason ?? "Открывает доступные действия с задачей")
        }
        .frame(height:rowHeight)
        .background(alternate ? Color.primary.opacity(0.018) : Color.clear)
        .overlay(alignment:.bottom) { Rectangle().fill(Color.primary.opacity(0.07)).frame(height:1) }
        .confirmationDialog(task.parent_task_id == nil ? "Переместить задачу в архив?" : "Переместить подзадачу в архив?",
                            isPresented:$confirmArchive,titleVisibility:.visible) {
            Button("Переместить в архив",role:.destructive) { model.archive(task) }
                .disabled(mutationUnavailable)
            Button("Отмена",role:.cancel) {}
        } message: {
            if task.parent_task_id != nil {
                Text("Подзадача исчезнет из прогресса, но её можно будет восстановить из карточки родительской задачи.")
            } else if model.subtasks(of:task,includeArchived:true).isEmpty {
                Text("Запись останется в архиве. Связанные планы потребуется пересобрать.")
            } else {
                Text("Задача и все её подзадачи исчезнут из рабочих экранов. Состояния подзадач сохранятся.")
            }
        }
    }

    private var taskAccessibilityLabel:String {
        let state = executionStatus.title
        let kind = task.parent_task_id == nil ? "Задача" : "Подзадача"
        let block = blockedState.isBlocked ? " Заблокирована: \(blockedSummary)." : ""
        let dependencyCount = model.predecessors(of:task).count
        let dependencies = dependencyCount > 0 ? " Предшественников: \(dependencyCount)." : ""
        let owner = primaryAssigneeName.isEmpty ? "" : " Исполнитель: \(primaryAssigneeName)."
        let history = historicalTaskMembers.isEmpty
            ? "" : " Ранее участвовали: \(historicalTaskMembers.joined(separator:", "))."
        return "\(kind) \(task.title). Состояние: \(state). \(scheduleAccessibilityText). Оценка: \(PlannerTheme.duration(task.minutes)).\(owner)\(history)\(dependencies)\(block)"
    }
    private var secondaryText:String {
        var parts:[String] = []
        if task.parent_task_id != nil { parts.append("Подзадача") }
        if let planning,planning.kind != .task { parts.append(workItemKindTitle(planning.kind)) }
        if let planning,planning.state != .automatic {
            parts.append(workflowStateDisplayTitle(planning.state,taskStatus:task.status))
        }
        if !primaryAssigneeName.isEmpty {
            parts.append(primaryAssigneeName)
        } else if !model.hasTaskTeamAssignmentHistory(taskID:task.id),
                  let assignee = planning?.assignee,!assignee.isEmpty {
            parts.append(assignee)
        }
        if !historicalTaskMembers.isEmpty {
            parts.append("Ранее: \(historicalTaskMembers.joined(separator:", "))")
        }
        if let points = planning?.story_points,points > 0 { parts.append("\(points) SP") }
        parts.append(scheduleCompactText)
        parts.append(PlannerTheme.duration(task.minutes))
        let progress = model.subtaskProgress(of:task)
        if progress.total > 0 { parts.append("\(progress.completed)/\(progress.total) шагов") }
        return parts.joined(separator:" · ")
    }
    private var planning:TaskPlanning? { model.planning(for:task) }
    private var primaryAssigneeName:String {
        let assignment = model.taskTeamAssignment(taskID:task.id)
        guard let id = assignment.primaryAssigneeID,let member = model.teamMember(id:id) else { return "" }
        return member.isActive ? member.displayName : "\(member.displayName) (деактивирован)"
    }
    private var historicalTaskMembers:[String] {
        model.inactiveHistoricalTeamMembers(
            targetKind:.task,targetID:task.id,
            responsibilities:[.primaryAssignee,.collaborator,.watcher]
        ).map { "\($0.displayName) (деактивирован)" }
    }
    private var blockedState:ProjectTaskBlockedState { model.blockedState(for:task) }
    private var executionStatus:TaskExecutionStatus {
        taskExecutionStatus(
            taskStatus:task.status,
            workflowState:planning?.state ?? .automatic,
            isBlocked:blockedState.isBlocked
        )
    }
    private var hasSchedule:Bool {
        model.planningInterval(for:task).isDraggable
    }
    private var scheduleCompactText:String {
        let start = planning?.start_date ?? ""
        if !start.isEmpty,!task.due_date.isEmpty {
            return "\(projectTimelineDayLabel(start,format:"d MMM")) – \(projectTimelineDayLabel(task.due_date,format:"d MMM"))"
        }
        if !task.due_date.isEmpty { return projectDueLabel(task,today:today) }
        if !start.isEmpty { return "Начало \(projectTimelineDayLabel(start,format:"d MMM"))" }
        return "Без срока"
    }
    private var scheduleAccessibilityText:String {
        let start = planning?.start_date ?? ""
        if !start.isEmpty,!task.due_date.isEmpty { return "Интервал с \(start) по \(task.due_date)" }
        if !task.due_date.isEmpty { return "Срок \(task.due_date)" }
        if !start.isEmpty { return "Начало \(start)" }
        return "Сроки не заданы"
    }
    private var blockedSummary:String {
        switch blockedState {
        case .unblocked:return ""
        case .manual(let reason):return reason
        case .dependencies(let predecessorIDs):
            return dependencyBlockSummary(predecessorIDs,model:model)
        case .manualAndDependencies(let reason,let predecessorIDs):
            let dependencies = dependencyBlockSummary(predecessorIDs,model:model)
            return dependencies.isEmpty ? reason : "\(reason) · \(dependencies)"
        }
    }
    private var mutationUnavailable:Bool {
        !model.canMutatePlanning(task:task) ||
            model.isTaskFamilyMutationPending(task) || model.isPlanningPending(task:task)
    }
    private var mutationDenialReason:String? { model.taskMutationAuthorizationReason(task) }
}

private struct ProjectTimelineGrid:View {
    let window:ProjectTimelineWindow
    let dayWidth:CGFloat
    let leadingInset:CGFloat
    let headerHeight:CGFloat
    let rowHeight:CGFloat
    let rows:[PositionedProjectTimelineRow]

    var body:some View {
        let majorOffsets = Set(window.segments.map(\.startOffset))
        Canvas { context,size in
            var header = Path()
            header.addRect(CGRect(x:0,y:0,width:size.width,height:headerHeight))
            context.fill(header,with:.color(Color.primary.opacity(0.015)))

            for (index,row) in rows.enumerated() where !row.row.isSection && !index.isMultiple(of:2) {
                var background = Path()
                background.addRect(CGRect(
                    x:0,
                    y:row.top,
                    width:size.width,
                    height:row.height
                ))
                context.fill(background,with:.color(Color.primary.opacity(0.018)))
            }

            for row in rows where row.row.isSection {
                var background = Path()
                background.addRect(CGRect(x:0,y:row.top,width:size.width,height:row.height))
                context.fill(background,with:.color(Color.primary.opacity(0.038)))
            }

            if let todayOffset = window.dayOffset(for:window.today) {
                let columnX = leadingInset+CGFloat(todayOffset)*dayWidth
                var todayColumn = Path()
                todayColumn.addRect(CGRect(x:columnX,y:headerHeight,width:dayWidth,height:size.height-headerHeight))
                context.fill(todayColumn,with:.color(PlannerTheme.blue.opacity(0.045)))
            }

            for index in 0...window.dayCount {
                let major = majorOffsets.contains(index) || index == window.dayCount
                if window.zoom == .months && !major { continue }
                var line = Path()
                let x = leadingInset+CGFloat(index)*dayWidth
                line.move(to:CGPoint(x:x,y:0))
                line.addLine(to:CGPoint(x:x,y:size.height))
                context.stroke(
                    line,
                    with:.color(Color.primary.opacity(major ? 0.1 : 0.045)),
                    lineWidth:major ? 1 : 0.5
                )
            }

            for row in rows {
                var line = Path()
                line.move(to:CGPoint(x:0,y:row.top))
                line.addLine(to:CGPoint(x:size.width,y:row.top))
                context.stroke(line,with:.color(Color.primary.opacity(0.075)),lineWidth:1)
            }
            if let last = rows.last {
                var line = Path()
                line.move(to:CGPoint(x:0,y:last.top+last.height))
                line.addLine(to:CGPoint(x:size.width,y:last.top+last.height))
                context.stroke(line,with:.color(Color.primary.opacity(0.075)),lineWidth:1)
            }

            if let todayOffset = window.dayOffset(for:window.today) {
                var todayLine = Path()
                let x = leadingInset+(CGFloat(todayOffset)+0.5)*dayWidth
                todayLine.move(to:CGPoint(x:x,y:0))
                todayLine.addLine(to:CGPoint(x:x,y:size.height))
                context.stroke(
                    todayLine,
                    with:.color(PlannerTheme.blue.opacity(0.78)),
                    style:StrokeStyle(lineWidth:1.5,dash:[4,3])
                )
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ProjectTimelineAxisHeader:View {
    @Environment(\.plannerLayout) private var layout
    let window:ProjectTimelineWindow
    let dayWidth:CGFloat
    let leadingInset:CGFloat
    let timelineWidth:CGFloat
    let height:CGFloat

    var body:some View {
        ZStack(alignment:.topLeading) {
            HStack(spacing:0) {
                ForEach(window.segments) { segment in
                    Text(projectTimelineSegmentLabel(segment,zoom:window.zoom))
                        .plannerFont(size:10,weight:.medium)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width:CGFloat(segment.dayCount)*dayWidth,height:height)
                }
            }
            .frame(width:CGFloat(window.dayCount)*dayWidth,height:height,alignment:.leading)
            .offset(x:leadingInset)
        }
        .frame(width:timelineWidth,height:height,alignment:.leading)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("Календарная шкала: \(projectTimelineRangeLabel(window)), масштаб \(window.zoom.rawValue.lowercased())")
        .accessibilitySortPriority(3)
    }
}

enum ProjectTimelineScheduleKind:Equatable { case interval,deadline,milestone,startOnly }
private enum ProjectTimelineDragAxis { case undecided,horizontal,rejected }

extension TaskExecutionStatus {
    var minimumBarWidth:CGFloat {
        switch self {
        case .completed:return 90
        case .inProgress:return 96
        case .testing:return 64
        case .blocked:return 108
        case .archived:return 106
        }
    }

    var projectDisplayColor:Color {
        switch self {
        case .completed:return .green
        case .inProgress:return PlannerTheme.blue
        case .testing:return .purple
        case .blocked:return .orange
        case .archived:return .secondary
        }
    }
}

struct ProjectTimelineItemGeometry:Equatable {
    let midX:CGFloat
    let width:CGFloat
    let kind:ProjectTimelineScheduleKind

    var visibleHalfWidth:CGFloat {
        kind == .milestone ? width*CGFloat(2).squareRoot()/2 : width/2
    }
    var minX:CGFloat { midX-visibleHalfWidth }
    var maxX:CGFloat { midX+visibleHalfWidth }

    func visibleRect(centerY:CGFloat,nonMilestoneHeight:CGFloat) -> CGRect {
        let halfHeight = kind == .milestone ? visibleHalfWidth : nonMilestoneHeight/2
        return CGRect(
            x:minX,
            y:centerY-halfHeight,
            width:visibleHalfWidth*2,
            height:halfHeight*2
        )
    }
}

func projectTimelineItemGeometry(startOffset:Int?,endOffset:Int?,leadingInset:CGFloat,
                                 dayWidth:CGFloat,
                                 dueOnlyKind:ProjectTimelineScheduleKind = .milestone,
                                 minimumBarWidth:CGFloat = 26) -> ProjectTimelineItemGeometry? {
    let itemInset = min(5,max(2,dayWidth*0.12))
    switch (startOffset,endOffset) {
    case let (start?,end?) where start <= end:
        let logicalWidth = CGFloat(end-start+1)*dayWidth
        return ProjectTimelineItemGeometry(
            midX:leadingInset+(CGFloat(start)+CGFloat(end-start+1)/2)*dayWidth,
            width:max(minimumBarWidth,logicalWidth-itemInset*2),
            kind:.interval
        )
    case let (_,end?):
        let deadlineMinimum = max(46,minimumBarWidth)
        return ProjectTimelineItemGeometry(
            midX:leadingInset+(CGFloat(end)+0.5)*dayWidth,
            width:dueOnlyKind == .deadline
                ? min(max(deadlineMinimum,dayWidth-itemInset*2),max(76,deadlineMinimum+16))
                : min(max(28,dayWidth-itemInset*2),42),
            kind:dueOnlyKind
        )
    case let (start?,nil):
        return ProjectTimelineItemGeometry(
            midX:leadingInset+(CGFloat(start)+0.5)*dayWidth,
            width:min(max(28,dayWidth-itemInset*2),42),
            kind:.startOnly
        )
    default:return nil
    }
}

func projectTimelineSpanGeometry(offsets:[Int],leadingInset:CGFloat,dayWidth:CGFloat,
                                 minimumWidth:CGFloat = 18) -> ProjectTimelineItemGeometry? {
    guard let minimum = offsets.min(),let maximum = offsets.max() else { return nil }
    let itemInset = min(5,max(2,dayWidth*0.12))
    let logicalWidth = CGFloat(maximum-minimum+1)*dayWidth
    return ProjectTimelineItemGeometry(
        midX:leadingInset+(CGFloat(minimum)+CGFloat(maximum-minimum+1)/2)*dayWidth,
        width:max(minimumWidth,logicalWidth-itemInset*2),
        kind:.interval
    )
}

struct ProjectTimelineDependencyMetrics:Equatable {
    let clearance:CGFloat
    let arrowLength:CGFloat
    let arrowHalfHeight:CGFloat
    let minimumSegment:CGFloat
    let laneOffset:CGFloat
    let verticalLaneOffset:CGFloat
    let clipPadding:CGFloat

    init(clearance:CGFloat = 3,arrowLength:CGFloat = 7,arrowHalfHeight:CGFloat = 4,
         minimumSegment:CGFloat = 6,laneOffset:CGFloat = 12,verticalLaneOffset:CGFloat = 24,
         clipPadding:CGFloat = 2) {
        self.clearance=clearance
        self.arrowLength=arrowLength
        self.arrowHalfHeight=arrowHalfHeight
        self.minimumSegment=minimumSegment
        self.laneOffset=laneOffset
        self.verticalLaneOffset=verticalLaneOffset
        self.clipPadding=clipPadding
    }
}

struct ProjectTimelineDependencyRoute:Equatable {
    let points:[CGPoint]
    let arrowTip:CGPoint
    let arrowDirection:CGFloat
    let arrowLength:CGFloat
    let arrowHalfHeight:CGFloat

    var arrowBase:CGPoint {
        CGPoint(x:arrowTip.x-arrowDirection*arrowLength,y:arrowTip.y)
    }
    var arrowVertices:[CGPoint] {
        [
            arrowTip,
            CGPoint(x:arrowBase.x,y:arrowBase.y-arrowHalfHeight),
            CGPoint(x:arrowBase.x,y:arrowBase.y+arrowHalfHeight)
        ]
    }
}

func projectTimelineDependencyRoute(source:ProjectTimelineItemGeometry,
                                    target:ProjectTimelineItemGeometry,
                                    sourceY:CGFloat,targetY:CGFloat,
                                    clipRect:CGRect,
                                    avoidanceMinX:CGFloat? = nil,
                                    avoidanceMaxX:CGFloat? = nil,
                                    obstacles:[CGRect] = [],
                                    metrics:ProjectTimelineDependencyMetrics = .init())
-> ProjectTimelineDependencyRoute? {
    guard sourceY.isFinite,targetY.isFinite,clipRect.width > 0,clipRect.height > 0 else { return nil }
    let minimumX = clipRect.minX+metrics.clipPadding
    let maximumX = clipRect.maxX-metrics.clipPadding
    let minimumY = clipRect.minY+metrics.arrowHalfHeight+metrics.clipPadding
    let maximumY = clipRect.maxY-metrics.arrowHalfHeight-metrics.clipPadding
    guard sourceY >= minimumY,sourceY <= maximumY,targetY >= minimumY,targetY <= maximumY else { return nil }

    func makeRoute(points:[CGPoint],tip:CGPoint,direction:CGFloat) -> ProjectTimelineDependencyRoute? {
        let route = ProjectTimelineDependencyRoute(
            points:points,
            arrowTip:tip,
            arrowDirection:direction,
            arrowLength:metrics.arrowLength,
            arrowHalfHeight:metrics.arrowHalfHeight
        )
        let allPoints = points+route.arrowVertices
        guard allPoints.allSatisfy({ point in
            point.x.isFinite && point.y.isFinite &&
                point.x >= minimumX && point.x <= maximumX &&
                point.y >= clipRect.minY+metrics.clipPadding && point.y <= clipRect.maxY-metrics.clipPadding
        }) else { return nil }
        return route
    }

    let sourceRight = CGPoint(x:source.maxX+metrics.clearance,y:sourceY)
    let targetLeftTip = CGPoint(x:target.minX-metrics.clearance,y:targetY)
    let targetLeftBase = CGPoint(x:targetLeftTip.x-metrics.arrowLength,y:targetY)
    let forwardGap = targetLeftBase.x-sourceRight.x
    let middleX = sourceRight.x+forwardGap/2
    let directCorridor = CGRect(
        x:middleX-metrics.clearance,
        y:min(sourceY,targetY),
        width:metrics.clearance*2,
        height:abs(targetY-sourceY)
    )
    let directPathBlocked = obstacles.contains { $0.intersects(directCorridor) }
    if forwardGap >= metrics.minimumSegment*2 && !directPathBlocked {
        return makeRoute(
            points:[
                sourceRight,
                CGPoint(x:middleX,y:sourceY),
                CGPoint(x:middleX,y:targetY),
                targetLeftBase
            ],
            tip:targetLeftTip,
            direction:1
        )
    }

    // For close and backwards dates, use the clear corridor between task rows.
    // The final segment still enters the successor from the left, so every
    // dependency reads in the same direction at every zoom level.
    let verticalDirection:CGFloat = targetY >= sourceY ? 1 : -1
    let verticalOffset = min(metrics.verticalLaneOffset,abs(targetY-sourceY)/2)
    let laneY = targetY-verticalDirection*verticalOffset
    let targetApproachX = targetLeftBase.x-metrics.minimumSegment
    let verticalCorridorY = min(sourceY,laneY)
    let verticalCorridorHeight = abs(laneY-sourceY)
    func verticalLaneIsClear(_ x:CGFloat) -> Bool {
        let corridor = CGRect(
            x:x-metrics.clearance,
            y:verticalCorridorY,
            width:metrics.clearance*2,
            height:verticalCorridorHeight
        )
        return !obstacles.contains { $0.intersects(corridor) }
    }

    let rightBaseline = sourceRight.x+metrics.minimumSegment
    var rightCandidates = obstacles.map { max(rightBaseline,$0.maxX+metrics.clearance) }
    if obstacles.isEmpty,let avoidanceMaxX {
        rightCandidates.append(max(rightBaseline,avoidanceMaxX+metrics.clearance+metrics.laneOffset))
    } else {
        rightCandidates.append(rightBaseline)
    }
    let rightLaneX = rightCandidates
        .filter { $0 <= maximumX && verticalLaneIsClear($0) }
        .min()
    if let rightLaneX {
        return makeRoute(
            points:[
                sourceRight,
                CGPoint(x:rightLaneX,y:sourceY),
                CGPoint(x:rightLaneX,y:laneY),
                CGPoint(x:targetApproachX,y:laneY),
                CGPoint(x:targetApproachX,y:targetY),
                targetLeftBase
            ],
            tip:targetLeftTip,
            direction:1
        )
    }

    let sourceLeft = CGPoint(x:source.minX-metrics.clearance,y:sourceY)
    let leftBaseline = sourceLeft.x-metrics.minimumSegment
    var leftCandidates = obstacles.map { min(leftBaseline,$0.minX-metrics.clearance) }
    if obstacles.isEmpty,let avoidanceMinX {
        leftCandidates.append(min(leftBaseline,avoidanceMinX-metrics.clearance-metrics.laneOffset))
    } else {
        leftCandidates.append(leftBaseline)
    }
    guard let leftLaneX = leftCandidates
        .filter({ $0 >= minimumX && verticalLaneIsClear($0) })
        .max() else { return nil }
    return makeRoute(
        points:[
            sourceLeft,
            CGPoint(x:leftLaneX,y:sourceY),
            CGPoint(x:leftLaneX,y:laneY),
            CGPoint(x:targetApproachX,y:laneY),
            CGPoint(x:targetApproachX,y:targetY),
            targetLeftBase
        ],
        tip:targetLeftTip,
        direction:1
    )
}

private struct ProjectTimelineConnection:Identifiable {
    let predecessorID:Int64
    let successorID:Int64
    let route:ProjectTimelineDependencyRoute
    var id:String { "\(predecessorID)-\(successorID)" }
}

private func projectTimelineRoundedPath(points:[CGPoint],cornerRadius:CGFloat) -> Path {
    var path = Path()
    guard let first = points.first else { return path }
    guard points.count > 2,cornerRadius > 0 else {
        path.move(to:first)
        for point in points.dropFirst() { path.addLine(to:point) }
        return path
    }

    path.move(to:first)
    for index in 1..<(points.count-1) {
        let previous = points[index-1]
        let current = points[index]
        let next = points[index+1]
        let incoming = CGPoint(x:current.x-previous.x,y:current.y-previous.y)
        let outgoing = CGPoint(x:next.x-current.x,y:next.y-current.y)
        let incomingLength = (incoming.x*incoming.x+incoming.y*incoming.y).squareRoot()
        let outgoingLength = (outgoing.x*outgoing.x+outgoing.y*outgoing.y).squareRoot()
        guard incomingLength > 0,outgoingLength > 0 else {
            path.addLine(to:current)
            continue
        }
        let radius = min(cornerRadius,incomingLength/2,outgoingLength/2)
        let before = CGPoint(
            x:current.x-incoming.x/incomingLength*radius,
            y:current.y-incoming.y/incomingLength*radius
        )
        let after = CGPoint(
            x:current.x+outgoing.x/outgoingLength*radius,
            y:current.y+outgoing.y/outgoingLength*radius
        )
        path.addLine(to:before)
        path.addQuadCurve(to:after,control:current)
    }
    if let last = points.last { path.addLine(to:last) }
    return path
}

@MainActor private struct ProjectTimelineDependencyLayer:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let rows:[PositionedProjectTimelineRow]
    let window:ProjectTimelineWindow
    let dayWidth:CGFloat
    let leadingInset:CGFloat
    let timelineWidth:CGFloat
    let totalHeight:CGFloat

    var body:some View {
        ZStack(alignment:.topLeading) {
            ForEach(connections) { connection in
                projectTimelineRoundedPath(
                    points:connection.route.points,
                    cornerRadius:layout.scaled(4)
                )
                .stroke(PlannerTheme.blue.opacity(0.52),style:StrokeStyle(lineWidth:layout.scaled(1.35),lineCap:.round,lineJoin:.round))
                Path { path in
                    let vertices = connection.route.arrowVertices
                    guard let first = vertices.first else { return }
                    path.move(to:first)
                    for point in vertices.dropFirst() { path.addLine(to:point) }
                    path.closeSubpath()
                }
                .fill(PlannerTheme.blue.opacity(0.68))
            }
        }
        .frame(width:timelineWidth,height:totalHeight,alignment:.topLeading)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var connections:[ProjectTimelineConnection] {
        let taskRows = Dictionary(uniqueKeysWithValues:rows.compactMap { row -> (Int64,PositionedProjectTimelineRow)? in
            guard let task = row.row.task else { return nil }
            return (task.id,row)
        })
        var result:[ProjectTimelineConnection] = []
        var seenPairs:Set<String> = []
        for successorRow in rows {
            guard let successor = successorRow.row.task,
                  let successorGeometry = geometry(for:successor) else { continue }
            for predecessor in model.predecessors(of:successor) {
                guard let predecessorRow = taskRows[predecessor.id],
                      let predecessorGeometry = geometry(for:predecessor) else { continue }
                let pairID = "\(predecessor.id)-\(successor.id)"
                guard seenPairs.insert(pairID).inserted else { continue }
                let obstacles = avoidanceObstacles(from:predecessorRow,to:successorRow)
                guard let route = projectTimelineDependencyRoute(
                        source:predecessorGeometry,
                        target:successorGeometry,
                        sourceY:predecessorRow.centerY,
                        targetY:successorRow.centerY,
                        clipRect:CGRect(x:0,y:0,width:timelineWidth,height:totalHeight),
                        avoidanceMinX:obstacles.map(\.minX).min(),
                        avoidanceMaxX:obstacles.map(\.maxX).max(),
                        obstacles:obstacles,
                        metrics:ProjectTimelineDependencyMetrics(
                            clearance:layout.scaled(3),
                            arrowLength:layout.scaled(7),
                            arrowHalfHeight:layout.scaled(4),
                            minimumSegment:layout.scaled(6),
                            laneOffset:layout.scaled(12),
                            verticalLaneOffset:layout.scaled(33),
                            clipPadding:layout.scaled(2)
                        )
                      ) else { continue }
                result.append(ProjectTimelineConnection(
                    predecessorID:predecessor.id,
                    successorID:successor.id,
                    route:route
                ))
            }
        }
        return result.sorted {
            $0.successorID == $1.successorID
                ? $0.predecessorID < $1.predecessorID
                : $0.successorID < $1.successorID
        }
    }

    private func geometry(for task:PlannerTask) -> ProjectTimelineItemGeometry? {
        let badgeState = taskExecutionStatus(
            taskStatus:task.status,
            workflowState:model.planning(for:task)?.state ?? .automatic,
            isBlocked:model.blockedState(for:task).isBlocked
        )
        return projectTimelineItemGeometry(
            startOffset:window.dayOffset(for:model.planning(for:task)?.start_date ?? ""),
            endOffset:window.dayOffset(for:task.due_date),
            leadingInset:leadingInset,
            dayWidth:dayWidth,
            dueOnlyKind:projectTimelineDueOnlyKind(model.planning(for:task)?.schedule_mode ?? .automatic),
            minimumBarWidth:layout.scaled(badgeState.minimumBarWidth)
        )
    }

    private func avoidanceObstacles(from source:PositionedProjectTimelineRow,
                                    to target:PositionedProjectTimelineRow) -> [CGRect] {
        let minimumY = min(source.centerY,target.centerY)
        let maximumY = max(source.centerY,target.centerY)
        let padding = layout.scaled(4)
        return rows.flatMap { row -> [CGRect] in
            guard row.centerY > minimumY,row.centerY < maximumY else { return [] }
            switch row.row.content {
            case .task(let task):
                guard let item = geometry(for:task) else { return [] }
                let height = layout.scaled(32)
                return [item.visibleRect(centerY:row.centerY,nonMilestoneHeight:height)
                    .insetBy(dx:-padding,dy:-padding)]
            case .stage(let stage,let tasks,_,_):
                let baseline = plannedStageGeometry(stage)
                let actual = actualStageGeometry(tasks)
                var result:[CGRect] = []
                if let baseline {
                    result.append(baseline.visibleRect(
                        centerY:row.centerY-layout.scaled(6),
                        nonMilestoneHeight:layout.scaled(10)
                    ).insetBy(dx:-padding,dy:-padding))
                }
                if let actual {
                    result.append(actual.visibleRect(
                        centerY:row.centerY+(baseline == nil ? 0 : layout.scaled(6)),
                        nonMilestoneHeight:layout.scaled(10)
                    ).insetBy(dx:-padding,dy:-padding))
                }
                return result
            case .unassigned:return []
            }
        }
    }

    private func actualStageGeometry(_ tasks:[PlannerTask]) -> ProjectTimelineItemGeometry? {
        let offsets = tasks.flatMap { task -> [Int] in
            [model.planning(for:task)?.start_date ?? "",task.due_date].compactMap(window.dayOffset)
        }
        return projectTimelineSpanGeometry(
            offsets:offsets,leadingInset:leadingInset,dayWidth:dayWidth
        )
    }

    private func plannedStageGeometry(_ stage:ProjectStage) -> ProjectTimelineItemGeometry? {
        return projectTimelineItemGeometry(
            startOffset:window.dayOffset(for:stage.planned_start_date),
            endOffset:window.dayOffset(for:stage.planned_end_date),
            leadingInset:leadingInset,
            dayWidth:dayWidth,
            dueOnlyKind:.deadline
        )
    }
}

@MainActor private struct ProjectTimelineScheduleLayer:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let rows:[PositionedProjectTimelineRow]
    let window:ProjectTimelineWindow
    let project:String
    let dayWidth:CGFloat
    let leadingInset:CGFloat
    let timelineWidth:CGFloat
    let totalHeight:CGFloat
    let onPlanTask:(PlannerTask)->Void

    var body:some View {
        ZStack(alignment:.topLeading) {
            ForEach(rows) { positioned in
                switch positioned.row.content {
                case .stage(let stage,let summaryTasks,_,_):
                    if let baseline = plannedStageGeometry(stage) {
                        ProjectTimelineStageBaseline(
                            title:stage.name,
                            details:"Плановый период: \(stagePlannedPeriodText(stage))",
                            tint:projectStageTint(stage),
                            width:baseline.width
                        )
                        .position(x:baseline.midX,y:positioned.centerY-layout.scaled(6))
                    }
                    if let span = actualStageGeometry(summaryTasks) {
                        ProjectTimelineStageBar(
                            title:stage.name,
                            details:projectStageHelp(stage),
                            tint:projectStageTint(stage),
                            width:span.width
                        )
                        .position(
                            x:span.midX,
                            y:positioned.centerY+(plannedStageGeometry(stage) == nil ? 0 : layout.scaled(6))
                        )
                    }
                case .unassigned:
                    EmptyView()
                case .task(let task):
                    if let geometry = scheduleGeometry(for:task) {
                        ProjectTimelineTaskScheduleBar(
                            task:task,
                            project:project,
                            kind:geometry.kind,
                            width:geometry.width,
                            dayWidth:dayWidth,
                            blockedState:model.blockedState(for:task),
                            pending:model.isPlanningPending(task:task),
                            readOnly:!model.canMutatePlanning(task:task),
                            onPlan:{ onPlanTask(task) }
                        )
                        .position(x:geometry.midX,y:positioned.centerY)
                    }
                }
            }
        }
        .frame(width:timelineWidth,height:totalHeight,alignment:.topLeading)
    }

    private func actualStageGeometry(_ tasks:[PlannerTask]) -> ProjectTimelineItemGeometry? {
        let offsets = tasks.flatMap { task -> [Int] in
            [model.planning(for:task)?.start_date ?? "",task.due_date].compactMap(window.dayOffset)
        }
        return projectTimelineSpanGeometry(
            offsets:offsets,leadingInset:leadingInset,dayWidth:dayWidth
        )
    }

    private func plannedStageGeometry(_ stage:ProjectStage) -> ProjectTimelineItemGeometry? {
        projectTimelineItemGeometry(
            startOffset:window.dayOffset(for:stage.planned_start_date),
            endOffset:window.dayOffset(for:stage.planned_end_date),
            leadingInset:leadingInset,
            dayWidth:dayWidth,
            dueOnlyKind:.deadline
        )
    }

    private func scheduleGeometry(for task:PlannerTask) -> ProjectTimelineItemGeometry? {
        let badgeState = taskExecutionStatus(
            taskStatus:task.status,
            workflowState:model.planning(for:task)?.state ?? .automatic,
            isBlocked:model.blockedState(for:task).isBlocked
        )
        return projectTimelineItemGeometry(
            startOffset:window.dayOffset(for:model.planning(for:task)?.start_date ?? ""),
            endOffset:window.dayOffset(for:task.due_date),
            leadingInset:leadingInset,
            dayWidth:dayWidth,
            dueOnlyKind:projectTimelineDueOnlyKind(model.planning(for:task)?.schedule_mode ?? .automatic),
            minimumBarWidth:layout.scaled(badgeState.minimumBarWidth)
        )
    }
}

private struct ProjectTimelineStageBar:View {
    @Environment(\.plannerLayout) private var layout
    let title:String
    let details:String
    let tint:Color
    let width:CGFloat

    var body:some View {
        Capsule()
            .fill(tint.opacity(0.18))
            .frame(width:width,height:layout.scaled(10))
            .overlay(Capsule().strokeBorder(tint.opacity(0.18)))
            .accessibilityLabel("Диапазон этапа \(title)")
            .help(details)
    }
}

private struct ProjectTimelineStageBaseline:View {
    @Environment(\.plannerLayout) private var layout
    let title:String
    let details:String
    let tint:Color
    let width:CGFloat

    var body:some View {
        Capsule()
            .stroke(
                tint.opacity(0.52),
                style:StrokeStyle(lineWidth:layout.scaled(1.25),dash:[layout.scaled(5),layout.scaled(3)])
            )
            .frame(width:width,height:layout.scaled(10))
            .accessibilityLabel("Плановый период этапа \(title)")
            .help(details)
    }
}

@MainActor private struct ProjectTimelineTaskScheduleBar:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask
    let project:String
    let kind:ProjectTimelineScheduleKind
    let width:CGFloat
    let dayWidth:CGFloat
    let blockedState:ProjectTaskBlockedState
    let pending:Bool
    let readOnly:Bool
    let onPlan:()->Void
    @State private var previewDays = 0
    @State private var dragArmed = false
    @State private var dragAxis:ProjectTimelineDragAxis = .undecided

    var body:some View {
        Group {
            if kind == .milestone {
                milestone
            } else if kind == .startOnly {
                startMarker
            } else {
                intervalBar
            }
        }
        .offset(x:CGFloat(previewDays)*dayWidth)
        .overlay(alignment:.top) {
            if dragArmed {
                Text(dragStatusText)
                    .plannerFont(size:9,weight:.semibold).foregroundStyle(.white)
                    .padding(.horizontal,layout.scaled(7)).padding(.vertical,layout.scaled(4))
                    .background(Color.primary.opacity(0.78),in:Capsule())
                    .offset(y:-layout.scaled(25))
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform:onPlan)
        // The long-press phase fails as soon as an ordinary scroll begins.
        // Once it succeeds, high priority intentionally transfers this one
        // pointer sequence from the scroll view to horizontal rescheduling.
        .highPriorityGesture(rescheduleGesture)
        .opacity(pending ? 0.48 : 1)
        .scaleEffect(dragArmed ? 1.035 : 1)
        .animation(.easeOut(duration:0.12),value:dragArmed)
        .help(scheduleHelpText)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(scheduleAccessibilityHint)
        .accessibilityAction(named:"Настроить планирование",onPlan)
        .modifier(ProjectTimelineRescheduleAccessibility(
            enabled:canReschedule,
            earlier:{ model.rescheduleTask(task,byDays:-1) },
            later:{ model.rescheduleTask(task,byDays:1) }
        ))
    }

    private var canReschedule:Bool { !pending && !readOnly && kind != .startOnly }
    private var scheduleAccessibilityHint:String {
        if readOnly { return "Проект находится в архиве. Планирование доступно только для просмотра" }
        if pending { return "Изменение планирования сохраняется. Дождись завершения" }
        if kind == .startOnly { return "Открой планирование, чтобы задать полный интервал задачи" }
        return "Мышью удерживай элемент, затем тяни горизонтально. VoiceOver может сдвигать его действиями увеличить и уменьшить"
    }

    private var intervalBar:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(5)) {
                Image(systemName:badgeState.symbol).plannerFont(size:8.5,weight:.semibold)
                Text(badgeState.title).plannerFont(size:9.5,weight:.semibold).lineLimit(1)
            }
            Image(systemName:badgeState.symbol).plannerFont(size:8.5,weight:.semibold)
        }
        .foregroundStyle(color)
        .padding(.horizontal,layout.scaled(8))
        .frame(width:width,height:layout.scaled(32))
        .background(color.opacity(0.16),in:Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.25)))
    }

    private var milestone:some View {
        ZStack {
            RoundedRectangle(cornerRadius:layout.scaled(5))
                .fill(color.opacity(0.19))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(5)).strokeBorder(color.opacity(0.32)))
                .rotationEffect(.degrees(45))
            Image(systemName:milestoneSymbol)
                .plannerFont(size:9,weight:.bold).foregroundStyle(color)
        }
        .frame(width:width,height:width)
    }

    private var startMarker:some View {
        Image(systemName:"play.fill")
            .plannerFont(size:12,weight:.bold).foregroundStyle(color)
            .frame(width:width,height:layout.scaled(32))
            .background(color.opacity(0.13),in:Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.22)))
    }

    private var milestoneSymbol:String {
        badgeState == .inProgress ? "flag.fill" : badgeState.symbol
    }

    private var scheduleHelpText:String {
        if readOnly { return "\(task.title) · \(badgeState.title). Проект в архиве: изменение сроков недоступно" }
        let action = kind == .startOnly
            ? "Открой планирование и укажи дату окончания"
            : "Удерживай, затем тяни горизонтально; обычное перетаскивание прокручивает календарь"
        return "\(task.title) · \(badgeState.title). \(action)"
    }

    private var rescheduleGesture:some Gesture {
        LongPressGesture(minimumDuration:0.32,maximumDistance:4)
            .sequenced(before:DragGesture(minimumDistance:0,coordinateSpace:.local))
            .onChanged { value in
                guard !pending,!readOnly,kind != .startOnly else { return }
                switch value {
                case .first(true):
                    dragArmed = true
                    dragAxis = .undecided
                case .second(true,let drag?):
                    dragArmed = true
                    let horizontal = abs(drag.translation.width)
                    let vertical = abs(drag.translation.height)
                    if dragAxis == .undecided,horizontal+vertical >= 4 {
                        dragAxis = horizontal >= vertical*1.25 ? .horizontal : .rejected
                    }
                    if dragAxis == .horizontal {
                        previewDays = Int((drag.translation.width/dayWidth).rounded())
                    }
                default:break
                }
            }
            .onEnded { value in
                var days = 0
                if !pending,!readOnly,kind != .startOnly,dragAxis == .horizontal,
                   case .second(true,let drag?) = value {
                    days = Int((drag.translation.width/dayWidth).rounded())
                }
                previewDays = 0
                dragArmed = false
                dragAxis = .undecided
                if days != 0 { model.rescheduleTask(task,byDays:days) }
            }
    }

    private var dragStatusText:String {
        if dragAxis == .rejected { return "Для переноса тяни горизонтально" }
        if previewDays != 0 { return previewDays > 0 ? "+\(previewDays) дн." : "\(previewDays) дн." }
        return "Перенос активен"
    }

    private var badgeState:TaskExecutionStatus {
        taskExecutionStatus(
            taskStatus:task.status,
            workflowState:model.planning(for:task)?.state ?? .automatic,
            isBlocked:blockedState.isBlocked
        )
    }
    private var color:Color {
        switch badgeState {
        case .completed:return .green
        case .inProgress:return model.projectTint(named:project)
        case .testing:return .purple
        case .blocked:return .orange
        case .archived:return .secondary
        }
    }
    private var accessibilityLabel:String {
        let kindText = kind == .milestone ? "Контрольная точка"
            : kind == .deadline ? "Срок задачи"
            : kind == .startOnly ? "Дата начала" : "Интервал"
        return "\(kindText): \(task.title). Статус: \(badgeState.title)"
    }
}

@MainActor private struct ProjectTimelineRescheduleAccessibility:ViewModifier {
    let enabled:Bool
    let earlier:()->Void
    let later:()->Void

    @ViewBuilder func body(content:Content) -> some View {
        if enabled {
            content
                .accessibilityAction(named:"Сдвинуть на день раньше",earlier)
                .accessibilityAction(named:"Сдвинуть на день позже",later)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:later()
                    case .decrement:earlier()
                    @unknown default:break
                    }
                }
        } else {
            content
        }
    }
}

private struct ProjectTimelineTodayBadge:View {
    @Environment(\.plannerLayout) private var layout
    let window:ProjectTimelineWindow
    let calendarWidth:CGFloat
    let leadingInset:CGFloat
    let timelineWidth:CGFloat
    let headerHeight:CGFloat

    var body:some View {
        if let normalized = window.normalizedX(forDueDate:window.today) {
            Text(projectTimelineDayLabel(window.today,format:"d"))
                .plannerFont(size:9,weight:.bold)
                .foregroundStyle(.white)
                .frame(width:layout.scaled(25),height:layout.scaled(25))
                .background(PlannerTheme.blue,in:Circle())
                .position(
                    x:leadingInset+CGFloat(normalized)*calendarWidth,
                    y:headerHeight-layout.scaled(13)
                )
                .accessibilityHidden(true)
        }
    }
}

@MainActor private struct ProjectTimelineRangeFallback:View {
    @Environment(\.plannerLayout) private var layout
    let tasks:[PlannerTask]
    let zoom:ProjectTimelineZoom

    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:layout.scaled(12)) {
                IconTile(symbol:"calendar.badge.exclamationmark",tint:.orange,size:34)
                VStack(alignment:.leading,spacing:layout.scaled(4)) {
                    Text("Диапазон сроков слишком широк").plannerFont(size:12,weight:.semibold)
                    Text(hint).plannerFont(size:10).foregroundStyle(.secondary)
                }
            }
            .padding(layout.scaled(18)).frame(maxWidth:.infinity,alignment:.leading)
            ForEach(tasks) { task in
                Divider()
                ProjectTaskRow(task:task)
            }
        }
    }

    private var hint:String {
        zoom == .months
            ? "Проверьте крайние даты. Все задачи показаны ниже без сжатия календаря."
            : "Выберите более крупный масштаб. Все задачи показаны ниже без сжатия календаря."
    }
}

@MainActor private struct ProjectOffTimelineSection:View {
    @Environment(\.plannerLayout) private var layout
    let tasks:[PlannerTask]

    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:layout.scaled(11)) {
                IconTile(symbol:"calendar.badge.exclamationmark",tint:.orange,size:32)
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text("Вне календарной шкалы").plannerFont(size:12,weight:.semibold)
                    Text(summary).plannerFont(size:9).foregroundStyle(.secondary)
                }
            }
            .padding(layout.scaled(16)).frame(maxWidth:.infinity,alignment:.leading)
            .background(Color.orange.opacity(0.035))
            ForEach(tasks) { task in
                Divider()
                ProjectTaskRow(task:task)
            }
        }
    }

    private var summary:String {
        let missing = tasks.filter { $0.due_date.isEmpty }.count
        let invalid = tasks.count-missing
        if missing > 0 && invalid > 0 { return "Без срока: \(missing) · проверить дату: \(invalid)" }
        if invalid > 0 { return "Нужно проверить сохранённую дату: \(invalid)" }
        return "Срок не указан: \(missing)"
    }
}

private struct ProjectOverviewStageItem:Identifiable {
    let stage:ProjectStage
    let effectiveState:ProjectStageState
    let tint:Color
    let period:String
    var id:Int64 { stage.id }
}

private struct ProjectOverviewMetricCard:View {
    @Environment(\.plannerLayout) private var layout
    let symbol:String
    let tint:Color
    let title:String
    let value:String
    let caption:String
    let accessibilityHint:String
    let action:()->Void

    var body:some View {
        Button(action:action) {
            PlannerCard(padding:16) {
                HStack(spacing:layout.scaled(12)) {
                    IconTile(symbol:symbol,tint:tint,size:36)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text(title).plannerFont(size:10,weight:.semibold)
                        HStack(alignment:.firstTextBaseline,spacing:layout.scaled(9)) {
                            Text(value).plannerFont(size:19,weight:.semibold)
                                .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                            Text(caption).plannerFont(size:9).foregroundStyle(.secondary)
                                .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                    Spacer(minLength:layout.scaled(4))
                    Image(systemName:"chevron.right")
                        .plannerFont(size:8,weight:.semibold).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth:.infinity,minHeight:layout.scaled(54),alignment:.leading)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children:.combine)
        .accessibilityLabel("\(title), \(value), \(caption)")
        .accessibilityHint(accessibilityHint)
    }
}

private struct ProjectOverviewFactRow:View {
    @Environment(\.plannerLayout) private var layout
    let symbol:String
    let tint:Color
    let text:String

    var body:some View {
        HStack(alignment:.firstTextBaseline,spacing:layout.scaled(8)) {
            Image(systemName:symbol)
                .plannerFont(size:10,weight:.semibold).foregroundStyle(tint)
                .frame(width:layout.scaled(15)).accessibilityHidden(true)
            Text(text).plannerFont(size:10).foregroundStyle(.secondary)
                .lineSpacing(layout.scaled(3)).lineLimit(3)
                .fixedSize(horizontal:false,vertical:true).help(text)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }
}

private struct ProjectOverviewStageTrack:View {
    @Environment(\.plannerLayout) private var layout
    let items:[ProjectOverviewStageItem]
    let openStage:(Int64)->Void

    var body:some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(alignment:.top,spacing:0) {
                ForEach(Array(items.enumerated()),id:\.element.id) { index,item in
                    stageNode(item,index:index)
                }
            }
            .padding(.vertical,layout.scaled(2))
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Этапы проекта")
    }

    private func stageNode(_ item:ProjectOverviewStageItem,index:Int) -> some View {
        let width = layout.scaled(126)
        return Button { openStage(item.id) } label: {
            ZStack(alignment:.top) {
                if index < items.count-1 {
                    Capsule()
                        .fill(connectorColor(item))
                        .frame(width:width,height:layout.scaled(2))
                        .offset(x:width/2,y:layout.scaled(10))
                        .accessibilityHidden(true)
                }
                VStack(spacing:layout.scaled(6)) {
                    ZStack {
                        Circle()
                            .fill(nodeFill(item))
                            .overlay(Circle().strokeBorder(nodeStroke(item),lineWidth:layout.scaled(1.5)))
                        Image(systemName:nodeSymbol(item))
                            .plannerFont(size:8,weight:.bold).foregroundStyle(nodeForeground(item))
                    }
                    .frame(width:layout.scaled(21),height:layout.scaled(21))
                    Text(item.stage.name).plannerFont(size:9,weight:.semibold)
                        .lineLimit(2).multilineTextAlignment(.center)
                        .frame(maxWidth:width-layout.scaled(10))
                    Text(stageStateTitle(item.effectiveState))
                        .plannerFont(size:8).foregroundStyle(stateColor(item))
                        .lineLimit(1)
                }
                .frame(width:width,alignment:.top)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(item.stage.name)\nСостояние: \(stageStateTitle(item.effectiveState))\nПлан: \(item.period)")
        .accessibilityLabel("Этап \(index+1) из \(items.count), \(item.stage.name)")
        .accessibilityValue("\(stageStateTitle(item.effectiveState)), план \(item.period)")
        .accessibilityHint("Открыть задачи этого этапа")
    }

    private func stateColor(_ item:ProjectOverviewStageItem) -> Color {
        switch item.effectiveState {
        case .completed:return .green
        case .active:return item.tint
        case .paused:return .orange
        case .skipped:return .secondary
        case .automatic,.planned:return .secondary
        }
    }
    private func nodeFill(_ item:ProjectOverviewStageItem) -> Color {
        switch item.effectiveState {
        case .completed:return .green
        case .active:return item.tint
        case .paused:return .orange.opacity(0.14)
        case .skipped:return Color.secondary.opacity(0.10)
        case .automatic,.planned:return Color.clear
        }
    }
    private func nodeStroke(_ item:ProjectOverviewStageItem) -> Color {
        switch item.effectiveState {
        case .completed:return .green
        case .active:return item.tint
        case .paused:return .orange
        case .skipped,.automatic,.planned:return Color.secondary.opacity(0.45)
        }
    }
    private func nodeForeground(_ item:ProjectOverviewStageItem) -> Color {
        switch item.effectiveState {
        case .completed,.active:return .white
        case .paused:return .orange
        case .skipped,.automatic,.planned:return .secondary
        }
    }
    private func nodeSymbol(_ item:ProjectOverviewStageItem) -> String {
        switch item.effectiveState {
        case .completed:return "checkmark"
        case .active:return "circle.fill"
        case .paused:return "pause.fill"
        case .skipped:return "forward.end.fill"
        case .automatic,.planned:return "circle"
        }
    }
    private func connectorColor(_ item:ProjectOverviewStageItem) -> Color {
        switch item.effectiveState {
        case .completed:return .green.opacity(0.55)
        case .active:return item.tint.opacity(0.45)
        case .paused:return .orange.opacity(0.35)
        case .automatic,.planned,.skipped:return Color.secondary.opacity(0.18)
        }
    }
}

@MainActor private struct ProjectOverviewNextStepsCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let project:String
    let tasks:[PlannerTask]
    let today:String
    let showAll:()->Void
    let createTask:()->Void

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"list.bullet",tint:PlannerTheme.blue,size:32)
                    Text("Ближайшие шаги").plannerFont(size:15,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength:layout.scaled(8))
                    Button("Все задачи",action:showAll)
                        .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                        .foregroundStyle(PlannerTheme.blue)
                }
                if tasks.isEmpty {
                    VStack(alignment:.leading,spacing:layout.scaled(10)) {
                        Text("Сейчас нет задач, которые можно сразу добавить в план дня.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                            .lineSpacing(layout.scaled(3))
                        Button("Добавить задачу",action:createTask)
                            .buttonStyle(PlannerSecondaryStyle())
                            .disabled(
                                !model.dataReady || model.projectRecord(named:project)?.isArchived == true ||
                                    model.isSavingTask || !canEditTasks
                            )
                            .help(taskDenialReason ?? "Добавить задачу")
                            .accessibilityHint(taskDenialReason ?? "Открывает редактор новой задачи")
                    }
                    .padding(.vertical,layout.scaled(5))
                } else {
                    VStack(spacing:0) {
                        ForEach(Array(tasks.prefix(3))) { task in
                            stepRow(task)
                            if task.id != tasks.prefix(3).last?.id {
                                Divider().padding(.leading,layout.scaled(32))
                            }
                        }
                    }
                }
            }
        }
    }

    private var projectID:Int64? { model.projectRecord(named:project)?.id }
    private var canEditTasks:Bool {
        projectID.map { model.can(.editProjectTasks,projectID:$0) } ?? false
    }
    private var taskDenialReason:String? {
        projectID.flatMap { model.authorizationReason(for:.editProjectTasks,projectID:$0) }
    }

    private func stepRow(_ task:PlannerTask) -> some View {
        let status = taskExecutionStatus(
            taskStatus:task.status,
            workflowState:model.planning(for:task)?.state ?? .automatic,
            isBlocked:model.blockedState(for:task).isBlocked
        )
        return HStack(spacing:layout.scaled(10)) {
            Button { model.toggle(task) } label: {
                Image(systemName:"circle")
                    .plannerFont(size:17,weight:.regular).foregroundStyle(status.projectDisplayColor)
                    .frame(width:layout.scaled(24),height:layout.scaled(36))
            }
            .buttonStyle(.plain)
            .disabled(mutationUnavailable(task))
            .help(model.taskMutationAuthorizationReason(task) ?? "Завершить задачу")
            .accessibilityHint(model.taskMutationAuthorizationReason(task) ?? "Изменяет состояние задачи")
            .accessibilityLabel("Завершить задачу \(task.title)")

            Button { model.showTaskDetails(task) } label: {
                VStack(alignment:.leading,spacing:layout.scaled(4)) {
                    Text(task.title).plannerFont(size:10,weight:.medium)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing:layout.scaled(6)) {
                        Text(status.title).foregroundStyle(status.projectDisplayColor)
                        Text("·").foregroundStyle(.tertiary)
                        Text(projectDueLabel(task,today:today)).foregroundStyle(deadlineColor(task))
                    }
                    .plannerFont(size:8).lineLimit(1)
                }
                .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("Открыть",systemImage:"arrow.right") { model.showTaskDetails(task) }
                Button("Изменить",systemImage:"pencil") { model.edit(task) }
                    .disabled(mutationUnavailable(task))
                Button("Завершить",systemImage:"checkmark") { model.toggle(task) }
                    .disabled(mutationUnavailable(task))
            } label: {
                Image(systemName:"ellipsis")
                    .plannerFont(size:12,weight:.semibold)
                    .frame(width:layout.scaled(28),height:layout.scaled(32))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Действия с задачей \(task.title)")
            .help(model.taskMutationAuthorizationReason(task) ?? "Действия с задачей")
            .accessibilityHint(model.taskMutationAuthorizationReason(task) ?? "Открывает доступные действия с задачей")
        }
        .padding(.vertical,layout.scaled(7))
    }

    private func deadlineColor(_ task:PlannerTask) -> Color {
        switch projectDeadlineBucket(task,today:today) {
        case .past,.today,.invalidDeadline:return .orange
        case .soon,.later,.withoutDeadline:return .secondary
        }
    }
    private func mutationUnavailable(_ task:PlannerTask) -> Bool {
        !model.canMutatePlanning(task:task) || model.isTaskFamilyMutationPending(task)
    }
}

private enum ProjectActivityTypeFilter:String,CaseIterable,Identifiable {
    case all = "Все типы"
    case tasks = "Задачи"
    case planning = "Этапы и планы"
    case notes = "Заметки"
    case materials = "Материалы"
    case team = "Команда"
    case project = "Проект"

    var id:String { rawValue }
    var entityKinds:Set<ActivityLogEntityKind> {
        switch self {
        case .all:return []
        case .tasks:return [.task,.taskDependency]
        case .planning:return [.stage,.stageCollection,.sprint,.release,.dayPlan]
        case .notes:return [.note,.noteCollection,.comment]
        case .materials:return [.material,.materialCollection]
        case .team:return [.teamMember,.projectMember]
        case .project:return [.workspace,.project,.message,.draft]
        }
    }
}

private enum ProjectActivityPeriodFilter:String,CaseIterable,Identifiable {
    case all = "За всё время"
    case week = "7 дней"
    case month = "30 дней"
    case quarter = "90 дней"

    var id:String { rawValue }
    var dayCount:Int? {
        switch self { case .all:return nil; case .week:return 7; case .month:return 30; case .quarter:return 90 }
    }
    var fromOccurredAt:String? {
        guard let dayCount,
              let date = Calendar.current.date(byAdding:.day,value:-dayCount,to:Date()) else { return nil }
        return ISO8601DateFormatter().string(from:date)
    }
}

@MainActor private struct ProjectActivityLogCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let projectID:Int64
    var taskID:Int64? = nil
    var showsFilters = false
    var pageSize = 40
    var title:String? = nil
    var subtitle:String? = nil
    var showAll:(()->Void)? = nil
    var openEntry:((ActivityLogEntry)->Void)? = nil

    @State private var selectedActorID:TeamEntityID?
    @State private var selectedType = ProjectActivityTypeFilter.all
    @State private var selectedPeriod = ProjectActivityPeriodFilter.all
    @State private var entries:[ActivityLogEntry] = []
    @State private var nextCursor:ActivityLogCursor?
    @State private var isLoading = false
    @State private var isLoadingNext = false
    @State private var errorMessage:String?
    @State private var requestID = UUID()
    @State private var loadTask:Task<Void,Never>?

    private var displayTitle:String { title ?? (showsFilters ? "Журнал активности" : "Недавняя активность") }
    private var displaySubtitle:String {
        subtitle ?? (showsFilters ? "Подтверждённая история изменений проекта" : "Кто и что изменил в проекте")
    }
    private var filter:ActivityLogFilter {
        ActivityLogFilter(
            actorMemberID:selectedActorID,entityKinds:selectedType.entityKinds,
            fromOccurredAt:selectedPeriod.fromOccurredAt
        )
    }
    private var filterSignature:String {
        [selectedActorID?.storageValue ?? "all",selectedType.id,selectedPeriod.id].joined(separator:"|")
    }
    private var hasFilters:Bool {
        selectedActorID != nil || selectedType != .all || selectedPeriod != .all
    }
    private var projectMembers:[TeamMember] {
        model.teamMembers(in:projectID,includeInactive:true)
    }

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                header
                if showsFilters { filters }
                content
            }
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel(displayTitle)
        .onAppear { if entries.isEmpty,!isLoading { load(reset:true) } }
        .onDisappear { loadTask?.cancel() }
        .onChange(of:filterSignature) { _ in load(reset:true) }
        .onChange(of:model.currentAuthorizationPrincipal) { _ in load(reset:true) }
        .onChange(of:model.pendingStoreMutations) { pending in
            if pending == 0 { load(reset:true) }
        }
    }

    private var header:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(10)) {
                headerIdentity
                Spacer(minLength:layout.scaled(8))
                headerActions
            }
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                headerIdentity
                headerActions
            }
        }
    }
    private var headerIdentity:some View {
        HStack(spacing:layout.scaled(10)) {
            IconTile(symbol:"clock.arrow.circlepath",tint:.blue,size:32)
            VStack(alignment:.leading,spacing:layout.scaled(2)) {
                Text(displayTitle).plannerFont(size:15,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(displaySubtitle).plannerFont(size:8).foregroundStyle(.secondary)
            }
        }
    }
    private var headerActions:some View {
        HStack(spacing:layout.scaled(8)) {
            Button { load(reset:true) } label: {
                Image(systemName:"arrow.clockwise")
                    .plannerFont(size:10,weight:.semibold)
                    .frame(width:layout.scaled(28),height:layout.scaled(28))
            }
            .buttonStyle(.plain).disabled(isLoading || isLoadingNext)
            .help("Обновить журнал")
            .accessibilityLabel("Обновить журнал активности")
            if let showAll {
                Button("Вся активность",action:showAll)
                    .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                    .foregroundStyle(PlannerTheme.blue)
                    .accessibilityHint("Открывает полную ленту с фильтрами")
            }
        }
    }

    private var filters:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(9)) { filterControls }
            VStack(alignment:.leading,spacing:layout.scaled(9)) { filterControls }
        }
        .padding(.vertical,layout.scaled(2))
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Фильтры журнала активности")
    }
    @ViewBuilder private var filterControls:some View {
        Picker("Участник",selection:$selectedActorID) {
            Text("Все участники").tag(Optional<TeamEntityID>.none)
            ForEach(projectMembers) { member in
                Text(member.isActive ? member.displayName : "\(member.displayName) · неактивен")
                    .tag(Optional(member.id))
            }
        }
        .labelsHidden().frame(minWidth:layout.scaled(145))
        .accessibilityLabel("Фильтр по участнику")
        Picker("Тип",selection:$selectedType) {
            ForEach(ProjectActivityTypeFilter.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().frame(minWidth:layout.scaled(135))
        .accessibilityLabel("Фильтр по типу события")
        Picker("Период",selection:$selectedPeriod) {
            ForEach(ProjectActivityPeriodFilter.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().frame(minWidth:layout.scaled(120))
        .accessibilityLabel("Фильтр по периоду")
        if hasFilters {
            Button("Сбросить") {
                selectedActorID = nil; selectedType = .all; selectedPeriod = .all
            }
            .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
            .foregroundStyle(PlannerTheme.blue)
            .accessibilityLabel("Сбросить фильтры журнала")
        }
    }

    @ViewBuilder private var content:some View {
        if isLoading && entries.isEmpty {
            HStack(spacing:layout.scaled(9)) {
                ProgressView().controlSize(.small)
                Text("Загружаем историю…").plannerFont(size:10).foregroundStyle(.secondary)
            }
            .frame(maxWidth:.infinity,alignment:.center).padding(.vertical,layout.scaled(18))
            .accessibilityElement(children:.combine).accessibilityLabel("Загрузка журнала активности")
        } else if let errorMessage,entries.isEmpty {
            activityError(errorMessage)
        } else if entries.isEmpty {
            activityEmptyState
        } else {
            VStack(spacing:0) {
                ForEach(entries) { entry in
                    ActivityLogRow(
                        entry:entry,projectID:projectID,
                        open:canOpenActivityEntry(entry) ? openEntry : nil
                    )
                    if entry.id != entries.last?.id {
                        Divider().padding(.leading,layout.scaled(40))
                    }
                }
            }
            if let errorMessage {
                activityError(errorMessage)
            } else if nextCursor != nil,showAll == nil {
                Button { load(reset:false) } label: {
                    HStack(spacing:layout.scaled(8)) {
                        if isLoadingNext { ProgressView().controlSize(.small) }
                        Text(isLoadingNext ? "Загружаем…" : "Показать ещё")
                    }
                    .frame(maxWidth:.infinity)
                }
                .buttonStyle(PlannerSecondaryStyle()).disabled(isLoadingNext)
                .accessibilityLabel(isLoadingNext ? "Загрузка следующей страницы" : "Показать ещё события")
            }
        }
    }
    private var activityEmptyState:some View {
        HStack(alignment:.top,spacing:layout.scaled(11)) {
            IconTile(symbol:hasFilters ? "line.3.horizontal.decrease.circle" : "clock",tint:.blue,size:34)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(hasFilters ? "По фильтрам ничего не найдено" : "История пока пуста")
                    .plannerFont(size:11,weight:.semibold)
                Text(hasFilters ? "Измени участника, тип события или период." :
                        "Здесь появятся только подтверждённые изменения, сохранённые приложением.")
                    .plannerFont(size:9).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
        .padding(.vertical,layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
        .accessibilityElement(children:.combine)
    }
    private func activityError(_ message:String) -> some View {
        HStack(alignment:.center,spacing:layout.scaled(10)) {
            Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message).plannerFont(size:9).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:layout.scaled(8))
            Button("Повторить") { load(reset:entries.isEmpty) }
                .buttonStyle(.plain).plannerFont(size:9,weight:.semibold).foregroundStyle(PlannerTheme.blue)
        }
        .padding(layout.scaled(10)).background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
        .accessibilityElement(children:.contain).accessibilityLabel("Журнал недоступен. \(message)")
    }

    private func load(reset:Bool) {
        guard reset || nextCursor != nil else { return }
        loadTask?.cancel()
        requestID = UUID()
        let requestID = requestID
        let cursor = reset ? nil : nextCursor
        let currentFilter = filter
        errorMessage = nil
        if reset {
            entries = []; nextCursor = nil; isLoading = true; isLoadingNext = false
        } else {
            isLoadingNext = true
        }
        loadTask = Task { @MainActor in
            do {
                let page = try await model.activityLogPage(
                    projectID:projectID,taskID:taskID,filter:currentFilter,
                    after:cursor,limit:pageSize
                )
                try Task.checkCancellation()
                guard self.requestID == requestID else { return }
                if reset {
                    entries = page.entries
                } else {
                    let existing = Set(entries.map(\.id))
                    entries.append(contentsOf:page.entries.filter { !existing.contains($0.id) })
                }
                nextCursor = page.nextCursor
                isLoading = false; isLoadingNext = false; errorMessage = nil
            } catch is CancellationError {
                guard self.requestID == requestID else { return }
                isLoading = false; isLoadingNext = false
            } catch {
                guard self.requestID == requestID else { return }
                isLoading = false; isLoadingNext = false; errorMessage = error.localizedDescription
            }
        }
    }
}

@MainActor private struct ActivityLogSheet:View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let title:String
    let subtitle:String
    let projectID:Int64
    let taskID:Int64?

    var body:some View {
        ZStack {
            WorkspaceBackground()
            VStack(spacing:0) {
                HStack(spacing:layout.scaled(12)) {
                    IconTile(symbol:"clock.arrow.circlepath",tint:.blue,size:38)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text(title).plannerFont(size:20,weight:.semibold).accessibilityAddTraits(.isHeader)
                        Text(subtitle).plannerFont(size:10).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName:"xmark").plannerFont(size:12,weight:.semibold)
                            .frame(width:layout.scaled(34),height:layout.scaled(34))
                    }
                    .buttonStyle(.plain).background(Color.secondary.opacity(0.1),in:Circle())
                    .accessibilityLabel("Закрыть историю")
                }
                .padding(layout.scaled(20))
                Divider()
                ScrollView {
                    ProjectActivityLogCard(
                        projectID:projectID,taskID:taskID,showsFilters:true,pageSize:40,
                        title:"Все события",subtitle:"Фильтры применяются ко всей сохранённой истории"
                    )
                    .padding(layout.scaled(20))
                }
            }
        }
        .frame(minWidth:layout.scaled(680),idealWidth:layout.scaled(820),
               minHeight:layout.scaled(560),idealHeight:layout.scaled(720))
    }
}

@MainActor private struct ActivityLogRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let entry:ActivityLogEntry
    let projectID:Int64
    let open:((ActivityLogEntry)->Void)?

    var body:some View {
        Group {
            if let open {
                Button { open(entry) } label: { rowContent }
                    .buttonStyle(.plain).accessibilityHint("Открывает связанный объект")
            } else {
                rowContent
            }
        }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(eventTitle)
        .accessibilityValue(accessibilityValue)
    }
    private var rowContent:some View {
        HStack(alignment:.top,spacing:layout.scaled(10)) {
            IconTile(
                symbol:activityEntitySymbol(entry.entityKind),
                tint:activityEntityTint(entry.entityKind),size:30
            )
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(eventTitle).plannerFont(size:10,weight:.semibold)
                    .lineLimit(2).multilineTextAlignment(.leading)
                HStack(spacing:layout.scaled(5)) {
                    Text(activityActorTitle(entry)).lineLimit(1)
                    Text("·")
                    Text(activitySourceTitle(entry.source)).lineLimit(1)
                }
                .plannerFont(size:8).foregroundStyle(.secondary)
                if let changes = activityChangesSummary(entry) {
                    Text(changes).plannerFont(size:8).foregroundStyle(.secondary)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength:layout.scaled(8))
            VStack(alignment:.trailing,spacing:layout.scaled(4)) {
                Text(activityRelativeDate(entry.occurredAt))
                    .plannerFont(size:8).foregroundStyle(.secondary).fixedSize()
                if open != nil {
                    Image(systemName:"chevron.right").plannerFont(size:8,weight:.semibold)
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical,layout.scaled(8)).frame(maxWidth:.infinity,alignment:.leading)
        .contentShape(Rectangle())
    }
    private var accessibilityValue:String {
        var parts = [activityActorTitle(entry),activityFullDate(entry.occurredAt)]
        if let changes = activityChangesSummary(entry) { parts.append(changes) }
        return parts.joined(separator:". ")
    }
    private var eventTitle:String {
        activityEventTitle(
            entry,targetTitle:activityTargetTitle(entry,model:model,projectID:projectID)
        )
    }
}

private func canOpenActivityEntry(_ entry:ActivityLogEntry) -> Bool {
    switch entry.entityKind {
    case .task,.taskDependency,.stage,.sprint,.release,.note,.noteCollection,
         .comment,.material,.materialCollection:return true
    case .workspace,.project,.teamMember,.projectMember,.stageCollection,
         .dayPlan,.message,.draft:return false
    }
}

private func activityEventTitle(_ entry:ActivityLogEntry,targetTitle:String? = nil) -> String {
    let subject = targetTitle ?? activityEntityTitle(entry.entityKind)
    return "\(activityActionTitle(entry.action)) · \(subject)"
}

@MainActor private func activityTargetTitle(
    _ entry:ActivityLogEntry,model:AppModel,projectID:Int64
) -> String? {
    switch entry.entityKind {
    case .task:
        return entry.entityID.flatMap(Int64.init).flatMap { model.task(id:$0)?.title }
    case .stage,.sprint,.release:
        guard let name = model.projectRecords.first(where:{ $0.id == projectID })?.name,
              let entityID = entry.entityID.flatMap(Int64.init) else { return nil }
        return model.stages(in:name).first(where:{ $0.id == entityID })?.name
    case .note:
        guard let name = model.projectRecords.first(where:{ $0.id == projectID })?.name,
              let entityID = entry.entityID.flatMap(Int64.init) else { return nil }
        return model.notes(in:name).first(where:{ $0.id == entityID })?.title
    case .material:
        guard let entityID = entry.entityID.flatMap(Int64.init) else { return nil }
        return model.projectMaterials.first(where:{ $0.id == entityID })?.display_name
    case .teamMember,.projectMember:
        guard let value = entry.entityID,let memberID = TeamEntityID(storageValue:value) else { return nil }
        return model.teamMember(id:memberID)?.displayName
    case .project:
        return model.projectRecords.first(where:{ $0.id == projectID })?.name
    case .workspace,.stageCollection,.taskDependency,.noteCollection,.materialCollection,
         .comment,.dayPlan,.message,.draft:
        return nil
    }
}

private func activityActionTitle(_ action:ActivityLogAction) -> String {
    switch action {
    case .created:return "Создание"
    case .updated:return "Изменение"
    case .archived:return "Архивирование"
    case .restored:return "Восстановление"
    case .deleted:return "Удаление"
    case .reordered:return "Изменение порядка"
    case .moved:return "Перемещение"
    case .duplicated:return "Дублирование"
    case .imported:return "Импорт"
    case .activated:return "Активация"
    case .deactivated:return "Деактивация"
    case .statusChanged:return "Изменение статуса"
    case .assigneeChanged:return "Изменение ответственного"
    case .deadlineChanged:return "Изменение срока"
    case .priorityChanged:return "Изменение приоритета"
    case .stageChanged:return "Изменение этапа"
    case .sprintChanged:return "Изменение спринта"
    case .releaseChanged:return "Изменение релиза"
    case .dependencyAdded:return "Добавление зависимости"
    case .dependencyRemoved:return "Удаление зависимости"
    case .blocked:return "Блокировка"
    case .unblocked:return "Снятие блокировки"
    case .commentAdded:return "Добавление комментария"
    case .commentUpdated:return "Изменение комментария"
    case .commentDeleted:return "Удаление комментария"
    case .materialAdded:return "Добавление материала"
    case .materialUpdated:return "Изменение материала"
    case .materialRemoved:return "Удаление материала"
    case .membershipChanged:return "Изменение состава"
    case .ownershipChanged:return "Передача ответственности"
    case .planSaved:return "Сохранение плана"
    case .planDeleted:return "Удаление плана"
    }
}

private func activityEntityTitle(_ kind:ActivityLogEntityKind) -> String {
    switch kind {
    case .workspace:return "рабочее пространство"
    case .project:return "проект"
    case .teamMember:return "участник"
    case .projectMember:return "участник проекта"
    case .stage:return "этап"
    case .stageCollection:return "этапы"
    case .sprint:return "спринт"
    case .release:return "релиз"
    case .task:return "задача"
    case .taskDependency:return "зависимость задач"
    case .note:return "заметка"
    case .noteCollection:return "заметки"
    case .material:return "материал"
    case .materialCollection:return "материалы"
    case .comment:return "комментарий"
    case .dayPlan:return "план дня"
    case .message:return "сообщение"
    case .draft:return "черновик"
    }
}

private func activityEntitySymbol(_ kind:ActivityLogEntityKind) -> String {
    switch kind {
    case .workspace:return "square.grid.2x2"
    case .project:return "folder.fill"
    case .teamMember,.projectMember:return "person.2.fill"
    case .stage,.stageCollection:return "square.stack.3d.up.fill"
    case .sprint:return "figure.run"
    case .release:return "shippingbox.fill"
    case .task:return "checklist"
    case .taskDependency:return "link"
    case .note,.noteCollection:return "note.text"
    case .material,.materialCollection:return "doc.fill"
    case .comment,.message:return "bubble.left.fill"
    case .dayPlan:return "calendar"
    case .draft:return "square.and.pencil"
    }
}

private func activityEntityTint(_ kind:ActivityLogEntityKind) -> Color {
    switch kind {
    case .workspace,.project,.task,.taskDependency:return .blue
    case .teamMember,.projectMember:return .indigo
    case .stage,.stageCollection,.sprint,.release:return .purple
    case .note,.noteCollection,.comment,.message:return .teal
    case .material,.materialCollection:return .orange
    case .dayPlan:return .green
    case .draft:return .secondary
    }
}

private func activityActorTitle(_ entry:ActivityLogEntry) -> String {
    let stored = entry.actorDisplayName.trimmingCharacters(in:.whitespacesAndNewlines)
    if !stored.isEmpty { return stored }
    switch entry.actorKind {
    case .localAdministrator:return "Локальный администратор"
    case .member:return "Автор не указан"
    case .system:return "Система"
    }
}

private func activitySourceTitle(_ source:ActivityLogSource) -> String {
    switch source {
    case .localUser:return "в приложении"
    case .automation:return "автоматизация"
    case .importProcess:return "импорт"
    case .recovery:return "восстановление"
    case .migration:return "миграция"
    case .system:return "система"
    }
}

private func activityChangesSummary(_ entry:ActivityLogEntry) -> String? {
    let safeLabels:[String:String] = [
        "title":"Название","name":"Название","displayName":"Имя",
        "status":"Статус","assignee":"Ответственный","assigneeID":"Ответственный",
        "state":"Состояние","workflowState":"Состояние процесса",
        "dueDate":"Срок","due_date":"Срок","deadline":"Срок","startDate":"Начало",
        "priority":"Приоритет","stage":"Этап","stageID":"Этап",
        "sprint":"Спринт","sprintID":"Спринт","release":"Релиз","releaseID":"Релиз",
        "archived":"Архив","isArchived":"Архив","isPinned":"Закрепление",
        "blocked":"Блокировка","isBlocked":"Блокировка","blockReason":"Причина блокировки",
        "role":"Роль","responsibility":"Роль","owner":"Ответственный","position":"Порядок",
        "storyPoints":"Story points","remainingMinutes":"Оценка, мин",
        "predecessorIDs":"Зависимости","count":"Количество","draftCount":"Черновики",
        "days":"Сдвиг, дней","initialStageCount":"Создано этапов","value":"Значение"
    ]
    let values = entry.changedFields.compactMap { key,change -> (String,String)? in
        guard let label = safeLabels[key] else { return nil }
        let old = activityFieldValue(change.oldValue,key:key)
        let new = activityFieldValue(change.newValue,key:key)
        guard old != new else { return nil }
        return (label,"\(label): \(old) → \(new)")
    }
    .sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
    guard !values.isEmpty else { return nil }
    let visible = values.prefix(2).map(\.1).joined(separator:"; ")
    return values.count > 2 ? "\(visible); ещё \(values.count-2)" : visible
}

private func activityFieldValue(_ value:String?,key:String) -> String {
    guard let value else { return "—" }
    let normalized = value.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !normalized.isEmpty else { return "—" }
    switch (key,normalized) {
    case ("status","todo"):return "В работе"
    case ("status","done"):return "Выполнено"
    case ("status","archived"):return "Архивировано"
    case ("priority","1"):return "Высокий"
    case ("priority","2"):return "Обычный"
    case ("priority","3"):return "Низкий"
    case ("workflowState","automatic"):return "Автоматически"
    case ("workflowState","backlog"):return "Бэклог"
    case ("workflowState","ready"):return "Готово к работе"
    case ("workflowState","in_progress"):return "В работе"
    case ("workflowState","review"):return "Проверка"
    case ("workflowState","testing"):return "Тестирование"
    case ("workflowState","paused"):return "Приостановлено"
    case (_,"true"):return "Да"
    case (_,"false"):return "Нет"
    default:break
    }
    if normalized.count <= 48 { return normalized }
    return String(normalized.prefix(47))+"…"
}

private func activityRelativeDate(_ timestamp:String) -> String {
    guard let date = PlannerClock.timestampDate(timestamp) else { return "Дата неизвестна" }
    return overviewRelativeDate(date)
}

private func activityFullDate(_ timestamp:String) -> String {
    guard let date = PlannerClock.timestampDate(timestamp) else { return timestamp }
    return overviewFullDate(date)
}

private struct ProjectOverviewNotesCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let notes:[ProjectNote]
    let showAll:()->Void

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"note.text",tint:.teal,size:32)
                    Text("Последние заметки").plannerFont(size:15,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength:layout.scaled(8))
                    Button("Все заметки",action:showAll)
                        .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                        .foregroundStyle(PlannerTheme.blue)
                }
                if notes.isEmpty {
                    Button("Добавить требования, решение, риск или итог встречи",action:showAll)
                        .buttonStyle(.plain).plannerFont(size:10).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                } else {
                    VStack(spacing:0) {
                        ForEach(notes) { note in
                            Button(action:showAll) {
                                HStack(spacing:layout.scaled(10)) {
                                    IconTile(
                                        symbol:overviewNoteSymbol(note.kind),
                                        tint:overviewNoteTint(note.kind),size:29
                                    )
                                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                                        HStack(spacing:layout.scaled(5)) {
                                            Text(note.title).plannerFont(size:9,weight:.medium).lineLimit(1)
                                            if note.is_pinned {
                                                Image(systemName:"pin.fill").plannerFont(size:7).foregroundStyle(.orange)
                                            }
                                        }
                                        Text(noteSubtitle(note)).plannerFont(size:8).foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength:layout.scaled(8))
                                    Text(overviewTimestamp(note.updated_at,note.created_at))
                                        .plannerFont(size:8).foregroundStyle(.secondary).fixedSize()
                                }
                                .padding(.vertical,layout.scaled(7))
                                .frame(maxWidth:.infinity,alignment:.leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(noteAccessibilityLabel(note))
                            .accessibilityValue("Изменено \(overviewTimestamp(note.updated_at,note.created_at))")
                            .accessibilityHint("Открыть заметки проекта")
                            if note.id != notes.last?.id {
                                Divider().padding(.leading,layout.scaled(39))
                            }
                        }
                    }
                }
            }
        }
    }

    private func noteSubtitle(_ note:ProjectNote) -> String {
        let owner = noteOwner(note)
        return owner.isEmpty ? overviewNoteKindTitle(note.kind) : "\(overviewNoteKindTitle(note.kind)) · \(owner)"
    }

    private func noteAccessibilityLabel(_ note:ProjectNote) -> String {
        let owner = noteOwner(note)
        let ownerText = owner.isEmpty ? "Ответственный не указан" : "Ответственный \(owner)"
        return "\(overviewNoteKindTitle(note.kind)): \(note.title). \(ownerText)"
    }

    private func noteOwner(_ note:ProjectNote) -> String {
        if let owner = model.noteTeamOwner(noteID:note.id) {
            return owner.isActive ? owner.displayName : "\(owner.displayName) (деактивирован)"
        }
        let historical = model.inactiveHistoricalTeamMembers(
            targetKind:.note,targetID:note.id,responsibilities:[.noteOwner]
        )
        if !historical.isEmpty {
            return "Ранее: \(historical.map { "\($0.displayName) (деактивирован)" }.joined(separator:", "))"
        }
        if model.hasTeamAssignmentHistory(
            targetKind:.note,targetID:note.id,
            responsibilities:[.noteOwner]
        ) { return "" }
        return note.owner.trimmingCharacters(in:.whitespacesAndNewlines)
    }
}

private struct ProjectOverviewWorkloadCard:View {
    @Environment(\.plannerLayout) private var layout
    let items:[ProjectOverviewWorkload]
    let showAll:()->Void
    let openWorkload:(ProjectOverviewWorkload)->Void

    var body:some View {
        let visibleItems = Array(items.prefix(4))
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"person.2.fill",tint:.indigo,size:32)
                    VStack(alignment:.leading,spacing:layout.scaled(2)) {
                        Text("Загрузка команды").plannerFont(size:15,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                        Text("Активные задачи и оценка остатка")
                            .plannerFont(size:8).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:layout.scaled(8))
                    Button("Открыть план",action:showAll)
                        .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                        .foregroundStyle(PlannerTheme.blue)
                }

                if visibleItems.isEmpty {
                    Text("Активных задач пока нет. Новая работа появится здесь после создания задачи.")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                        .lineSpacing(layout.scaled(3)).fixedSize(horizontal:false,vertical:true)
                        .padding(.vertical,layout.scaled(5))
                } else {
                    VStack(spacing:0) {
                        ForEach(visibleItems) { item in
                            workloadRow(item)
                            if item.id != visibleItems.last?.id {
                                Divider().padding(.leading,layout.scaled(39))
                            }
                        }
                    }
                    if items.count > visibleItems.count {
                        Button("Ещё \(items.count-visibleItems.count) в полном плане",action:showAll)
                            .buttonStyle(.plain).plannerFont(size:8,weight:.semibold)
                            .foregroundStyle(PlannerTheme.blue)
                    }
                }
            }
        }
    }

    private func workloadRow(_ item:ProjectOverviewWorkload) -> some View {
        let tint:Color = item.assignee == nil ? .orange : .indigo
        let title = item.assignee ?? "Без ответственного"
        let taskLabel = taskCountForm(
            item.taskCount,one:"активная задача",few:"активные задачи",many:"активных задач"
        )
        return Button { openWorkload(item) } label: {
            VStack(alignment:.leading,spacing:layout.scaled(6)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(
                        symbol:item.assignee == nil ? "person.crop.circle.badge.questionmark" : "person.fill",
                        tint:tint,size:29
                    )
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text(title).plannerFont(size:9,weight:.medium).lineLimit(1)
                        Text("\(item.taskCount) \(taskLabel)")
                        .plannerFont(size:8).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength:layout.scaled(8))
                    VStack(alignment:.trailing,spacing:layout.scaled(2)) {
                        Text(PlannerTheme.duration(item.remainingMinutes))
                            .plannerFont(size:9,weight:.semibold)
                        Text("осталось").plannerFont(size:7).foregroundStyle(.secondary)
                    }
                    Image(systemName:"chevron.right")
                        .plannerFont(size:8,weight:.semibold).foregroundStyle(.tertiary)
                }
                GeometryReader { proxy in
                    let fraction = CGFloat(item.remainingMinutes)/CGFloat(max(1,maximumMinutes))
                    ZStack(alignment:.leading) {
                        Capsule().fill(Color.primary.opacity(0.06))
                        Capsule().fill(tint.opacity(0.78))
                            .frame(width:max(layout.scaled(5),proxy.size.width*fraction))
                    }
                }
                .frame(height:layout.scaled(3))
                .padding(.leading,layout.scaled(39))
            }
            .padding(.vertical,layout.scaled(7))
            .frame(maxWidth:.infinity,alignment:.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("\(title), \(item.taskCount) \(taskLabel)")
        .accessibilityValue("Осталось \(PlannerTheme.duration(item.remainingMinutes))")
        .accessibilityHint("Открыть эти задачи в плане проекта")
    }

    private var maximumMinutes:Int {
        max(1,items.map(\.remainingMinutes).max() ?? 1)
    }
}

@MainActor private struct ProjectOverviewMaterialsCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let materials:[ProjectMaterial]
    let showAll:()->Void

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"doc.on.doc",tint:.purple,size:32)
                    Text("Последние материалы").plannerFont(size:15,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength:layout.scaled(8))
                    Button("Все файлы",action:showAll)
                        .buttonStyle(.plain).plannerFont(size:9,weight:.semibold)
                        .foregroundStyle(PlannerTheme.blue)
                }
                if materials.isEmpty {
                    Button("Добавить документы и рабочие файлы",action:showAll)
                        .buttonStyle(.plain).plannerFont(size:10).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                } else {
                    VStack(spacing:0) {
                        ForEach(materials) { material in
                            materialRow(material)
                            if material.id != materials.last?.id {
                                Divider().padding(.leading,layout.scaled(39))
                            }
                        }
                    }
                }
            }
        }
    }

    private func materialRow(_ material:ProjectMaterial) -> some View {
        Button { open(material) } label: {
            HStack(spacing:layout.scaled(10)) {
                IconTile(
                    symbol:overviewMaterialSymbol(material),
                    tint:overviewMaterialTint(material),size:29
                )
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text(material.display_name).plannerFont(size:9,weight:.medium)
                        .lineLimit(1).truncationMode(.middle)
                    Text("\(ByteCountFormatter.string(fromByteCount:max(0,material.byte_size),countStyle:.file)) · \(overviewTimestamp(material.updated_at,material.created_at))")
                        .plannerFont(size:8).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength:layout.scaled(8))
                Image(systemName:materialActionSymbol(material))
                    .plannerFont(size:8,weight:.semibold).foregroundStyle(.tertiary)
            }
            .padding(.vertical,layout.scaled(7))
            .frame(maxWidth:.infinity,alignment:.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Материал \(material.display_name)")
        .accessibilityValue(
            "Размер \(ByteCountFormatter.string(fromByteCount:max(0,material.byte_size),countStyle:.file)). Изменено \(overviewTimestamp(material.updated_at,material.created_at))"
        )
        .accessibilityHint(materialActionHint(material))
    }

    private func open(_ material:ProjectMaterial) {
        if model.projectMaterialAvailability(for:material) == .available {
            model.openProjectMaterial(material)
        } else {
            showAll()
        }
    }
    private func materialActionSymbol(_ material:ProjectMaterial) -> String {
        model.projectMaterialAvailability(for:material) == .available ? "arrow.up.right" : "chevron.right"
    }
    private func materialActionHint(_ material:ProjectMaterial) -> String {
        model.projectMaterialAvailability(for:material) == .available
            ? "Открыть связанный файл" : "Открыть материалы и восстановить связь с файлом"
    }
}

private func overviewChangeSymbol(_ kind:ProjectOverviewChangeKind) -> String {
    switch kind {
    case .project:return "folder.fill"
    case .stage:return "square.stack.3d.up.fill"
    case .task:return "checkmark.square.fill"
    case .note:return "note.text"
    case .material:return "doc.fill"
    }
}

private func overviewChangeTint(_ kind:ProjectOverviewChangeKind) -> Color {
    switch kind {
    case .project,.task:return .blue
    case .stage:return .purple
    case .note:return .teal
    case .material:return .orange
    }
}

private func overviewChangeLabel(_ kind:ProjectOverviewChangeKind) -> String {
    switch kind {
    case .project:return "Изменён проект"
    case .stage:return "Изменён этап"
    case .task:return "Изменена задача"
    case .note:return "Изменена заметка"
    case .material:return "Изменён материал"
    }
}

private func overviewNoteKindTitle(_ kind:ProjectNoteKind) -> String {
    switch kind {
    case .general:return "Заметка"
    case .requirement:return "Требование"
    case .decision:return "Решение"
    case .risk:return "Риск"
    case .meeting:return "Итоги встречи"
    }
}

private func overviewNoteSymbol(_ kind:ProjectNoteKind) -> String {
    switch kind {
    case .general:return "note.text"
    case .requirement:return "checklist"
    case .decision:return "arrow.triangle.branch"
    case .risk:return "exclamationmark.triangle.fill"
    case .meeting:return "person.2.fill"
    }
}

private func overviewNoteTint(_ kind:ProjectNoteKind) -> Color {
    switch kind {
    case .general:return .teal
    case .requirement:return .blue
    case .decision:return .purple
    case .risk:return .orange
    case .meeting:return .green
    }
}

private func overviewMaterialType(_ material:ProjectMaterial) -> UTType? {
    if !material.content_type.isEmpty,let type = UTType(material.content_type) { return type }
    let fileExtension = URL(fileURLWithPath:material.display_name).pathExtension
    return fileExtension.isEmpty ? nil : UTType(filenameExtension:fileExtension)
}

private func overviewMaterialSymbol(_ material:ProjectMaterial) -> String {
    guard let type = overviewMaterialType(material) else { return "doc.fill" }
    if type.conforms(to:.pdf) { return "doc.richtext.fill" }
    if type.conforms(to:.image) { return "photo.fill" }
    if type.conforms(to:.audio) { return "waveform" }
    if type.conforms(to:.movie) { return "film.fill" }
    if type.conforms(to:.archive) { return "archivebox.fill" }
    if type.conforms(to:.text) { return "doc.text.fill" }
    return "doc.fill"
}

private func overviewMaterialTint(_ material:ProjectMaterial) -> Color {
    guard let type = overviewMaterialType(material) else { return .blue }
    if type.conforms(to:.pdf) { return .red }
    if type.conforms(to:.image) { return .blue }
    if type.conforms(to:.audio) { return .purple }
    if type.conforms(to:.movie) { return .pink }
    if type.conforms(to:.archive) { return .orange }
    if type.conforms(to:.text) { return .teal }
    return .blue
}

private func overviewTimestamp(_ values:String...) -> String {
    guard let date = values.compactMap(PlannerClock.timestampDate).max() else { return "Дата неизвестна" }
    return overviewRelativeDate(date)
}

private func overviewRelativeDate(_ date:Date,now:Date = Date()) -> String {
    let calendar = Calendar.current
    let time = PlannerTheme.dateLabel(date,format:"HH:mm")
    if calendar.isDate(date,inSameDayAs:now) { return "Сегодня, \(time)" }
    if let yesterday = calendar.date(byAdding:.day,value:-1,to:now),
       calendar.isDate(date,inSameDayAs:yesterday) { return "Вчера, \(time)" }
    return PlannerTheme.dateLabel(date,format:"d MMM, HH:mm")
}

private func overviewFullDate(_ date:Date) -> String {
    PlannerTheme.dateLabel(date,format:"d MMMM yyyy, HH:mm")
}

@MainActor private struct ProjectProgressDashboardCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let summary:ProjectSummary
    let project:String

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(15)) {
                HStack(spacing:layout.scaled(9)) {
                    IconTile(symbol:"chart.pie.fill",tint:model.projectTint(named:project),size:31)
                    Text("Прогресс проекта").plannerFont(size:14,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                }
                HStack(spacing:layout.scaled(20)) {
                    ProjectProgressRing(progress:summary.progress,hasPlannedTasks:summary.plannedCount > 0,size:82)
                    VStack(alignment:.leading,spacing:layout.scaled(9)) {
                        ProjectLegendRow(color:.green,title:"Завершено",value:summary.completedCount)
                        ProjectLegendRow(color:.blue,title:"В работе",value:summary.activeCount)
                        if summary.archivedCount > 0 {
                            ProjectLegendRow(color:.secondary,title:"Архив — вне расчёта",value:summary.archivedCount)
                        }
                    }
                }
                Divider()
                HStack {
                    Text("Оценка оставшейся работы").plannerFont(size:9).foregroundStyle(.secondary)
                    Spacer()
                    Text(summary.remainingMinutes > 0 ? PlannerTheme.duration(summary.remainingMinutes) : "—")
                        .plannerFont(size:10,weight:.semibold)
                }
            }
        }
        .accessibilityElement(children:.combine)
        .accessibilityLabel(progressAccessibilityLabel)
    }

    private var progressAccessibilityLabel:String {
        let progress = summary.plannedCount > 0
            ? "Готовность \(Int((summary.progress*100).rounded())) процентов."
            : "Готовность пока не рассчитана."
        let remaining = summary.remainingMinutes > 0
            ? "Оценка оставшейся работы \(PlannerTheme.duration(summary.remainingMinutes))."
            : "Оценка оставшейся работы не указана."
        let base = "Прогресс проекта. \(progress) Выполнено \(summary.completedCount) из \(summary.plannedCount). В работе \(summary.activeCount). \(remaining)"
        return summary.archivedCount > 0
            ? "\(base) В архиве \(summary.archivedCount), архив не учитывается в прогрессе."
            : base
    }
}

private struct ProjectLegendRow:View {
    @Environment(\.plannerLayout) private var layout
    let color:Color
    let title:String
    let value:Int
    var body:some View {
        HStack(spacing:layout.scaled(7)) {
            Circle().fill(color).frame(width:layout.scaled(7),height:layout.scaled(7)).accessibilityHidden(true)
            Text(title).plannerFont(size:9).foregroundStyle(.secondary)
                .lineLimit(2).fixedSize(horizontal:false,vertical:true)
            Spacer()
            Text("\(value)").plannerFont(size:9,weight:.semibold)
        }
    }
}

@MainActor private struct ProjectNextTaskCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask?
    let today:String
    let emptyText:String

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(9)) {
                    IconTile(symbol:"flag.fill",tint:.orange,size:31)
                    VStack(alignment:.leading,spacing:layout.scaled(2)) {
                        Text("Ближайшая задача").plannerFont(size:14,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                        Text("По сроку и приоритету").plannerFont(size:8).foregroundStyle(.secondary)
                    }
                }
                if let task {
                    Button { model.showTaskDetails(task) } label: {
                        VStack(alignment:.leading,spacing:layout.scaled(7)) {
                            Text(task.title).plannerFont(size:11,weight:.semibold).lineLimit(3).multilineTextAlignment(.leading)
                            if let parent = model.parent(of:task) {
                                Label(parent.title,systemImage:"arrow.turn.up.left")
                                    .plannerFont(size:8).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Text(projectDueLabel(task,today:today)).plannerFont(size:9).foregroundStyle(deadlineColor(task))
                            if !task.result.isEmpty {
                                Text(task.result).plannerFont(size:9).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                            }
                            HStack {
                                MetadataBadge(text:"Оценка: \(PlannerTheme.duration(task.minutes))")
                                Spacer()
                                Image(systemName:"chevron.right").plannerFont(size:9,weight:.semibold).foregroundStyle(.tertiary)
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                } else {
                    Text(emptyText)
                        .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                }
            }
        }
    }

    private func deadlineColor(_ task:PlannerTask) -> Color {
        switch projectDeadlineBucket(task,today:today) {
        case .past,.today,.invalidDeadline:return .orange
        case .soon,.later,.withoutDeadline:return .secondary
        }
    }
}

@MainActor private struct ProjectAttentionCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let tasks:[PlannerTask]
    let today:String

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                HStack(spacing:layout.scaled(9)) {
                    IconTile(symbol:tasks.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill",
                             tint:tasks.isEmpty ? .green : .orange,size:31)
                    Text("Требуют внимания").plannerFont(size:14,weight:.semibold)
                    Spacer()
                    if !tasks.isEmpty { MetadataBadge(text:"\(tasks.count)",color:.orange) }
                }
                if tasks.isEmpty {
                    Text("Нет заблокированных, просроченных задач и срочных пунктов без даты.")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                } else {
                    VStack(spacing:0) {
                        ForEach(Array(tasks.prefix(3))) { task in
                            ProjectInsightTaskRow(task:task,subtitle:attentionReason(task),tint:.orange)
                            if task.id != tasks.prefix(3).last?.id { Divider().padding(.vertical,layout.scaled(7)) }
                        }
                    }
                }
            }
        }
    }

    private func attentionReason(_ task:PlannerTask) -> String {
        switch model.blockedState(for:task) {
        case .manual(let reason):return "Заблокировано: \(reason)"
        case .dependencies(let ids):return dependencyBlockSummary(ids,model:model)
        case .manualAndDependencies(let reason,let ids):
            return "\(reason) · \(dependencyBlockSummary(ids,model:model))"
        case .unblocked:break
        }
        switch projectDeadlineBucket(task,today:today) {
        case .invalidDeadline:return "Некорректный срок"
        case .past:return "Срок прошёл"
        case .today:return "Срок сегодня"
        case .soon,.later,.withoutDeadline:return "Высокий приоритет без срока"
        }
    }
}

@MainActor private struct ProjectUpcomingTasksCard:View {
    @Environment(\.plannerLayout) private var layout
    let tasks:[PlannerTask]
    let today:String

    var body:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                HStack(spacing:layout.scaled(9)) {
                    IconTile(symbol:"bolt.fill",tint:.orange,size:31)
                    Text("Следующие активные задачи").plannerFont(size:14,weight:.semibold)
                }
                if tasks.isEmpty {
                    Text("Список пуст.").plannerFont(size:10).foregroundStyle(.secondary)
                } else {
                    VStack(spacing:0) {
                        ForEach(Array(tasks.enumerated()),id:\.element.id) { index,task in
                            ProjectInsightTaskRow(task:task,subtitle:projectDueLabel(task,today:today),tint:.blue,number:index+1)
                            if task.id != tasks.last?.id { Divider().padding(.vertical,layout.scaled(7)) }
                        }
                    }
                }
            }
        }
    }
}

@MainActor private struct ProjectInsightTaskRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask
    let subtitle:String
    let tint:Color
    var number:Int? = nil

    var body:some View {
        Button { model.showTaskDetails(task) } label: {
            HStack(alignment:.center,spacing:layout.scaled(9)) {
                if let number {
                    Text("\(number)").plannerFont(size:8,weight:.semibold).foregroundStyle(tint)
                        .frame(width:layout.scaled(20),height:layout.scaled(20)).background(tint.opacity(0.1),in:Circle())
                }
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text(task.title).plannerFont(size:9,weight:.medium).lineLimit(2).multilineTextAlignment(.leading)
                    if let parent = model.parent(of:task) {
                        Text("В задаче «\(parent.title)»").plannerFont(size:7).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(subtitle).plannerFont(size:8).foregroundStyle(tint).lineLimit(1)
                }
                Spacer(minLength:layout.scaled(5))
                Image(systemName:"chevron.right").plannerFont(size:8,weight:.semibold).foregroundStyle(.tertiary)
            }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

@MainActor private struct ProjectTaskRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask
    var showsSubtaskDisclosure:Bool = false
    var subtaskExpanded:Bool = false
    var onToggleSubtasks:(()->Void)? = nil
    @State private var confirmArchive = false

    var body:some View {
        HStack(alignment:.center,spacing:layout.scaled(13)) {
            if task.parent_task_id != nil {
                Image(systemName:"arrow.turn.down.right")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.tertiary)
                    .frame(width:layout.scaled(22),height:layout.scaled(40))
                    .accessibilityHidden(true)
            }
            if showsSubtaskDisclosure {
                Group {
                    if let onToggleSubtasks {
                        Button(action:onToggleSubtasks) {
                            Image(systemName:subtaskExpanded ? "chevron.down" : "chevron.right")
                                .plannerFont(size:9,weight:.semibold).foregroundStyle(.secondary)
                                .frame(width:layout.scaled(28),height:layout.scaled(40))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(subtaskExpanded ? "Свернуть подзадачи" : "Развернуть подзадачи")
                        .accessibilityValue("\(model.subtaskProgress(of:task).completed) из \(model.subtaskProgress(of:task).total) выполнено")
                    } else {
                        Color.clear.frame(width:layout.scaled(28),height:layout.scaled(40)).accessibilityHidden(true)
                    }
                }
            }
            Button { model.toggle(task) } label: {
                Image(systemName:task.status == "done" ? "checkmark.circle.fill" : "circle")
                    .plannerFont(size:21,weight:.light)
                    .foregroundStyle(task.status == "done" ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width:layout.scaled(40),height:layout.scaled(40))
            }.buttonStyle(.plain)
                .disabled(mutationUnavailable)
                .help(mutationDenialReason ?? "Изменить состояние задачи")
                .accessibilityHint(mutationDenialReason ?? "Изменяет состояние задачи")
                .accessibilityLabel(
                    task.status == "done"
                        ? "Вернуть задачу \(task.title) в работу"
                        : "Отметить задачу \(task.title) выполненной"
                )
            Button { model.showTaskDetails(task) } label: {
                HStack(alignment:.center,spacing:layout.scaled(12)) {
                    VStack(alignment:.leading,spacing:layout.scaled(6)) {
                        Text(task.title).plannerFont(size:13,weight:.medium).strikethrough(task.status == "done")
                            .lineLimit(2).multilineTextAlignment(.leading)
                        HStack(spacing:layout.scaled(6)) {
                            MetadataBadge(text:PlannerTheme.duration(task.minutes))
                            MetadataBadge(text:priorityText,color:task.priority == 1 ? .orange : .secondary)
                            if !task.due_date.isEmpty {
                                MetadataBadge(text:deadlineLabel,color:deadlineColor)
                            }
                        }
                        if model.subtaskProgress(of:task).total > 0 {
                            SubtaskProgressSummaryView(progress:model.subtaskProgress(of:task))
                        }
                    }
                    Spacer(minLength:layout.scaled(8))
                    Image(systemName:"chevron.right").plannerFont(size:11,weight:.semibold).foregroundStyle(.tertiary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
                Button("Открыть карточку") { model.showTaskDetails(task) }
                Button("Изменить") { model.edit(task) }
                    .disabled(mutationUnavailable)
                Button(task.status == "done" ? "Вернуть в работу" : "Завершить") { model.toggle(task) }
                    .disabled(mutationUnavailable)
                Divider()
                Button("В архив…",role:.destructive) { confirmArchive = true }
                    .disabled(mutationUnavailable)
            } label: {
                Image(systemName:"ellipsis").plannerFont(size:15)
                    .frame(width:layout.scaled(40),height:layout.scaled(40))
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Действия с задачей \(task.title)")
                .help(mutationDenialReason ?? "Действия с задачей")
                .accessibilityHint(mutationDenialReason ?? "Открывает доступные действия с задачей")
        }.padding(.horizontal,layout.scaled(20)).padding(.vertical,layout.scaled(14))
            .confirmationDialog("Переместить задачу в архив?",isPresented:$confirmArchive,titleVisibility:.visible) {
                Button("Переместить в архив",role:.destructive) { model.archive(task) }
                    .disabled(mutationUnavailable)
                Button("Отмена",role:.cancel) {}
        } message: {
            if model.subtasks(of:task,includeArchived:true).isEmpty {
                Text("Запись останется в архиве. Связанные планы потребуется пересобрать.")
            } else {
                Text("Задача и все её подзадачи исчезнут из рабочих экранов. Состояния подзадач сохранятся до восстановления родителя.")
            }
        }
    }

    private var priorityText:String { task.priority == 1 ? "Высокий" : task.priority == 3 ? "Низкий" : "Обычный" }
    private var isOverdue:Bool {
        task.status == "todo" && projectDeadlineBucket(task,today:PlannerClock.day()) == .past
    }
    private var deadlineColor:Color {
        isOverdue || projectDeadlineBucket(task,today:PlannerClock.day()) == .invalidDeadline ? .orange : .secondary
    }
    private var deadlineLabel:String {
        projectDueLabel(task,today:PlannerClock.day())
    }
    private var mutationUnavailable:Bool {
        !model.canMutatePlanning(task:task) || model.isTaskFamilyMutationPending(task)
    }
    private var mutationDenialReason:String? { model.taskMutationAuthorizationReason(task) }
}

func projectMaterialScrollAnchor(_ materialID:Int64) -> String {
    "project-material-\(materialID)"
}

@MainActor private struct ProjectMaterialsView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let project:String
    let availableWidth:CGFloat
    let revealMaterial:(Int64)->Void
    @State private var isDropTargeted = false
    @State private var materialToRemove:ProjectMaterial?
    @State private var highlightedMaterialID:Int64?

    private var materials:[ProjectMaterial] { model.materials(in:project) }
    private var operationPending:Bool { model.isProjectMaterialOperationPending(project:project) }
    private var mutationsBlocked:Bool { !model.canEditProjectContent(project:project) }
    private var mutationDenialReason:String? {
        guard let record = model.projectRecord(named:project) else { return "Проект больше не найден." }
        if record.isArchived { return "Сначала восстанови проект из архива, затем изменяй материалы." }
        return model.authorizationReason(for:.editProjectContent,projectID:record.id)
    }
    private var totalBytes:Int64 {
        materials.reduce(0) { total,material in
            let (sum,overflow) = total.addingReportingOverflow(max(0,material.byte_size))
            return overflow ? Int64.max : sum
        }
    }
    private var unavailableCount:Int {
        materials.filter { material in
            switch model.projectMaterialAvailability(for:material) {
            case .missing,.permissionDenied,.invalidBookmark:return true
            case .checking,.available:return false
            }
        }.count
    }
    private var contentWidth:CGFloat {
        max(0,min(availableWidth,layout.scaled(1_500))-layout.scaled(56))
    }
    private var sideRailWidth:CGFloat { layout.scaled(320) }
    private var railGap:CGFloat { layout.scaled(18) }
    private var minimumListWidth:CGFloat { layout.scaled(590) }
    private var usesWideLayout:Bool {
        contentWidth >= minimumListWidth+sideRailWidth+railGap
    }
    private var wideListWidth:CGFloat {
        max(minimumListWidth,contentWidth-sideRailWidth-railGap)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:layout.scaled(18)) {
            materialsHeader
            if usesWideLayout {
                HStack(alignment:.top,spacing:railGap) {
                    materialsList.frame(width:wideListWidth)
                    VStack(spacing:layout.scaled(16)) {
                        dropCard
                        storageNote
                    }
                    .frame(width:sideRailWidth)
                }
            } else {
                VStack(spacing:layout.scaled(16)) {
                    dropCard
                    materialsList
                    storageNote
                }
            }
        }
        .confirmationDialog(
            "Удалить файл из проекта?",
            isPresented:Binding(
                get:{ materialToRemove != nil },
                set:{ if !$0 { materialToRemove = nil } }
            ),
            titleVisibility:.visible
        ) {
            Button("Удалить из проекта",role:.destructive) {
                guard let material = materialToRemove else { return }
                materialToRemove = nil
                model.removeProjectMaterial(material)
            }
            .disabled(mutationsBlocked)
            Button("Отмена",role:.cancel) { materialToRemove = nil }
        } message: {
            Text("Связь с проектом будет удалена. Оригинальный файл останется на своём месте и не изменится.")
        }
        .onAppear(perform:applyPendingMaterialRoute)
        .onChange(of:model.pendingProjectContentRoute) { _ in applyPendingMaterialRoute() }
    }

    private var materialsHeader:some View {
        PlannerCard(padding:19) {
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(16)) {
                    materialsIdentity
                    Spacer(minLength:layout.scaled(16))
                    headerBadges
                    addButton
                }
                VStack(alignment:.leading,spacing:layout.scaled(14)) {
                    materialsIdentity
                    HStack(spacing:layout.scaled(10)) {
                        headerBadges
                        Spacer(minLength:layout.scaled(8))
                        addButton
                    }
                }
            }
        }
    }

    private var materialsIdentity:some View {
        HStack(spacing:layout.scaled(12)) {
            IconTile(symbol:"folder.fill",tint:.purple,size:42)
            VStack(alignment:.leading,spacing:layout.scaled(5)) {
                Text("Материалы проекта").plannerFont(size:18,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("Документы и другие рабочие файлы, связанные с проектом «\(project)».")
                    .plannerFont(size:11).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private var headerBadges:some View {
        HStack(spacing:layout.scaled(7)) {
            MetadataBadge(
                text:"\(materials.count) \(taskCountForm(materials.count,one:"файл",few:"файла",many:"файлов"))",
                color:.purple
            )
            MetadataBadge(text:byteSizeLabel(totalBytes),color:.secondary)
            if unavailableCount > 0 {
                MetadataBadge(
                    text:"Недоступно: \(unavailableCount)",
                    color:.orange,
                    accessibilityText:"Недоступных файлов: \(unavailableCount)"
                )
            }
        }
    }

    private var addButton:some View {
        Button { model.chooseProjectMaterials(for:project) } label: {
            if operationPending {
                HStack(spacing:layout.scaled(8)) {
                    ProgressView().controlSize(.small)
                    Text("Обрабатываю…")
                }
            } else {
                Label("Добавить файлы",systemImage:"plus")
            }
        }
        .buttonStyle(PlannerPrimaryStyle())
        .disabled(!model.dataReady || operationPending || mutationsBlocked)
        .help(mutationDenialReason ?? "Добавить файлы")
        .accessibilityHint(mutationDenialReason ?? "Открывает окно выбора одного или нескольких файлов")
    }

    private var materialsList:some View {
        PlannerCard(padding:0) {
            VStack(alignment:.leading,spacing:0) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"doc.on.doc",tint:.purple,size:32)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text("Файлы").plannerFont(size:15,weight:.semibold)
                        Text(materials.isEmpty ? "Добавленные материалы появятся здесь." : "Открывай файлы или управляй связями с оригиналами.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(layout.scaled(18))
                Divider()
                if materials.isEmpty {
                    VStack(spacing:layout.scaled(13)) {
                        Image(systemName:"doc.badge.plus")
                            .plannerFont(size:31,weight:.light).foregroundStyle(.purple)
                            .frame(width:layout.scaled(62),height:layout.scaled(62))
                            .background(Color.purple.opacity(0.075),in:RoundedRectangle(cornerRadius:layout.scaled(19)))
                            .accessibilityHidden(true)
                        Text("Здесь пока нет материалов").plannerFont(size:16,weight:.semibold)
                        Text("Добавь файлы кнопкой или перетащи их в область загрузки. Они останутся на исходном месте.")
                            .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                            .multilineTextAlignment(.center).frame(maxWidth:layout.scaled(380))
                        Button { model.chooseProjectMaterials(for:project) } label: {
                            Label("Выбрать файлы",systemImage:"plus")
                        }
                        .disabled(!model.dataReady || operationPending || mutationsBlocked)
                        .help(mutationDenialReason ?? "Выбрать файлы")
                        .accessibilityHint(mutationDenialReason ?? "Открывает окно выбора файлов")
                    }
                    .padding(.horizontal,layout.scaled(22)).padding(.vertical,layout.scaled(36))
                    .frame(maxWidth:.infinity)
                } else {
                    LazyVStack(spacing:0) {
                        ForEach(materials) { material in
                            ProjectMaterialRow(
                                material:material,
                                availability:model.projectMaterialAvailability(for:material),
                                operationPending:operationPending,
                                isHighlighted:highlightedMaterialID == material.id,
                                requestRemoval:{ materialToRemove = material }
                            )
                            .id(projectMaterialScrollAnchor(material.id))
                            if material.id != materials.last?.id {
                                Divider().padding(.leading,layout.scaled(72))
                            }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Файлы проекта \(project)")
    }

    private var dropCard:some View {
        PlannerCard(padding:0) {
            dropCardContent
        }
        .dropDestination(for:URL.self) { urls,_ in
            guard model.dataReady,!mutationsBlocked,!operationPending,!urls.isEmpty else { return false }
            model.attachProjectFiles(urls,to:project)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted && model.dataReady && !mutationsBlocked && !operationPending
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Добавление файлов в проект \(project)")
        .accessibilityHint(mutationDenialReason ?? "Используй кнопку выбора файлов. Также сюда можно перетаскивать файлы мышью.")
    }

    private var dropCardContent:some View {
        VStack(spacing:layout.scaled(14)) {
            Image(systemName:isDropTargeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                .plannerFont(size:30,weight:.light)
                .foregroundStyle(dropTint)
                .frame(width:layout.scaled(58),height:layout.scaled(58))
                .background(dropTint.opacity(0.09),in:RoundedRectangle(cornerRadius:layout.scaled(18)))
                .accessibilityHidden(true)
            VStack(spacing:layout.scaled(5)) {
                Text(isDropTargeted ? "Отпусти, чтобы добавить" : "Перетащи файлы сюда")
                    .plannerFont(size:14,weight:.semibold).multilineTextAlignment(.center)
                Text("Можно добавить несколько файлов сразу")
                    .plannerFont(size:10).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button { model.chooseProjectMaterials(for:project) } label: {
                Label("Выбрать файлы…",systemImage:"folder")
            }
            .disabled(!model.dataReady || operationPending || mutationsBlocked)
            .help(mutationDenialReason ?? "Выбрать файлы")
            .accessibilityHint(mutationDenialReason ?? "Открывает окно выбора файлов")
        }
        .padding(layout.scaled(22))
        .frame(maxWidth:.infinity,minHeight:layout.scaled(180))
        .background(dropBackground,in:RoundedRectangle(cornerRadius:layout.scaled(20),style:.continuous))
        .overlay(dropOutline)
        .animation(.easeOut(duration:0.14),value:isDropTargeted)
    }

    private var dropOutline:some View {
        RoundedRectangle(cornerRadius:layout.scaled(20),style:.continuous)
            .strokeBorder(
                dropTint.opacity(isDropTargeted ? 0.8 : 0.24),
                style:StrokeStyle(lineWidth:layout.scaled(isDropTargeted ? 2 : 1),dash:[6,5])
            )
    }

    private var dropTint:Color { isDropTargeted ? PlannerTheme.blue : .purple }
    private var dropBackground:Color {
        isDropTargeted ? PlannerTheme.blue.opacity(0.07) : Color.primary.opacity(0.018)
    }

    private var storageNote:some View {
        PlannerCard(padding:17) {
            VStack(alignment:.leading,spacing:layout.scaled(11)) {
                HStack(spacing:layout.scaled(9)) {
                    IconTile(symbol:"link",tint:.blue,size:30)
                    Text("Как хранятся материалы").plannerFont(size:13,weight:.semibold)
                }
                Text("Планировщик сохраняет защищённую ссылку на оригинал. Удаление материала из проекта не удаляет сам файл. Если файл перемещён, связь можно восстановить через «Найти файл…».")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                Label("Резервная копия базы не содержит оригиналы файлов",systemImage:"info.circle")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }
    }

    private func byteSizeLabel(_ bytes:Int64) -> String {
        ByteCountFormatter.string(fromByteCount:max(0,bytes),countStyle:.file)
    }

    private func applyPendingMaterialRoute() {
        guard let route = model.pendingProjectContentRoute,
              route.projectName == project,route.destination == .materials,
              let materialID = route.entityID,
              materials.contains(where:{ $0.id == materialID }) else { return }
        highlightedMaterialID = materialID
        model.pendingProjectContentRoute = nil
        revealMaterial(materialID)
    }
}

@MainActor private struct ProjectMaterialRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let material:ProjectMaterial
    let availability:ProjectMaterialAvailability
    let operationPending:Bool
    let isHighlighted:Bool
    let requestRemoval:()->Void
    private var projectRecord:PlannerProject? {
        model.projectRecords.first(where:{ $0.id == material.project_id })
    }
    private var mutationDenialReason:String? {
        guard let projectRecord else { return "Проект материала больше не найден." }
        if projectRecord.isArchived { return "Сначала восстанови проект из архива, затем изменяй материалы." }
        return model.authorizationReason(for:.editProjectContent,projectID:projectRecord.id)
    }
    private var mutationsBlocked:Bool { mutationDenialReason != nil }

    var body:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(13)) {
                fileIcon
                fileIdentity
                Spacer(minLength:layout.scaled(12))
                fileMetadata
                statusBadge
                primaryAction
                actionMenu
            }
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                HStack(spacing:layout.scaled(12)) {
                    fileIcon
                    fileIdentity
                    Spacer(minLength:layout.scaled(8))
                    actionMenu
                }
                HStack(spacing:layout.scaled(10)) {
                    statusBadge
                    fileMetadata
                    Spacer(minLength:layout.scaled(8))
                    primaryAction
                }
            }
        }
        .padding(.horizontal,layout.scaled(18)).padding(.vertical,layout.scaled(13))
        .background(isHighlighted ? PlannerTheme.blue.opacity(0.07) :
                    statusTint.opacity(availability == .available ? 0 : 0.035))
        .accessibilityElement(children:.contain)
    }

    private var fileIcon:some View {
        IconTile(symbol:fileSymbol,tint:fileTint,size:38)
    }

    private var fileIdentity:some View {
        VStack(alignment:.leading,spacing:layout.scaled(4)) {
            Text(material.display_name).plannerFont(size:12,weight:.medium)
                .lineLimit(1).truncationMode(.middle).help(material.display_name)
            Text(fileKindLabel).plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
        }
        .frame(minWidth:layout.scaled(120),maxWidth:.infinity,alignment:.leading)
        .accessibilityElement(children:.combine)
        .accessibilityLabel("Файл \(material.display_name), \(fileKindLabel)")
    }

    private var fileMetadata:some View {
        VStack(alignment:.trailing,spacing:layout.scaled(3)) {
            Text(ByteCountFormatter.string(fromByteCount:max(0,material.byte_size),countStyle:.file))
            Text(createdLabel)
        }
        .plannerFont(size:9).foregroundStyle(.secondary).monospacedDigit()
        .fixedSize(horizontal:true,vertical:false)
        .accessibilityElement(children:.combine)
        .accessibilityLabel("Размер \(ByteCountFormatter.string(fromByteCount:max(0,material.byte_size),countStyle:.file)), добавлен \(createdLabel)")
    }

    private var statusBadge:some View {
        Label(statusText,systemImage:statusSymbol)
            .plannerFont(size:9,weight:.semibold)
            .foregroundStyle(statusTint)
            .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(5))
            .background(statusTint.opacity(0.09),in:Capsule())
            .fixedSize()
            .accessibilityLabel("Состояние файла: \(statusText)")
    }

    @ViewBuilder private var primaryAction:some View {
        switch availability {
        case .available:
            Button("Открыть") { model.openProjectMaterial(material) }
                .disabled(operationPending)
                .accessibilityLabel("Открыть файл \(material.display_name)")
        case .checking:
            Button("Проверяю…") {}
                .disabled(true)
                .accessibilityLabel("Проверяется доступность файла \(material.display_name)")
        case .missing,.permissionDenied,.invalidBookmark:
            if mutationsBlocked {
                Text("Недоступен").plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
            } else {
                Button("Найти файл…") { model.relinkProjectMaterial(material) }
                    .disabled(operationPending || mutationsBlocked)
                    .help(mutationDenialReason ?? "Выбрать файл заново")
                    .accessibilityHint(mutationDenialReason ?? "Обновляет связь с оригинальным файлом")
                    .accessibilityLabel("Найти заново файл \(material.display_name)")
            }
        }
    }

    private var actionMenu:some View {
        Menu {
            if availability == .available {
                Button("Открыть") { model.openProjectMaterial(material) }
                Button("Показать в Finder") { model.revealProjectMaterial(material) }
                Divider()
            }
            Button("Найти файл заново…") { model.relinkProjectMaterial(material) }
                .disabled(mutationsBlocked)
            Divider()
            Button("Удалить из проекта…",role:.destructive,action:requestRemoval)
                .disabled(mutationsBlocked)
        } label: {
            Image(systemName:"ellipsis")
                .plannerFont(size:14,weight:.semibold)
                .frame(width:layout.scaled(34),height:layout.scaled(34))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(operationPending)
        .accessibilityLabel("Действия с файлом \(material.display_name)")
        .help(mutationDenialReason ?? "Действия с файлом")
        .accessibilityHint(mutationDenialReason ?? "Открывает доступные действия с материалом")
    }

    private var resolvedType:UTType? {
        if !material.content_type.isEmpty,let type = UTType(material.content_type) { return type }
        let fileExtension = URL(fileURLWithPath:material.display_name).pathExtension
        return fileExtension.isEmpty ? nil : UTType(filenameExtension:fileExtension)
    }
    private var fileSymbol:String {
        guard let type = resolvedType else { return "doc.fill" }
        if type.conforms(to:.pdf) { return "doc.richtext.fill" }
        if type.conforms(to:.image) { return "photo.fill" }
        if type.conforms(to:.audio) { return "waveform" }
        if type.conforms(to:.movie) { return "film.fill" }
        if type.conforms(to:.archive) { return "archivebox.fill" }
        if type.conforms(to:.text) { return "doc.text.fill" }
        return "doc.fill"
    }
    private var fileTint:Color {
        guard let type = resolvedType else { return .blue }
        if type.conforms(to:.pdf) { return .red }
        if type.conforms(to:.image) { return .blue }
        if type.conforms(to:.audio) { return .purple }
        if type.conforms(to:.movie) { return .pink }
        if type.conforms(to:.archive) { return .orange }
        if type.conforms(to:.text) { return .teal }
        return .blue
    }
    private var fileKindLabel:String {
        let fileExtension = URL(fileURLWithPath:material.display_name).pathExtension
        if !fileExtension.isEmpty { return fileExtension.uppercased() }
        return resolvedType?.localizedDescription?.capitalized ?? "Файл"
    }
    private var createdLabel:String {
        guard let date = PlannerClock.timestampDate(material.created_at) else { return "дата неизвестна" }
        return PlannerTheme.dateLabel(date,format:"d MMM yyyy")
    }
    private var statusText:String {
        switch availability {
        case .checking:return "Проверяется"
        case .available:return "Доступен"
        case .missing:return "Не найден"
        case .permissionDenied:return "Нет доступа"
        case .invalidBookmark:return "Нужно связать"
        }
    }
    private var statusSymbol:String {
        switch availability {
        case .checking:return "clock"
        case .available:return "checkmark.circle.fill"
        case .missing:return "exclamationmark.triangle.fill"
        case .permissionDenied:return "lock.fill"
        case .invalidBookmark:return "link.badge.plus"
        }
    }
    private var statusTint:Color {
        switch availability {
        case .checking:return .secondary
        case .available:return .green
        case .missing:return .orange
        case .permissionDenied:return .red
        case .invalidBookmark:return .orange
        }
    }
}

@MainActor private struct ProjectTaskDetailView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask
    @State private var showPlanning = false
    @State private var showActivityHistory = false

    var body:some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment:.leading,spacing:layout.pageSectionSpacing) {
                    taskHeader
                    if let mutationDenialReason {
                        Label("Режим просмотра · \(mutationDenialReason)",systemImage:"lock.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .padding(.horizontal,layout.scaled(12)).frame(minHeight:layout.scaled(36))
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
                            .accessibilityLabel("Задача доступна только для просмотра. \(mutationDenialReason)")
                    }
                    if geometry.size.width >= layout.scaled(960) {
                        HStack(alignment:.top,spacing:layout.scaled(18)) {
                            mainColumn.frame(maxWidth:.infinity)
                            sideColumn.frame(width:layout.scaled(340))
                        }
                    } else {
                        VStack(spacing:layout.scaled(18)) {
                            mainColumn
                            sideColumn
                        }
                    }
                }
                .plannerPageLayout(layout)
            }
        }
        .sheet(isPresented:$showPlanning) {
            ProjectTaskPlanningSheet(taskID:task.id,project:task.project)
                .environmentObject(model)
        }
        .sheet(isPresented:$showActivityHistory) {
            if let projectID = taskProjectID {
                ActivityLogSheet(
                    title:"История задачи",subtitle:task.title,
                    projectID:projectID,taskID:task.id
                )
                .environmentObject(model)
            }
        }
        .task(id:task.id) {
            guard let projectID = taskProjectID,
                  model.projectDiscussionState(projectID:projectID,taskID:task.id) == nil else { return }
            do {
                while model.isAnyProjectDiscussionPending(projectID:projectID) {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds:20_000_000)
                }
                try Task.checkCancellation()
                _ = try await model.loadProjectDiscussion(projectID:projectID,taskID:task.id)
            } catch {
                // The card remains useful with aggregate comment data; a later
                // visit retries the task-scoped personal state.
            }
        }
    }

    private var taskHeader:some View {
        ViewThatFits(in:.horizontal) {
            HStack(alignment:.center,spacing:layout.scaled(18)) {
                taskIdentity
                Spacer(minLength:layout.scaled(18))
                taskActions
            }
            VStack(alignment:.leading,spacing:layout.scaled(16)) {
                taskIdentity
                taskActions
            }
        }
    }

    private var taskIdentity:some View {
        let identityTileSize:CGFloat = 56
        return HStack(alignment:.center,spacing:layout.scaled(15)) {
            Button { model.showParentOrProject(of:task) } label: {
                Image(systemName:"chevron.left").plannerFont(size:18,weight:.semibold)
                    .frame(width:layout.scaled(identityTileSize),height:layout.scaled(identityTileSize))
                    .background(
                        Color.primary.opacity(0.04),
                        in:RoundedRectangle(
                            cornerRadius:layout.scaled(identityTileSize*0.30),
                            style:.continuous
                        )
                    )
            }.buttonStyle(.plain).accessibilityLabel(backAccessibilityLabel).help(backHelp)
            IconTile(symbol:task.parent_task_id == nil ? "checklist" : "square.stack.3d.up",
                     tint:model.projectTint(named:task.project),size:identityTileSize)
            VStack(alignment:.leading,spacing:layout.scaled(9)) {
                Text(task.parent_task_id == nil ? "ЗАДАЧА" : "ПОДЗАДАЧА")
                    .plannerFont(size:10,weight:.semibold).tracking(layout.scaled(0.8)).foregroundStyle(.secondary)
                Text(task.title).plannerFont(size:28,weight:.semibold).tracking(-layout.scaled(0.7)).lineLimit(3)
                HStack(spacing:layout.scaled(9)) {
                    Button { model.projectPath = [.project(task.project)] } label: {
                        Label(task.project,systemImage:"folder")
                            .plannerFont(size:11,weight:.medium).foregroundStyle(model.projectTint(named:task.project))
                    }.buttonStyle(.plain).help("Открыть проект")
                    if let parent = model.parent(of:task) {
                        Image(systemName:"chevron.right").plannerFont(size:8).foregroundStyle(.tertiary)
                        Button { model.showTaskDetails(parent) } label: {
                            Text(parent.title).plannerFont(size:11,weight:.medium).lineLimit(1)
                        }.buttonStyle(.plain).foregroundStyle(.secondary).help("Открыть родительскую задачу")
                    }
                }
            }
        }
    }

    private var taskActions:some View {
        HStack(spacing:layout.scaled(9)) {
            if task.status == "archived" {
                Button { model.edit(task) } label: {
                    Label("Изменить",systemImage:"pencil")
                }.buttonStyle(PlannerSecondaryStyle())
                    .disabled(mutationUnavailable)
                    .help(mutationDenialReason ?? "Изменить задачу")
                    .accessibilityHint(mutationDenialReason ?? "Открывает редактор задачи")
                Button { model.restore(task) } label: {
                    Label("Восстановить",systemImage:"arrow.uturn.backward")
                }.buttonStyle(PlannerPrimaryStyle())
                    .disabled(mutationUnavailable)
                    .help(mutationDenialReason ?? "Восстановить задачу")
                    .accessibilityHint(mutationDenialReason ?? "Возвращает задачу из архива")
            } else {
                Button { showPlanning = true } label: {
                    Label("Планирование",systemImage:"calendar.badge.clock")
                }
                .buttonStyle(PlannerSecondaryStyle())
                .disabled(mutationUnavailable)
                .help(mutationDenialReason ?? "Настроить планирование")
                .accessibilityHint(mutationDenialReason ?? "Открывает настройки планирования задачи")
                Button { model.toggle(task) } label: {
                    Label(task.status == "done" ? "Вернуть в работу" : "Завершить",
                          systemImage:task.status == "done" ? "arrow.uturn.backward" : "checkmark")
                }.buttonStyle(PlannerSecondaryStyle())
                    .disabled(mutationUnavailable)
                    .help(mutationDenialReason ?? "Изменить состояние задачи")
                    .accessibilityHint(mutationDenialReason ?? "Изменяет состояние задачи")
                Button { model.edit(task) } label: { Label("Изменить",systemImage:"pencil") }
                    .buttonStyle(PlannerPrimaryStyle())
                    .disabled(mutationUnavailable)
                    .help(mutationDenialReason ?? "Изменить задачу")
                    .accessibilityHint(mutationDenialReason ?? "Открывает редактор задачи")
            }
        }
    }

    private var mainColumn:some View {
        VStack(spacing:layout.scaled(18)) {
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(15)) {
                    HStack(spacing:layout.scaled(10)) {
                        IconTile(symbol:"scope",tint:.green,size:32)
                        Text("Критерий готовности").plannerFont(size:16,weight:.semibold)
                    }
                    if task.result.isEmpty {
                        Text("Критерий ещё не задан. Добавь проверяемый результат, чтобы было понятно, когда задача действительно завершена.")
                            .plannerFont(size:12).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                    } else {
                        Text(task.result).plannerFont(size:13).lineSpacing(layout.scaled(5)).textSelection(.enabled)
                    }
                }
            }
            if let parent = model.parent(of:task) {
                ProjectParentTaskCard(parent:parent,child:task)
            } else {
                ProjectTaskSubtasksCard(task:task)
            }
            if let projectID = taskProjectID {
                taskDiscussionCard(projectID:projectID)
            }
            if let projectID = taskProjectID {
                ProjectActivityLogCard(
                    projectID:projectID,taskID:task.id,showsFilters:false,pageSize:5,
                    title:"История задачи",subtitle:"Кто и что изменял",
                    showAll:{ showActivityHistory = true },openEntry:nil
                )
            }
        }
    }

    private func taskDiscussionCard(projectID:Int64) -> some View {
        let comments = model.projectComments(
            projectID:projectID,taskID:task.id,includeDeleted:false
        )
        let unread = model.projectDiscussionUnreadCount(projectID:projectID,taskID:task.id)
        let watching = model.projectDiscussionState(
            projectID:projectID,taskID:task.id
        )?.isWatching == true
        return PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(
                        symbol:watching ? "bell.fill" : "bubble.left.and.bubble.right",
                        tint:.indigo,size:32
                    )
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text("Обсуждение задачи").plannerFont(size:15,weight:.semibold)
                        Text(taskDiscussionSummary(count:comments.count,unread:unread,watching:watching))
                            .plannerFont(size:9).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:layout.scaled(10))
                    Button("Открыть") { openTaskDiscussion() }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityHint("Открывает обсуждение, отфильтрованное по этой задаче")
                        .accessibilityIdentifier("planner.task.discussion.open.\(task.id)")
                }
                if let latest = comments.last {
                    Text(latest.body)
                        .plannerFont(size:10).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                        .accessibilityLabel("Последний комментарий: \(latest.body)")
                } else {
                    Text("Комментариев пока нет. Зафиксируй вопрос, решение или контекст работы.")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
        }
        .accessibilityIdentifier("planner.task.discussion.card.\(task.id)")
    }

    private func taskDiscussionSummary(count:Int,unread:Int,watching:Bool) -> String {
        var parts = ["\(count) \(taskCountForm(count,one:"комментарий",few:"комментария",many:"комментариев"))"]
        if unread > 0 { parts.append("непрочитанных \(unread)") }
        if watching { parts.append("наблюдение включено") }
        return parts.joined(separator:" · ")
    }

    private func openTaskDiscussion() {
        model.showProject(task.project)
        model.pendingProjectContentRoute = ProjectContentRoute(
            projectName:task.project,destination:.discussions,taskID:task.id
        )
    }

    private var sideColumn:some View {
        VStack(spacing:layout.scaled(18)) {
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(14)) {
                    HStack(spacing:layout.scaled(10)) {
                        IconTile(symbol:"calendar.badge.clock",tint:model.projectTint(named:task.project),size:32)
                        Text("Планирование").plannerFont(size:15,weight:.semibold)
                        Spacer()
                        Button("Настроить") { showPlanning = true }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(mutationUnavailable)
                            .help(mutationDenialReason ?? "Настроить планирование")
                            .accessibilityHint(mutationDenialReason ?? "Открывает настройки планирования задачи")
                    }
                    informationRow(
                        "Тип работы",value:workItemKindTitle(taskPlanning.kind),
                        symbol:workItemKindSymbol(taskPlanning.kind)
                    )
                    informationRow(
                        "Стадия процесса",value:workflowStateDisplayTitle(taskPlanning.state,taskStatus:task.status),
                        symbol:workflowStateDisplaySymbol(taskPlanning.state,taskStatus:task.status)
                    )
                    if let plannedStage {
                        informationRow(
                            "Этап",
                            value:taskPlanning.stage_id == nil && model.parent(of:task) != nil
                                ? "\(plannedStage.name) · унаследован" : plannedStage.name,
                            symbol:"square.stack.3d.up"
                        )
                    } else {
                        informationRow("Этап",value:"Без этапа",symbol:"square.stack.3d.up")
                    }
                    if !taskPrimaryAssignee.isEmpty {
                        informationRow("Ответственный",value:taskPrimaryAssignee,symbol:"person")
                    } else if !model.hasTaskTeamAssignmentHistory(taskID:task.id),
                              !taskPlanning.assignee.isEmpty {
                        informationRow("Ответственный",value:taskPlanning.assignee,symbol:"person")
                    }
                    if !taskCollaborators.isEmpty {
                        informationRow(
                            "Соисполнители",value:taskCollaborators.joined(separator:", "),
                            symbol:"person.2"
                        )
                    }
                    if !taskWatchers.isEmpty {
                        informationRow(
                            "Наблюдатели",value:taskWatchers.joined(separator:", "),
                            symbol:"eye"
                        )
                    }
                    if !historicalTaskTeam.isEmpty {
                        informationRow(
                            "Ранее в команде",value:historicalTaskTeam.joined(separator:", "),
                            symbol:"clock.arrow.circlepath"
                        )
                        .accessibilityIdentifier("planner.task.teamHistory.\(task.id)")
                    }
                    if taskPlanning.story_points > 0 {
                        informationRow("Story points",value:"\(taskPlanning.story_points)",symbol:"chart.bar")
                    }
                    informationRow("На графике",value:scheduleModeTitle(taskPlanning.schedule_mode),symbol:"chart.xyaxis.line")
                    if taskPlanningPeriodText != "Не задан" {
                        informationRow("Период",value:taskPlanningPeriodText,symbol:"calendar")
                    }
                    if task.status == "todo",
                       let reason = model.dayPlanExclusionReason(for:task,day:PlannerClock.day()) {
                        Label("Не попадёт в план дня: \(reason)",systemImage:"calendar.badge.exclamationmark")
                            .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                            .padding(layout.scaled(9)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    }
                    if !taskPlanning.labels.isEmpty {
                        Divider()
                        LazyVGrid(
                            columns:[GridItem(.adaptive(minimum:layout.scaled(72)),spacing:layout.scaled(6),alignment:.leading)],
                            alignment:.leading,spacing:layout.scaled(6)
                        ) {
                            ForEach(taskPlanning.labels,id:\.self) { label in
                                Text(label).plannerFont(size:8,weight:.medium)
                                    .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(5))
                                    .background(model.projectTint(named:task.project).opacity(0.09),in:Capsule())
                                    .foregroundStyle(model.projectTint(named:task.project))
                            }
                        }
                    }
                    if !taskPlanning.description.isEmpty {
                        Divider()
                        VStack(alignment:.leading,spacing:layout.scaled(5)) {
                            Text("Контекст").plannerFont(size:9,weight:.semibold).foregroundStyle(.secondary)
                            Text(taskPlanning.description).plannerFont(size:10).lineSpacing(layout.scaled(3))
                                .lineLimit(6).textSelection(.enabled)
                        }
                    }
                    if !taskPlanning.manual_block_reason.isEmpty {
                        Divider()
                        Label("Ручная блокировка: \(taskPlanning.manual_block_reason)",systemImage:"lock.fill")
                            .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                    let predecessors = model.predecessors(of:task)
                    let successors = model.successors(of:task)
                    if !predecessors.isEmpty || !successors.isEmpty {
                        Divider()
                        if !predecessors.isEmpty {
                            planningDependencyLinks(
                                title:"Зависит от",symbol:"arrow.left.circle",tasks:predecessors,tint:.orange
                            )
                        }
                        if !successors.isEmpty {
                            planningDependencyLinks(
                                title:"Блокирует",symbol:"arrow.right.circle",tasks:successors,tint:.blue
                            )
                        }
                    }
                }
            }
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(16)) {
                    HStack(spacing:layout.scaled(10)) {
                        IconTile(symbol:executionStatus.symbol,tint:statusColor,size:32)
                        Text("Состояние").plannerFont(size:15,weight:.semibold)
                        Spacer()
                        MetadataBadge(text:statusText,color:statusColor)
                    }
                    informationRow(
                        model.subtaskProgress(of:task).total > 0 ? "Оценка основной задачи" : "Оценка работы",
                        value:PlannerTheme.duration(task.minutes),symbol:"clock"
                    )
                    if model.subtaskProgress(of:task).total > 0 {
                        informationRow("Осталось по подзадачам",value:remainingSubtaskDuration,symbol:"hourglass")
                    }
                    informationRow("Приоритет",value:priorityText,symbol:"flag")
                    informationRow("Срок",value:dueDateLabel,symbol:"calendar")
                }
            }
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(15)) {
                    HStack(spacing:layout.scaled(10)) {
                        IconTile(symbol:"info.circle",tint:.orange,size:32)
                        Text("Сведения").plannerFont(size:15,weight:.semibold)
                    }
                    informationRow("Создано",value:timestampLabel(task.created_at),symbol:"plus.circle")
                    informationRow("Обновлено",value:timestampLabel(task.updated_at),symbol:"arrow.triangle.2.circlepath")
                    if let completed = task.completed_at {
                        informationRow("Завершено",value:timestampLabel(completed),symbol:"checkmark.circle")
                    }
                }
            }
        }
    }

    private func informationRow(_ title:String,value:String,symbol:String) -> some View {
        HStack(alignment:.firstTextBaseline,spacing:layout.scaled(9)) {
            Image(systemName:symbol).plannerFont(size:11).foregroundStyle(.secondary).frame(width:layout.scaled(16))
            Text(title).plannerFont(size:11).foregroundStyle(.secondary)
            Spacer(minLength:layout.scaled(8))
            Text(value).plannerFont(size:11,weight:.medium).multilineTextAlignment(.trailing)
        }
    }

    private func planningDependencyLinks(
        title:String,symbol:String,tasks:[PlannerTask],tint:Color
    ) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(6)) {
            Text(title).plannerFont(size:9,weight:.semibold).foregroundStyle(.secondary)
            ForEach(tasks.prefix(4)) { linked in
                Button { model.showTaskDetails(linked) } label: {
                    HStack(spacing:layout.scaled(7)) {
                        Image(systemName:symbol).plannerFont(size:9,weight:.semibold).foregroundStyle(tint)
                        Text(linked.title).plannerFont(size:9,weight:.medium).lineLimit(1)
                        Spacer(minLength:0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if tasks.count > 4 {
                Text("И ещё \(tasks.count-4)").plannerFont(size:8).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var executionStatus:TaskExecutionStatus {
        taskExecutionStatus(
            taskStatus:task.status,
            workflowState:taskPlanning.state,
            isBlocked:model.blockedState(for:task).isBlocked
        )
    }
    private var statusText:String { executionStatus.title }
    private var statusColor:Color { executionStatus.projectDisplayColor }
    private var priorityText:String { task.priority == 1 ? "Высокий" : task.priority == 3 ? "Низкий" : "Обычный" }
    private var taskPlanning:TaskPlanning {
        model.planning(for:task) ?? TaskPlanning(task_id:task.id,project_id:0,due_date:task.due_date)
    }
    private var taskProjectID:Int64? { model.projectRecord(named:task.project)?.id }
    private var taskTeam:TaskTeamAssignment { model.taskTeamAssignment(taskID:task.id) }
    private var taskPrimaryAssignee:String {
        guard let id = taskTeam.primaryAssigneeID,let member = model.teamMember(id:id) else { return "" }
        return teamMemberDisplayName(member)
    }
    private var taskCollaborators:[String] {
        taskTeam.collaboratorIDs.compactMap { model.teamMember(id:$0) }.map { teamMemberDisplayName($0) }
    }
    private var taskWatchers:[String] {
        taskTeam.watcherIDs.compactMap { model.teamMember(id:$0) }.map { teamMemberDisplayName($0) }
    }
    private var historicalTaskTeam:[String] {
        model.inactiveHistoricalTeamMembers(
            targetKind:.task,targetID:task.id,
            responsibilities:[.primaryAssignee,.collaborator,.watcher]
        ).map { "\($0.displayName) (деактивирован)" }
    }
    private func teamMemberDisplayName(_ member:TeamMember) -> String {
        member.isActive ? member.displayName : "\(member.displayName) (деактивирован)"
    }
    private var plannedStage:ProjectStage? {
        guard let stageID = model.effectiveStageID(for:task) else { return nil }
        return model.stages(in:task.project).first { $0.id == stageID }
    }
    private var taskPlanningPeriodText:String {
        let start = canonicalProjectDate(taskPlanning.start_date)
        let due = canonicalProjectDate(task.due_date)
        switch (start,due) {
        case let (start?,due?):
            if Calendar.current.isDate(start,inSameDayAs:due) {
                return PlannerTheme.dateLabel(due,format:"d MMM yyyy")
            }
            return "\(PlannerTheme.dateLabel(start,format:"d MMM")) – \(PlannerTheme.dateLabel(due,format:"d MMM yyyy"))"
        case let (start?,nil):return "с \(PlannerTheme.dateLabel(start,format:"d MMM yyyy"))"
        case let (nil,due?):return "до \(PlannerTheme.dateLabel(due,format:"d MMM yyyy"))"
        default:return "Не задан"
        }
    }
    private var remainingSubtaskDuration:String {
        let minutes = model.subtasks(of:task).filter { $0.status == "todo" }.reduce(0) { $0 + $1.minutes }
        return minutes > 0 ? PlannerTheme.duration(minutes) : "—"
    }
    private var dueDateLabel:String {
        guard !task.due_date.isEmpty else { return "Не задан" }
        guard let date = canonicalProjectDate(task.due_date) else { return "Некорректный срок" }
        return PlannerTheme.dateLabel(date,format:"d MMMM yyyy")
    }
    private var backAccessibilityLabel:String {
        if let parent = model.parent(of:task) { return "Назад к задаче \(parent.title)" }
        return "Назад к проекту \(task.project)"
    }
    private var backHelp:String { model.parent(of:task) == nil ? "Назад к проекту" : "Назад к родительской задаче" }
    private var familyArchived:Bool { model.parent(of:task)?.status == "archived" }
    private var mutationUnavailable:Bool {
        !model.canMutatePlanning(task:task) || familyArchived || model.isTaskFamilyMutationPending(task)
    }
    private var mutationDenialReason:String? { model.taskMutationAuthorizationReason(task) }
    private func timestampLabel(_ timestamp:String) -> String {
        guard !timestamp.isEmpty else { return "—" }
        guard let date = PlannerClock.timestampDate(timestamp) else { return timestamp }
        return PlannerTheme.dateLabel(date,format:"d MMM yyyy, HH:mm")
    }
}

@MainActor private struct ProjectTaskSubtasksCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let task:PlannerTask
    @State private var isExpanded = true
    @State private var archivedExpanded = false

    private var children:[PlannerTask] { model.subtasks(of:task) }
    private var archived:[PlannerTask] { model.archivedSubtasks(of:task) }
    private var progress:TaskProgress { model.subtaskProgress(of:task) }
    private var canAdd:Bool {
        task.status == "todo" && model.canMutatePlanning(task:task) && !model.isTaskFamilyMutationPending(task)
    }
    private var isReadOnlyProject:Bool { model.projectRecord(named:task.project)?.isArchived == true }
    private var allDone:Bool { progress.total > 0 && progress.completed == progress.total }

    var body:some View {
        PlannerCard(padding:0) {
            VStack(alignment:.leading,spacing:0) {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(12)) {
                        disclosureIdentity
                        Spacer(minLength:layout.scaled(12))
                        progressBadge
                        addButton
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        disclosureIdentity
                        HStack(spacing:layout.scaled(10)) {
                            progressBadge
                            Spacer()
                            addButton
                        }
                    }
                }
                .padding(layout.scaled(18))

                if progress.total > 0 {
                    ProgressView(value:progress.fraction)
                        .tint(allDone ? .green : PlannerTheme.blue)
                        .padding(.horizontal,layout.scaled(18)).padding(.bottom,layout.scaled(16))
                        .accessibilityLabel("Прогресс подзадач")
                        .accessibilityValue("\(progress.completed) из \(progress.total), \(Int((progress.fraction*100).rounded())) процентов")
                }

                if isExpanded {
                    Divider()
                    if children.isEmpty {
                        emptyContent
                    } else {
                        VStack(spacing:0) {
                            ForEach(Array(children.enumerated()),id:\.element.id) { index,child in
                                ProjectSubtaskRow(
                                    child:child,
                                    index:index,
                                    count:children.count,
                                    parentArchived:task.status == "archived"
                                )
                                if child.id != children.last?.id { Divider().padding(.leading,layout.scaled(63)) }
                            }
                        }
                        if allDone, task.status == "todo" {
                            completionCallout
                        }
                    }

                    if !archived.isEmpty {
                        Divider()
                        DisclosureGroup(isExpanded:$archivedExpanded) {
                            VStack(spacing:0) {
                                ForEach(archived) { child in
                                    Divider().padding(.leading,layout.scaled(18))
                                    archivedRow(child)
                                }
                            }.padding(.top,layout.scaled(5))
                        } label: {
                            Label("Убранные подзадачи (\(archived.count))",systemImage:"archivebox")
                                .plannerFont(size:11,weight:.medium).foregroundStyle(.secondary)
                        }
                        .padding(layout.scaled(18))
                    }
                }
            }
        }
    }

    private var disclosureIdentity:some View {
        Button { isExpanded.toggle() } label: {
            HStack(spacing:layout.scaled(10)) {
                IconTile(symbol:"square.stack.3d.up",tint:.blue,size:34)
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text("Подзадачи").plannerFont(size:16,weight:.semibold)
                    Text(progress.total == 0 ? "Разбей большую задачу на понятные шаги" : "\(progress.completed) из \(progress.total) выполнено")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                }
                Image(systemName:isExpanded ? "chevron.up" : "chevron.down")
                    .plannerFont(size:9,weight:.semibold).foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Подзадачи")
        .accessibilityValue(isExpanded ? "Развёрнуто" : "Свёрнуто")
    }

    @ViewBuilder private var progressBadge:some View {
        if progress.total > 0 {
            MetadataBadge(
                text:"\(Int((progress.fraction*100).rounded()))%",
                color:allDone ? .green : PlannerTheme.blue,
                accessibilityText:"Прогресс подзадач: \(progress.completed) из \(progress.total)"
            )
        }
    }

    private var addButton:some View {
        Button { model.newSubtask(for:task) } label: { Label("Добавить",systemImage:"plus") }
            .buttonStyle(PlannerPrimaryStyle()).disabled(!canAdd)
            .help(addHelp)
            .accessibilityLabel("Добавить подзадачу")
    }

    private var addHelp:String {
        if task.status == "done" { return "Сначала верни задачу в работу" }
        if task.status == "archived" { return "Сначала восстанови задачу из архива" }
        if let reason = model.taskMutationAuthorizationReason(task) { return reason }
        return "Добавить подзадачу"
    }

    private var emptyContent:some View {
        VStack(spacing:layout.scaled(12)) {
            EmptyState(
                symbol:task.status == "todo" ? "square.stack.3d.up" : "checkmark.square",
                title:archived.isEmpty ? "Подзадач пока нет" : "Активных подзадач нет",
                text:isReadOnlyProject
                    ? "Проект находится в архиве. Подзадачи доступны только для просмотра."
                    : task.status == "todo"
                    ? "Добавь первый конкретный шаг. Его срок и оценка будут учитываться отдельно."
                    : task.status == "done"
                        ? "Чтобы добавить шаги, сначала верни задачу в работу."
                        : "Восстанови задачу, чтобы продолжить декомпозицию."
            )
            if canAdd {
                Button { model.newSubtask(for:task) } label: { Label("Добавить первую подзадачу",systemImage:"plus") }
                    .buttonStyle(PlannerPrimaryStyle())
            }
        }
        .padding(layout.scaled(22)).frame(maxWidth:.infinity)
    }

    private var completionCallout:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(12)) {
                completionMessage
                Spacer(minLength:layout.scaled(12))
                completeParentButton
            }
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                completionMessage
                completeParentButton
            }
        }
        .padding(layout.scaled(16))
        .background(Color.green.opacity(0.07))
        .overlay(alignment:.top) { Divider() }
    }

    private var completionMessage:some View {
        Label("Все подзадачи выполнены. Проверь критерий готовности и заверши основную задачу.",systemImage:"checkmark.seal.fill")
            .plannerFont(size:11,weight:.medium).foregroundStyle(.green).lineSpacing(layout.scaled(3))
    }

    private var completeParentButton:some View {
        Button { model.toggle(task) } label: { Label("Завершить задачу",systemImage:"checkmark") }
            .buttonStyle(PlannerPrimaryStyle())
            .disabled(!model.canMutatePlanning(task:task) || model.isTaskFamilyMutationPending(task))
            .help(model.taskMutationAuthorizationReason(task) ?? "Завершить задачу")
            .accessibilityHint(model.taskMutationAuthorizationReason(task) ?? "Отмечает основную задачу выполненной")
    }

    private func archivedRow(_ child:PlannerTask) -> some View {
        HStack(spacing:layout.scaled(11)) {
            Image(systemName:"archivebox").plannerFont(size:13).foregroundStyle(.secondary)
                .frame(width:layout.scaled(32),height:layout.scaled(32))
            Button { model.showTaskDetails(child) } label: {
                Text(child.title).plannerFont(size:11).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }
            .buttonStyle(.plain)
            .help("Открыть подзадачу")
            Spacer()
            Button("Изменить") { model.edit(child) }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(task.status == "archived" || !model.canMutatePlanning(task:child) ||
                    model.isTaskFamilyMutationPending(child))
                .help(model.taskMutationAuthorizationReason(child) ?? "Изменить подзадачу")
            Button("Восстановить") { model.restore(child) }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(task.status == "archived" || !model.canMutatePlanning(task:child) ||
                    model.isTaskFamilyMutationPending(child))
                .help(model.taskMutationAuthorizationReason(child) ?? "Восстановить подзадачу")
        }
        .padding(.horizontal,layout.scaled(2)).padding(.vertical,layout.scaled(7))
    }
}

@MainActor private struct ProjectSubtaskRow:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let child:PlannerTask
    let index:Int
    let count:Int
    let parentArchived:Bool
    @State private var confirmArchive = false

    private var unavailable:Bool {
        parentArchived || !model.canMutatePlanning(task:child) || model.isTaskFamilyMutationPending(child)
    }

    var body:some View {
        HStack(alignment:.center,spacing:layout.scaled(10)) {
            Image(systemName:"line.3.horizontal")
                .plannerFont(size:11,weight:.medium).foregroundStyle(.tertiary)
                .frame(width:layout.scaled(18)).accessibilityHidden(true)
            Button { model.toggle(child) } label: {
                Image(systemName:child.status == "done" ? "checkmark.circle.fill" : "circle")
                    .plannerFont(size:20,weight:.light)
                    .foregroundStyle(child.status == "done" ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width:layout.scaled(38),height:layout.scaled(40))
            }
            .buttonStyle(.plain).disabled(unavailable)
            .help(mutationDenialReason ?? "Изменить состояние подзадачи")
            .accessibilityHint(mutationDenialReason ?? "Изменяет состояние подзадачи")
            .accessibilityLabel(child.status == "done" ? "Вернуть подзадачу \(child.title) в работу" : "Завершить подзадачу \(child.title)")

            Button { model.showTaskDetails(child) } label: {
                VStack(alignment:.leading,spacing:layout.scaled(6)) {
                    Text(child.title).plannerFont(size:12,weight:.medium)
                        .strikethrough(child.status == "done").lineLimit(2).multilineTextAlignment(.leading)
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:layout.scaled(6)) { childMetadata }
                        VStack(alignment:.leading,spacing:layout.scaled(5)) { childMetadata }
                    }
                }
                .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Открыть подзадачу")

            Menu {
                Button("Открыть карточку") { model.showTaskDetails(child) }
                Button("Изменить") { model.edit(child) }.disabled(unavailable)
                Divider()
                Button("Переместить выше") { model.moveSubtask(child,direction:-1) }.disabled(index == 0 || unavailable)
                Button("Переместить ниже") { model.moveSubtask(child,direction:1) }.disabled(index+1 == count || unavailable)
                Divider()
                Button("В архив…",role:.destructive) { confirmArchive = true }.disabled(unavailable)
            } label: {
                Image(systemName:"ellipsis").plannerFont(size:14)
                    .frame(width:layout.scaled(40),height:layout.scaled(40))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Действия с подзадачей \(child.title)")
            .help(mutationDenialReason ?? "Действия с подзадачей")
            .accessibilityHint(mutationDenialReason ?? "Открывает доступные действия с подзадачей")
        }
        .padding(.horizontal,layout.scaled(16)).padding(.vertical,layout.scaled(9))
        .background(child.status == "done" ? Color.green.opacity(0.025) : Color.clear)
        .confirmationDialog("Переместить подзадачу в архив?",isPresented:$confirmArchive,titleVisibility:.visible) {
            Button("Переместить в архив",role:.destructive) { model.archive(child) }
                .disabled(unavailable)
            Button("Отмена",role:.cancel) {}
        } message: {
            Text("Подзадача исчезнет из прогресса, но её можно будет восстановить.")
        }
        .accessibilityAction(named:"Переместить выше") {
            if index > 0, !unavailable { model.moveSubtask(child,direction:-1) }
        }
        .accessibilityAction(named:"Переместить ниже") {
            if index+1 < count, !unavailable { model.moveSubtask(child,direction:1) }
        }
    }

    @ViewBuilder private var childMetadata:some View {
        MetadataBadge(text:PlannerTheme.duration(child.minutes))
        if !child.due_date.isEmpty {
            MetadataBadge(text:subtaskDueLabel,color:subtaskDueColor)
        }
        MetadataBadge(text:executionStatus.title,color:executionStatus.projectDisplayColor)
    }

    private var executionStatus:TaskExecutionStatus {
        taskExecutionStatus(
            taskStatus:child.status,
            workflowState:model.planning(for:child)?.state ?? .automatic,
            isBlocked:model.blockedState(for:child).isBlocked
        )
    }

    private var subtaskDueLabel:String {
        guard let date = canonicalProjectDate(child.due_date) else { return "Проверить срок" }
        return PlannerTheme.dateLabel(date,format:"d MMM")
    }
    private var subtaskDueColor:Color {
        guard canonicalProjectDate(child.due_date) != nil else { return .orange }
        return child.status == "todo" && child.due_date < PlannerClock.day() ? .orange : .secondary
    }
    private var mutationDenialReason:String? { model.taskMutationAuthorizationReason(child) }
}

@MainActor private struct ProjectParentTaskCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let parent:PlannerTask
    let child:PlannerTask

    var body:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                HStack(spacing:layout.scaled(10)) {
                    IconTile(symbol:"arrow.turn.up.left",tint:PlannerTheme.blue,size:32)
                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                        Text("Часть большой задачи").plannerFont(size:15,weight:.semibold)
                        Text("Проект и порядок управляются в родительской задаче.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                    }
                }
                Button { model.showTaskDetails(parent) } label: {
                    HStack(spacing:layout.scaled(12)) {
                        VStack(alignment:.leading,spacing:layout.scaled(7)) {
                            Text(parent.title).plannerFont(size:13,weight:.semibold).lineLimit(2).multilineTextAlignment(.leading)
                            let progress = model.subtaskProgress(of:parent)
                            if progress.total > 0 { SubtaskProgressSummaryView(progress:progress) }
                        }
                        Spacer(minLength:layout.scaled(8))
                        Image(systemName:"chevron.right").plannerFont(size:10,weight:.semibold).foregroundStyle(.tertiary)
                    }
                    .padding(layout.scaled(14)).frame(maxWidth:.infinity,alignment:.leading)
                    .background(PlannerTheme.blue.opacity(0.045),in:RoundedRectangle(cornerRadius:layout.scaled(11)))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).help("Открыть родительскую задачу")
                if parent.status == "archived" {
                    Label("Родительская задача в архиве. Изменения подзадачи временно недоступны.",systemImage:"archivebox")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ProjectMetricCard:View {
    @Environment(\.plannerLayout) private var layout
    let symbol:String
    let tint:Color
    let title:String
    let value:String
    let caption:String

    var body:some View {
        PlannerCard(padding:18) {
            HStack(spacing:layout.scaled(13)) {
                IconTile(symbol:symbol,tint:tint,size:37)
                VStack(alignment:.leading,spacing:layout.scaled(4)) {
                    Text(title).plannerFont(size:11).foregroundStyle(.secondary)
                    Text(value).plannerFont(size:20,weight:.semibold)
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                    Text(caption).plannerFont(size:10).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }
}

private struct ProjectProgressRing:View {
    @Environment(\.plannerLayout) private var layout
    let progress:Double
    let hasPlannedTasks:Bool
    let size:CGFloat

    var body:some View {
        let scaledSize = layout.scaled(size)
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.13),lineWidth:layout.scaled(6))
            if hasPlannedTasks {
                Circle().trim(from:0,to:max(0,min(1,progress)))
                    .stroke(Color.green,style:StrokeStyle(lineWidth:layout.scaled(6),lineCap:.round))
                    .rotationEffect(.degrees(-90))
            }
            Text(hasPlannedTasks ? "\(Int((progress*100).rounded()))%" : "—")
                .plannerFont(size:11,weight:.bold)
        }.frame(width:scaledSize,height:scaledSize).accessibilityHidden(true)
    }
}

private struct MissingProjectContent:View {
    @Environment(\.plannerLayout) private var layout
    let title:String
    let text:String
    let action:()->Void

    var body:some View {
        VStack(spacing:layout.scaled(18)) {
            EmptyState(symbol:"questionmark.folder",title:title,text:text)
            Button("Вернуться к проектам",action:action).buttonStyle(PlannerPrimaryStyle())
        }.padding(layout.scaled(40)).frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

func projectDeadlineBucket(_ task:PlannerTask,today:String) -> ProjectDeadlineBucket {
    if task.due_date.isEmpty { return .withoutDeadline }
    guard let dueDate = canonicalProjectDate(task.due_date) else { return .invalidDeadline }
    guard let todayDate = canonicalProjectDate(today) else { return .later }
    if dueDate < todayDate { return .past }
    if Calendar.current.isDate(dueDate,inSameDayAs:todayDate) { return .today }
    let soonLimit = Calendar.current.date(byAdding:.day,value:7,to:todayDate) ?? todayDate
    return dueDate <= soonLimit ? .soon : .later
}

private func projectDueLabel(_ task:PlannerTask,today:String) -> String {
    guard !task.due_date.isEmpty else { return "Без срока" }
    guard let dueDate = canonicalProjectDate(task.due_date) else { return "Некорректный срок" }
    guard let todayDate = canonicalProjectDate(today) else {
        return PlannerTheme.dateLabel(dueDate,format:"d MMM yyyy")
    }
    let label = PlannerTheme.dateLabel(dueDate,format:"d MMM yyyy")
    if task.status == "todo" && dueDate < todayDate { return "Срок прошёл · \(label)" }
    if Calendar.current.isDate(dueDate,inSameDayAs:todayDate) { return "Сегодня · \(label)" }
    return label
}

func canonicalProjectDate(_ value:String) -> Date? {
    guard !value.isEmpty, (try? Validation.day(value)) != nil else { return nil }
    return PlannerClock.date(value)
}

private func projectTimelineDayLabel(_ day:String,format:String) -> String {
    guard let date = ProjectTimelineWindow.parseDay(day) else { return day }
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier:.gregorian)
    formatter.locale = Locale(identifier:"ru_RU")
    formatter.timeZone = TimeZone(secondsFromGMT:0)
    formatter.dateFormat = format
    return formatter.string(from:date)
}

private func projectTimelineSegmentLabel(_ segment:ProjectTimelineSegment,zoom:ProjectTimelineZoom) -> String {
    switch zoom {
    case .days:
        return projectTimelineDayLabel(segment.startDay,format:"E, d MMM")
    case .weeks:
        let startMonth = projectTimelineDayLabel(segment.startDay,format:"yyyy-MM")
        let endMonth = projectTimelineDayLabel(segment.endDay,format:"yyyy-MM")
        if startMonth == endMonth {
            return "\(projectTimelineDayLabel(segment.startDay,format:"d"))–\(projectTimelineDayLabel(segment.endDay,format:"d MMM"))"
        }
        return "\(projectTimelineDayLabel(segment.startDay,format:"d MMM")) – \(projectTimelineDayLabel(segment.endDay,format:"d MMM"))"
    case .months:
        return projectTimelineDayLabel(segment.startDay,format:"LLLL yyyy")
            .capitalized(with:Locale(identifier:"ru_RU"))
    }
}

private func projectTimelineRangeLabel(_ window:ProjectTimelineWindow) -> String {
    let startMonth = projectTimelineDayLabel(window.startDay,format:"yyyy-MM")
    let endMonth = projectTimelineDayLabel(window.endDay,format:"yyyy-MM")
    if startMonth == endMonth {
        return projectTimelineDayLabel(window.startDay,format:"LLLL yyyy")
            .capitalized(with:Locale(identifier:"ru_RU"))
    }
    return "\(projectTimelineDayLabel(window.startDay,format:"d MMM yyyy")) – \(projectTimelineDayLabel(window.endDay,format:"d MMM yyyy"))"
}

private func projectStageTint(stageID:Int64) -> Color {
    switch Int(stageID % 6) {
    case 0:return .blue
    case 1:return .purple
    case 2:return .teal
    case 3:return .green
    case 4:return .orange
    default:return .indigo
    }
}

private func projectStageAccentColor(_ accent:ProjectStageAccent,stageID:Int64) -> Color {
    switch accent {
    case .automatic:return projectStageTint(stageID:stageID)
    case .blue:return .blue
    case .purple:return .purple
    case .teal:return .teal
    case .green:return .green
    case .orange:return .orange
    case .indigo:return .indigo
    case .red:return .red
    }
}

private func projectStageTint(_ stage:ProjectStage) -> Color {
    projectStageAccentColor(stage.accent,stageID:stage.id)
}

private func stageAccentTitle(_ accent:ProjectStageAccent) -> String {
    switch accent {
    case .automatic:return "Автоматический цвет"
    case .blue:return "Синий"
    case .purple:return "Фиолетовый"
    case .teal:return "Бирюзовый"
    case .green:return "Зелёный"
    case .orange:return "Оранжевый"
    case .indigo:return "Индиго"
    case .red:return "Красный"
    }
}

private func stageStateTitle(_ state:ProjectStageState) -> String {
    switch state {
    case .automatic:return "Автоматически"
    case .planned:return "Запланирован"
    case .active:return "В работе"
    case .paused:return "На паузе"
    case .completed:return "Завершён"
    case .skipped:return "Пропущен"
    }
}

private func stageStateSymbol(_ state:ProjectStageState) -> String {
    switch state {
    case .automatic:return "wand.and.stars"
    case .planned:return "calendar"
    case .active:return "play.circle.fill"
    case .paused:return "pause.circle.fill"
    case .completed:return "checkmark.circle.fill"
    case .skipped:return "forward.end.circle.fill"
    }
}

private func stageStateColor(_ state:ProjectStageState) -> Color {
    switch state {
    case .automatic:return .secondary
    case .planned:return .blue
    case .active:return .green
    case .paused:return .orange
    case .completed:return .green
    case .skipped:return .secondary
    }
}

private func workItemKindTitle(_ kind:ProjectWorkItemKind) -> String {
    switch kind {
    case .task:return "Задача"
    case .feature:return "Функция"
    case .bug:return "Ошибка"
    case .research:return "Исследование"
    case .technical_debt:return "Техдолг"
    case .documentation:return "Документация"
    case .testing:return "Тестирование"
    }
}

private func workItemKindSymbol(_ kind:ProjectWorkItemKind) -> String {
    switch kind {
    case .task:return "checkmark.square"
    case .feature:return "sparkles"
    case .bug:return "ladybug"
    case .research:return "magnifyingglass"
    case .technical_debt:return "wrench.and.screwdriver"
    case .documentation:return "doc.text"
    case .testing:return "testtube.2"
    }
}

private func workflowStateTitle(_ state:ProjectWorkflowState) -> String {
    switch state {
    case .automatic:return "По статусу задачи"
    case .backlog:return "Бэклог"
    case .ready:return "Готова к работе"
    case .in_progress:return "В работе"
    case .review:return "Проверка кода"
    case .testing:return "Тестирование"
    case .paused:return "На паузе"
    }
}

private func workflowStateSymbol(_ state:ProjectWorkflowState) -> String {
    switch state {
    case .automatic:return "wand.and.stars"
    case .backlog:return "tray.full"
    case .ready:return "play.circle"
    case .in_progress:return "circle.dotted"
    case .review:return "eye"
    case .testing:return "checkmark.seal"
    case .paused:return "pause.circle"
    }
}

private func workflowStateDisplayTitle(_ state:ProjectWorkflowState,taskStatus:String) -> String {
    switch taskStatus {
    case "done":return "Завершена"
    case "archived":return "В архиве"
    default:return workflowStateTitle(state)
    }
}

private func workflowStateDisplaySymbol(_ state:ProjectWorkflowState,taskStatus:String) -> String {
    switch taskStatus {
    case "done":return "checkmark.circle.fill"
    case "archived":return "archivebox.fill"
    default:return workflowStateSymbol(state)
    }
}

private func scheduleModeTitle(_ mode:ProjectScheduleMode) -> String {
    switch mode {
    case .automatic,.task:return "Обычная задача"
    case .milestone:return "Контрольная точка"
    }
}

private func projectTimelineDueOnlyKind(_ mode:ProjectScheduleMode) -> ProjectTimelineScheduleKind {
    mode == .milestone ? .milestone : .deadline
}

@MainActor private func effectiveProjectStageState(
    _ stage:ProjectStage,tasks:[PlannerTask],model:AppModel
) -> ProjectStageState {
    guard stage.state == .automatic else { return stage.state }
    let executable = projectExecutionLeafTasks(tasks)
    guard !executable.isEmpty else { return .planned }
    if executable.allSatisfy({ $0.status == "done" }) { return .completed }
    return executable.contains { projectTaskCountsTowardWIP($0,model:model) } ? .active : .planned
}

private func stagePlannedPeriodText(_ stage:ProjectStage) -> String {
    let start = canonicalProjectDate(stage.planned_start_date)
    let end = canonicalProjectDate(stage.planned_end_date)
    switch (start,end) {
    case let (start?,end?):
        if Calendar.current.isDate(start,inSameDayAs:end) {
            return PlannerTheme.dateLabel(start,format:"d MMM yyyy")
        }
        return "\(PlannerTheme.dateLabel(start,format:"d MMM")) – \(PlannerTheme.dateLabel(end,format:"d MMM yyyy"))"
    case let (start?,nil):
        return "с \(PlannerTheme.dateLabel(start,format:"d MMM yyyy"))"
    case let (nil,end?):
        return "до \(PlannerTheme.dateLabel(end,format:"d MMM yyyy"))"
    default:
        return "не задан"
    }
}

private func projectExecutionLeafTasks(_ tasks:[PlannerTask]) -> [PlannerTask] {
    let containerIDs = Set(tasks.compactMap(\.parent_task_id))
    return tasks.filter { $0.status != "archived" && !containerIDs.contains($0.id) }
}

/// Closing a stage must warn about every unfinished executable item, not only
/// work that currently counts toward the WIP limit. Backlog, ready and paused
/// tasks remain unfinished even though they are not active WIP.
func projectUnfinishedExecutionTaskCount(_ tasks:[PlannerTask]) -> Int {
    projectExecutionLeafTasks(tasks).filter { $0.status == "todo" }.count
}

@MainActor private func projectTaskCountsTowardWIP(_ task:PlannerTask,model:AppModel) -> Bool {
    guard task.status == "todo" else { return false }
    switch model.planning(for:task)?.state ?? .automatic {
    case .automatic,.in_progress,.review,.testing:return true
    case .backlog,.ready,.paused:return false
    }
}

private func projectStageHelp(_ stage:ProjectStage) -> String {
    var parts = [stage.name,"Состояние: \(stageStateTitle(stage.state))"]
    let goal = stage.goal.trimmingCharacters(in:.whitespacesAndNewlines)
    let definition = stage.definition_of_done.trimmingCharacters(in:.whitespacesAndNewlines)
    if !stage.owner.isEmpty { parts.append("Ответственный: \(stage.owner)") }
    if !stage.planned_start_date.isEmpty || !stage.planned_end_date.isEmpty {
        parts.append("Плановый период: \(stagePlannedPeriodText(stage))")
    }
    if stage.wip_limit > 0 { parts.append("Лимит задач в работе: \(stage.wip_limit)") }
    if !goal.isEmpty { parts.append("Цель: \(goal)") }
    if !definition.isEmpty { parts.append("Критерии завершения: \(definition)") }
    return parts.joined(separator:"\n\n")
}

@MainActor private func dependencyBlockSummary(_ predecessorIDs:[Int64],model:AppModel) -> String {
    let predecessors = predecessorIDs.compactMap { model.task(id:$0) }
    guard !predecessors.isEmpty else {
        return predecessorIDs.isEmpty ? "" : "Ожидает завершения связанных задач: \(predecessorIDs.count)"
    }
    if predecessors.count == 1,let predecessor = predecessors.first {
        return predecessor.status == "archived"
            ? "Ждёт архивную незавершённую задачу «\(predecessor.title)»"
            : "Ждёт задачу «\(predecessor.title)»"
    }
    let names = predecessors.prefix(2).map { "«\($0.title)»" }.joined(separator:", ")
    let remainder = predecessors.count-2
    return remainder > 0 ? "Ждёт: \(names) и ещё \(remainder)" : "Ждёт: \(names)"
}

private func taskWord(_ count:Int) -> String {
    taskCountForm(count,one:"задача",few:"задачи",many:"задач")
}

private func taskCountForm(_ count:Int,one:String,few:String,many:String) -> String {
    let mod100 = count % 100
    if (11...14).contains(mod100) { return many }
    switch count % 10 {
    case 1:return one
    case 2...4:return few
    default:return many
    }
}
