import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct TasksView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @FocusState private var searchFocused:Bool
    @State private var archiveCandidate:PlannerTask?
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:layout.scaled(22)) {
                HStack {
                    VStack(alignment:.leading,spacing:layout.scaled(9)) {
                        Text("От мысли к результату").plannerFont(size:11).foregroundStyle(.secondary)
                        Text("Твои задачи").plannerFont(size:34,weight:.bold).tracking(-layout.scaled(1))
                        Text("Один понятный следующий шаг.").plannerFont(size:12).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.newTask() } label: { Label("Новая задача",systemImage:"plus") }
                        .buttonStyle(PlannerPrimaryStyle()).disabled(!model.dataReady)
                }.padding(.vertical,layout.scaled(9))
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(14)) {
                        statusPicker.frame(width:layout.scaled(330))
                        Spacer(minLength:0)
                        projectPicker.frame(width:layout.scaled(190))
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(10)) {
                        statusPicker.frame(maxWidth:.infinity)
                        projectPicker.frame(maxWidth:.infinity)
                    }
                }
                HStack(spacing:layout.scaled(9)) {
                    Image(systemName:"magnifyingglass").plannerFont(size:13).foregroundStyle(.secondary)
                    TextField("Название, результат или проект",text:$model.search)
                        .plannerFont(size:13).textFieldStyle(.plain).focused($searchFocused).accessibilityLabel("Поиск задач")
                    if !model.search.isEmpty {
                        Button { model.search = "" } label: {
                            Image(systemName:"xmark.circle.fill").plannerFont(size:13).foregroundStyle(.tertiary)
                        }
                            .buttonStyle(.plain).accessibilityLabel("Очистить поиск").help("Очистить поиск")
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
                if model.filteredTasks.isEmpty {
                    PlannerCard {
                        if !model.search.isEmpty || !model.projectFilter.isEmpty {
                            EmptyState(symbol:"magnifyingglass",title:"Ничего не найдено",text:"Измени запрос или выбери все проекты.")
                            Button("Сбросить фильтры") { model.search = ""; model.projectFilter = "" }.frame(maxWidth:.infinity)
                        } else {
                            EmptyState(symbol:model.taskStatus == "done" ? "checkmark.circle" : model.taskStatus == "archived" ? "archivebox" : "checklist",
                                       title:model.taskStatus == "done" ? "Здесь появятся результаты" : model.taskStatus == "archived" ? "Архив пуст" : "Начнём с одного шага",
                                       text:model.taskStatus == "done" ? "Выполненные задачи сохраняются здесь. Прогресс не теряется." : model.taskStatus == "archived" ? "Убранные задачи останутся доступны здесь, и их можно будет восстановить." : "Добавь задачу вручную или обсуди её с помощником.")
                        }
                    }
                } else {
                    LazyVStack(spacing:layout.scaled(12)) {
                        ForEach(model.filteredTasks) { task in
                            TaskRowView(task:task,onArchive:{archiveCandidate = task})
                        }
                    }
                }
                Text(model.taskStatus == "archived" ? "Архивные задачи можно вернуть в работу. Запись и её история сохраняются." : "Выполненные задачи можно вернуть в работу. «Убрать» переносит запись в архив.")
                    .plannerFont(size:11).foregroundStyle(.secondary).padding(.vertical,layout.scaled(10))
            }.padding(layout.scaled(28)).frame(maxWidth:layout.scaled(1200)).frame(maxWidth:.infinity)
        }
        .onReceive(NotificationCenter.default.publisher(for:.focusTaskSearch)) { _ in searchFocused = true }
        .confirmationDialog("Убрать задачу из списка?",isPresented:Binding(get:{archiveCandidate != nil},set:{if !$0 {archiveCandidate = nil}}),titleVisibility:.visible) {
            if let task = archiveCandidate {
                Button("Убрать задачу",role:.destructive) { model.archive(task); archiveCandidate = nil }
            }
            Button("Отмена",role:.cancel) { archiveCandidate = nil }
        } message: { Text("Запись останется в экспорте данных. Связанные планы потребуется пересобрать.") }
    }
    private var statusPicker:some View {
        Picker("Статус",selection:$model.taskStatus) {
            Text("В работе").tag("todo"); Text("Выполнено").tag("done"); Text("Архив").tag("archived")
        }.pickerStyle(.segmented).plannerFont(size:12)
    }
    private var projectPicker:some View {
        Picker("Проект",selection:$model.projectFilter) {
            Text("Все проекты").tag("")
            ForEach(model.projects,id:\.self) { Text($0).tag($0) }
        }.labelsHidden().plannerFont(size:12)
    }
}

@MainActor struct TaskRowView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    var task:PlannerTask
    var onArchive:()->Void
    private var isArchived:Bool { task.status == "archived" }
    var body:some View {
        PlannerCard(padding:19) {
            HStack(alignment:.top,spacing:layout.scaled(14)) {
                Button {
                    if isArchived { model.restore(task) } else { model.toggle(task) }
                } label: {
                    Image(systemName:isArchived ? "arrow.uturn.backward.circle" : task.status == "done" ? "checkmark.circle.fill" : "circle")
                        .plannerFont(size:23,weight:.light)
                        .foregroundStyle(isArchived ? PlannerTheme.blue : task.status == "done" ? Color.green : Color.secondary.opacity(0.5))
                }.buttonStyle(.plain).padding(.top,layout.scaled(2))
                    .accessibilityLabel(isArchived ? "Восстановить задачу и вернуть в работу" : task.status == "done" ? "Вернуть задачу в работу" : "Отметить задачу выполненной")
                VStack(alignment:.leading,spacing:layout.scaled(10)) {
                    if isArchived {
                        Text(task.title).plannerFont(size:14,weight:.semibold).strikethrough(task.status == "done")
                            .multilineTextAlignment(.leading).frame(maxWidth:.infinity,alignment:.leading)
                    } else {
                        Button { model.edit(task) } label: {
                            Text(task.title).plannerFont(size:14,weight:.semibold).strikethrough(task.status == "done")
                                .multilineTextAlignment(.leading).frame(maxWidth:.infinity,alignment:.leading)
                        }.buttonStyle(.plain)
                    }
                    if !task.result.isEmpty {
                        Text(task.result).plannerFont(size:12).foregroundStyle(.secondary)
                            .lineSpacing(layout.scaled(3)).lineLimit(3).textSelection(.enabled)
                    }
                    TaskBadgesView(input:task.input)
                }
                Menu {
                    if isArchived {
                        Button("Восстановить и вернуть в работу") { model.restore(task) }
                    } else {
                        Button("Изменить") { model.edit(task) }
                        Button(task.status == "done" ? "Вернуть в работу" : "Завершить") { model.toggle(task) }
                        Divider()
                        Button("Убрать…",role:.destructive,action:onArchive)
                    }
                } label: { Image(systemName:"ellipsis").plannerFont(size:17) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("Действия с задачей \(task.title)").help("Действия с задачей")
            }
        }
    }
}
struct TaskBadgesView:View {
    @Environment(\.plannerLayout) private var layout
    var input:TaskInput
    var body:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(6)) { badges }
            VStack(alignment:.leading,spacing:layout.scaled(6)) { badges }
        }
    }
    @ViewBuilder private var badges:some View {
        MetadataBadge(text:input.project,color:PlannerTheme.project(input.project),accessibilityText:"Проект: \(input.project)")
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

@MainActor struct TaskEditorView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let item:TaskEditorItem
    @State private var input:TaskInput
    @State private var minutes:String
    @State private var hasDeadline:Bool
    @State private var deadline:Date
    @State private var error:String?
    @State private var confirmDiscard = false
    @State private var saving = false
    @FocusState private var titleFocused:Bool
    init(item:TaskEditorItem) {
        self.item = item
        _input = State(initialValue:item.input)
        _minutes = State(initialValue:String(item.input.minutes))
        _hasDeadline = State(initialValue:!item.input.due_date.isEmpty)
        _deadline = State(initialValue:PlannerClock.date(item.input.due_date) ?? Date())
    }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:layout.scaled(8)) {
                IconTile(symbol:item.draftID != nil ? "sparkles" : "checkmark.square",tint:item.draftID != nil ? .purple : .blue,size:34)
                VStack(alignment:.leading,spacing:layout.scaled(5)) {
                    Text(item.title).plannerFont(size:21,weight:.semibold)
                    Text(item.draftID != nil ? "Проверь результат, время и срок." : "Один проверяемый результат.")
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
                    FieldCaption("Что сделать") {
                        TextField("Например, проверить воспроизведение аудиосессии",text:$input.title)
                            .plannerFont(size:13).focused($titleFocused)
                    }
                    FieldCaption("Проект") {
                        HStack(spacing:layout.scaled(8)) {
                            TextField("Название проекта",text:$input.project).plannerFont(size:13)
                            if !model.projects.isEmpty {
                                Menu { ForEach(model.projects,id:\.self) { project in Button(project){input.project = project} } }
                                label:{Image(systemName:"chevron.down").plannerFont(size:13)}.fixedSize().help("Выбрать существующий проект")
                            }
                        }
                    }
                    FieldCaption("Как понять, что готово") {
                        TextEditor(text:$input.result).frame(height:layout.scaled(105)).plannerFont(size:13)
                            .scrollContentBackground(.hidden).padding(layout.scaled(8))
                            .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(Color.primary.opacity(0.08)))
                    }
                    HStack(spacing:layout.scaled(16)) {
                        FieldCaption("Осталось работы, мин") {
                            TextField("30",text:$minutes).plannerFont(size:13).accessibilityLabel("Оставшаяся длительность в минутах")
                        }
                        FieldCaption("Приоритет") {
                            Picker("Приоритет",selection:$input.priority) {
                                Text("Высокий").tag(1); Text("Обычный").tag(2); Text("Низкий").tag(3)
                            }.labelsHidden().plannerFont(size:13)
                        }
                    }
                    HStack(spacing:layout.scaled(8)) {
                        Toggle("Есть срок",isOn:$hasDeadline).toggleStyle(.switch).controlSize(layout.controlSize)
                        Spacer()
                        if hasDeadline {
                            DatePicker("Срок",selection:$deadline,displayedComponents:.date).labelsHidden().plannerFont(size:12)
                        }
                    }.plannerFont(size:12)
                    if item.taskID != nil {
                        Text("Изменения сбросят связанные планы дней. Их нужно будет пересобрать. Завершение отмечается отдельно.")
                            .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                    }
                    if let error { Text(error).plannerFont(size:12).foregroundStyle(.red).textSelection(.enabled) }
                    if !model.dataReady, model.startupError != nil {
                        Text("База перешла в режим восстановления. Введённые данные оставлены в редакторе: их можно скопировать перед закрытием.")
                            .plannerFont(size:12).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }.textFieldStyle(.roundedBorder).padding(layout.scaled(24))
            }.disabled(saving)
            Divider()
            HStack(spacing:layout.scaled(8)) {
                Text("Сохраняется только на этом Mac").plannerFont(size:11).foregroundStyle(.secondary)
                Spacer()
                Button("Отмена") { requestDismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(action:save) {
                    if saving {
                        HStack(spacing:layout.scaled(7)) { ProgressView().controlSize(layout.controlSize); Text("Сохраняю…") }
                    }
                    else { Text("Сохранить задачу") }
                }.buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction).disabled(saving || !model.dataReady)
                    .accessibilityLabel(saving ? "Сохраняю задачу" : "Сохранить задачу")
            }.padding(layout.scaled(20))
        }.frame(width:layout.scaled(570),height:layout.scaled(620))
            .onAppear {
                titleFocused = true
                model.updateTaskEditorDirty(hasUnsavedChanges,editorID:item.id)
            }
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
    }
    private var hasUnsavedChanges:Bool {
        var comparableInput = input
        comparableInput.minutes = item.input.minutes
        comparableInput.due_date = item.input.due_date
        return comparableInput != item.input || minutes != String(item.input.minutes) ||
            (hasDeadline ? PlannerClock.day(deadline) : "") != item.input.due_date
    }
    private func requestDismiss() {
        guard !saving else { return }
        if hasUnsavedChanges { confirmDiscard = true } else { dismiss() }
    }
    private func save() {
        guard !saving else { return }
        do {
            guard let value = Int(minutes.trimmingCharacters(in:.whitespacesAndNewlines)) else {
                throw PlannerError.invalid("Оставшееся время должно быть целым числом от 5 до 480 минут.")
            }
            input.minutes = value; input.due_date = hasDeadline ? PlannerClock.day(deadline) : ""
            let validated = try input.validated()
            saving = true
            Task { @MainActor in
                defer { saving = false }
                do { try await model.save(validated,editor:item) }
                catch { self.error = error.localizedDescription }
            }
        } catch { self.error = error.localizedDescription }
    }
}
