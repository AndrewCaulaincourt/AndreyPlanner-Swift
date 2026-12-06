import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct TodayView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo:.body) private var editorHeightScale:CGFloat = 1
    @AppStorage(PlannerProfilePreferences.displayNameKey) private var profileDisplayName = ""
    @State private var confirmReplace = false
    @State private var confirmClear = false
    @State private var advanced = false
    @State private var accounting = false
    @State private var focusText = "50"
    @State private var pauseText = "10"
    var body:some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment:.leading,spacing:layout.pageSectionSpacing) {
                    heading
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:layout.scaled(14)) { statistics }
                        VStack(spacing:layout.scaled(12)) { statistics }
                    }
                    if geometry.size.width >= layout.scaled(915) {
                        HStack(alignment:.top,spacing:layout.scaled(20)) {
                            schedule.frame(maxWidth:.infinity)
                            inspector.frame(width:layout.scaled(300))
                        }
                    } else {
                        schedule
                        inspector
                    }
                    Label("Задачи и переписка хранятся на этом устройстве.",systemImage:"lock")
                        .plannerFont(size:11).foregroundStyle(.secondary).padding(.vertical,layout.scaled(12))
                }.plannerPageLayout(layout)
            }
        }
        .onAppear { syncNumericFields() }
        .onChange(of:model.selectedDay) { _ in syncNumericFields() }
        .onChange(of:model.planSettings.focus) { focusText = String($0) }
        .onChange(of:model.planSettings.pause) { pauseText = String($0) }
        .confirmationDialog("Пересобрать план выбранного дня?",isPresented:$confirmReplace,titleVisibility:.visible) {
            Button("Пересобрать план") { model.savePlan() }.disabled(planAuthorizationReason != nil)
            Button("Отмена",role:.cancel) {}
        } message: { Text("Текущий план будет заменён. Задачи и отметки выполнения сохранятся.") }
        .confirmationDialog("Очистить план этого дня?",isPresented:$confirmClear,titleVisibility:.visible) {
            Button("Очистить план",role:.destructive) { model.clearPlan() }
                .disabled(clearPlanAuthorizationReason != nil)
            Button("Отмена",role:.cancel) {}
        } message: { Text("Удалится только расписание, не задачи.") }
    }
    @ViewBuilder private var statistics:some View {
        stat("В работе",value:"\(model.activeTasks.count)",caption:"задач в твоём списке",symbol:"checklist",tint:.blue)
        stat(Calendar.current.isDateInToday(model.selectedDate) ? "Готово сегодня" : "Готово за день",
             value:"\(model.completedForSelectedDay)",caption:"по отметкам за выбранную дату",symbol:"checkmark.circle",tint:.green)
        stat("В плане",value:model.plan.map{PlannerTheme.duration($0.work_minutes)} ?? "—",
             caption:"на \(PlannerTheme.dateLabel(model.selectedDate,format:"d MMM")) · запланировано",symbol:"clock",tint:.purple)
    }
    private var heading:some View {
        PlannerPageHeader(
            kicker:PlannerTheme.dateLabel(model.selectedDate,format:"EEEE, d MMMM").capitalized,
            title:PlannerUserProfile(
                displayName:profileDisplayName,role:"",
                workspaceName:PlannerProfilePreferences.defaultWorkspaceName
            ).todayTitle,
            subtitle:"Понятный план в рабочем ритме."
        ) {
            Button { model.newTask() } label: { Label("Новая задача",systemImage:"plus") }
                .buttonStyle(PlannerPrimaryStyle())
                .disabled(!model.dataReady || newTaskAuthorizationReason != nil)
                .help(newTaskAuthorizationReason ?? "Создать задачу")
                .accessibilityHint(newTaskAuthorizationReason ?? "Открывает редактор новой задачи")
        }
    }
    private func stat(_ title:String,value:String,caption:String,symbol:String,tint:Color) -> some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(spacing:layout.scaled(9)) { IconTile(symbol:symbol,tint:tint); Text(title).plannerFont(size:12,weight:.semibold).foregroundStyle(.secondary) }
                Text(value).plannerFont(size:29,weight:.semibold).tracking(layout.scaled(-0.8))
                    .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                Text(caption).plannerFont(size:11).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal:false,vertical:true)
            }
        }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("\(title). \(value). \(caption)")
    }
    private var schedule:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(20)) {
                HStack {
                    VStack(alignment:.leading,spacing:layout.scaled(6)) {
                        Text("Расписание").plannerFont(size:18,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                        Text(PlannerTheme.dateLabel(model.selectedDate,format:"LLLL yyyy")).plannerFont(size:11).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.shiftDate(-1) } label: {
                        Image(systemName:"chevron.left").plannerFont(size:13,weight:.semibold)
                            .frame(width:layout.scaled(28),height:layout.scaled(28))
                    }
                        .buttonStyle(.plain).accessibilityLabel("Предыдущий день").help("Предыдущий день")
                        .disabled(model.isReloading || model.isSavingPlan)
                    DatePicker("Дата плана",selection:Binding(get:{model.selectedDate},set:{model.selectDate($0)}),displayedComponents:.date)
                        .labelsHidden().datePickerStyle(.field).plannerFont(size:13).fixedSize()
                        .disabled(model.isReloading || model.isSavingPlan)
                    Button { model.shiftDate(1) } label: {
                        Image(systemName:"chevron.right").plannerFont(size:13,weight:.semibold)
                            .frame(width:layout.scaled(28),height:layout.scaled(28))
                    }
                        .buttonStyle(.plain).accessibilityLabel("Следующий день").help("Следующий день")
                        .disabled(model.isReloading || model.isSavingPlan)
                }
                weekStrip
                Divider()
                if model.isReloading {
                    VStack(spacing:layout.scaled(12)) {
                        ProgressView().controlSize(layout.controlSize)
                        Text("Загружаю план выбранного дня…").plannerFont(size:12).foregroundStyle(.secondary)
                    }.padding(.vertical,layout.scaled(44)).frame(maxWidth:.infinity)
                        .accessibilityElement(children:.combine)
                        .accessibilityLabel("Загружаю план выбранного дня")
                } else if let plan = model.plan {
                    Text("\(PlannerTheme.dateLabel(model.selectedDate,format:"d MMMM")) · \(plan.start)–\(plan.end)")
                        .plannerFont(size:11).foregroundStyle(.secondary)
                    TimelineView(.periodic(from:Date(),by:30)) { context in
                        VStack(alignment:.leading,spacing:layout.scaled(12)) {
                            if plan.day == PlannerClock.day(context.date),
                               let current = plan.blocks.first(where:{$0.start <= PlannerClock.time(context.date) && PlannerClock.time(context.date) < $0.end}) {
                                Label("Сейчас в плане: \(current.title) · до \(current.end)",systemImage:"bolt")
                                    .plannerFont(size:11).foregroundStyle(.green).padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                                    .background(Color.green.opacity(0.09),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            }
                            ForEach(Array(plan.blocks.enumerated()),id:\.offset) { _,block in
                                TimelineBlockView(block:block,task:model.tasks.first{$0.id == block.task_id})
                            }
                        }
                    }
                    if plan.blocks.isEmpty { EmptyState(symbol:"calendar",title:"Нет задач для этого окна",text:"Добавь задачу или выбери другой проект.") }
                    Divider()
                    HStack {
                        Text("Работа в плане: **\(PlannerTheme.duration(plan.work_minutes))**")
                        Spacer(); Text("\(plan.start)–\(plan.end)")
                    }.plannerFont(size:11).foregroundStyle(.secondary)
                    if !model.remaining.isEmpty {
                        VStack(alignment:.leading,spacing:layout.scaled(7)) {
                            Text("Не вместилось: \(PlannerTheme.duration(model.remaining.reduce(0){$0+$1.minutes}))").fontWeight(.medium)
                            ForEach(model.remaining,id:\.task_id) { work in Text("\(work.title) · ещё \(PlannerTheme.duration(work.minutes))") }
                        }.plannerFont(size:11).foregroundStyle(.orange)
                    }
                    DisclosureGroup("Как учитывается время",isExpanded:$accounting) {
                        Text("Это план, не учёт отработанного времени. Для частичного результата измени оставшиеся минуты и пересобери день. Дни рассчитываются независимо — объём между ними автоматически не вычитается.")
                            .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4)).padding(.top,layout.scaled(8))
                    }.plannerFont(size:11).foregroundStyle(.secondary)
                    Button("Очистить план дня") { confirmClear = true }.buttonStyle(.plain).plannerFont(size:11).foregroundStyle(.secondary)
                        .disabled(model.isSavingPlan || model.isReloading || clearPlanAuthorizationReason != nil)
                        .help(clearPlanAuthorizationReason ?? "Удаляет расписание выбранного дня, не задачи")
                        .accessibilityHint(clearPlanAuthorizationReason ?? "Удаляет только расписание выбранного дня")
                } else {
                    EmptyState(symbol:"calendar.badge.clock",title:"День ещё не расписан",text:"Добавь задачи и выбери свободное время. Для перерывов тоже останется место.")
                }
            }
        }
    }
    private var weekStrip:some View {
        var calendar = Calendar(identifier:.gregorian)
        calendar.firstWeekday = 2
        let weekday = calendar.component(.weekday,from:model.selectedDate)
        let offset = (weekday+5)%7
        let monday = calendar.date(byAdding:.day,value:-offset,to:model.selectedDate) ?? model.selectedDate
        return HStack(spacing:layout.scaled(6)) {
            ForEach(0..<7,id:\.self) { i in
                let date = calendar.date(byAdding:.day,value:i,to:monday) ?? monday
                let selected = calendar.isDate(date,inSameDayAs:model.selectedDate)
                let isToday = calendar.isDateInToday(date)
                Button { model.selectDate(date) } label: {
                    VStack(spacing:layout.scaled(7)) {
                        Text(PlannerTheme.dateLabel(date,format:"EE")).plannerFont(size:11)
                        Text(PlannerTheme.dateLabel(date,format:"d")).plannerFont(size:16,weight:.semibold)
                        Group {
                            if selected && differentiateWithoutColor {
                                Image(systemName:"checkmark")
                                    .plannerFont(size:8,weight:.bold)
                            } else {
                                Circle().fill(isToday ? (selected ? Color.white : PlannerTheme.blue) : Color.clear)
                            }
                        }
                        .frame(width:layout.scaled(8),height:layout.scaled(8))
                        .accessibilityHidden(true)
                    }.frame(maxWidth:.infinity).padding(.vertical,layout.scaled(11))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(selected ? PlannerTheme.blue : Color.clear,in:RoundedRectangle(cornerRadius:layout.scaled(13),style:.continuous))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel("\(PlannerTheme.dateLabel(date,format:"EEEE, d MMMM"))\(isToday ? ", сегодня" : "")")
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.disabled(model.isReloading || model.isSavingPlan)
    }
    private func syncNumericFields() {
        focusText = String(model.planSettings.focus); pauseText = String(model.planSettings.pause)
    }
    private func submitPlan() {
        do {
            guard let focus = Int(focusText.trimmingCharacters(in:.whitespacesAndNewlines)),
                  let pause = Int(pauseText.trimmingCharacters(in:.whitespacesAndNewlines)) else {
                throw PlannerError.invalid("Рабочий блок и перерыв должны быть целыми числами минут.")
            }
            var settings = model.planSettings
            settings.day = model.selectedDay; settings.focus = focus; settings.pause = pause
            _ = try Scheduler.make(tasks:model.activeTasks,settings:settings)
            model.planSettings = settings
            if model.plan == nil { model.savePlan() } else { confirmReplace = true }
        } catch { model.alert = AppAlert(message:error.localizedDescription) }
    }
    private var inspector:some View {
        VStack(spacing:layout.scaled(16)) {
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(17)) {
                    HStack(spacing:layout.scaled(9)) {
                        IconTile(symbol:"slider.horizontal.3")
                        Text("Настроить день").plannerFont(size:14,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Text("Сколько времени ты готов выделить?").plannerFont(size:11).foregroundStyle(.secondary)
                    HStack(spacing:layout.scaled(12)) {
                        FieldCaption("Начало") { TextField("10:00",text:$model.planSettings.start).plannerFont(size:13).accessibilityLabel("Начало рабочего окна") }
                        FieldCaption("Конец") { TextField("12:00",text:$model.planSettings.end).plannerFont(size:13).accessibilityLabel("Конец рабочего окна") }
                    }
                    HStack(spacing:layout.scaled(12)) {
                        FieldCaption("Работа, мин") { TextField("50",text:$focusText).plannerFont(size:13).accessibilityLabel("Рабочий блок в минутах") }
                        FieldCaption("Перерыв, мин") { TextField("10",text:$pauseText).plannerFont(size:13).accessibilityLabel("Перерыв в минутах") }
                    }
                    Divider()
                    DisclosureGroup("Проект и занятое время",isExpanded:$advanced) {
                        VStack(alignment:.leading,spacing:layout.scaled(14)) {
                            FieldCaption("Проект") {
                                Picker("Проект",selection:$model.planSettings.project) {
                                    Text("Все проекты").tag("")
                                    ForEach(Array(Set(model.projects + (model.planSettings.project.isEmpty ? [] : [model.planSettings.project]))).sorted(),id:\.self) { Text($0).tag($0) }
                                }.labelsHidden().plannerFont(size:13)
                            }
                            FieldCaption("Занятые интервалы") {
                                TextEditor(text:$model.planSettings.busy).plannerFont(size:12,design:.monospaced)
                                    .frame(height:layout.scaled(72)*editorHeightScale)
                                    .scrollContentBackground(.hidden).padding(layout.scaled(6))
                                    .background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:layout.scaled(8)))
                                    .accessibilityLabel("Занятые интервалы. Один на строку: 14:00–15:30")
                            }
                            Text("Календарь не подключён. Встречи укажи вручную, по одной на строку:\n14:00–15:30\n17:00–17:30")
                                .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                        }.padding(.top,layout.scaled(12))
                    }.plannerFont(size:11).foregroundStyle(.secondary)
                    if let planAuthorizationReason {
                        Label(planAuthorizationReason,systemImage:"lock.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .accessibilityLabel("Изменение плана недоступно. \(planAuthorizationReason)")
                    }
                    Button {
                        submitPlan()
                    } label: {
                        HStack {
                            Spacer()
                            if model.isSavingPlan {
                                HStack(spacing:layout.scaled(7)) { ProgressView().controlSize(layout.controlSize); Text("Сохраняю…") }
                            }
                            else { Text(model.plan == nil ? "Составить план" : "Пересобрать план"); Image(systemName:"arrow.right") }
                            Spacer()
                        }
                    }.buttonStyle(PlannerPrimaryStyle())
                        .disabled(model.isReloading || model.isSavingPlan || planAuthorizationReason != nil)
                        .help(planAuthorizationReason ?? (model.plan == nil ? "Составить план" : "Пересобрать план"))
                        .accessibilityHint(planAuthorizationReason ?? "Сохраняет расписание выбранного дня")
                    Text("С перерывами и без пересечений.").plannerFont(size:11).foregroundStyle(.secondary).frame(maxWidth:.infinity)
                }.textFieldStyle(.roundedBorder)
            }.disabled(model.isReloading || model.isSavingPlan)
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(14)) {
                    HStack(spacing:layout.scaled(9)) {
                        IconTile(symbol:"leaf",tint:.green)
                        Text("Без перегрузки").plannerFont(size:14,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                    }
                    if model.overdue.isEmpty && model.dueSelectedDay.isEmpty {
                        Text("Нет незавершённых задач со сроком в выбранный день или раньше. Можно двигаться в своём темпе.")
                    } else {
                        if !model.overdue.isEmpty { Text("Прошёл срок у задач: \(model.overdue.count).") }
                        if !model.dueSelectedDay.isEmpty {
                            Text("\(Calendar.current.isDateInToday(model.selectedDate) ? "Срок сегодня" : "Срок в выбранный день"): \(model.dueSelectedDay.count). Проверь, что важное попало в план.")
                        }
                        ForEach(Array(model.overdue.prefix(3))) { task in
                            Button(task.title) { model.edit(task) }.buttonStyle(.plain).foregroundStyle(.orange)
                        }
                    }
                    Divider()
                    Text("Выполнение отмечаешь только ты. Конец блока сам по себе не завершает задачу.")
                }.plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
            }
            Button { model.page = .assistant } label: {
                HStack(spacing:layout.scaled(11)) {
                    IconTile(symbol:"sparkles",tint:.purple)
                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                        Text("Не знаешь, с чего начать?").plannerFont(size:11,weight:.semibold)
                        Text("Разберём задачи вместе.").plannerFont(size:11)
                    }
                    Spacer(); Image(systemName:"arrow.right")
                }.foregroundStyle(.secondary).padding(layout.scaled(10))
            }.buttonStyle(.plain)
        }
    }
    private var newTaskAuthorizationReason:String? {
        let project = model.suggestedProjectForNewTask
        if let record = model.projectRecord(named:project) {
            return model.authorizationReason(for:.editProjectTasks,projectID:record.id)
        }
        return model.authorizationReason(for:.createProject)
    }
    private var planAuthorizationReason:String? {
        let project = model.planSettings.project.trimmingCharacters(in:.whitespacesAndNewlines)
        if project.isEmpty { return model.authorizationReason(for:.manageWorkspaceData) }
        guard let record = model.projectRecord(named:project) else {
            return "Выбранный проект больше не найден."
        }
        return model.authorizationReason(for:.editTaskPlanning,projectID:record.id)
    }
    private var clearPlanAuthorizationReason:String? {
        guard let plan = model.plan else { return planAuthorizationReason }
        let project = plan.project.trimmingCharacters(in:.whitespacesAndNewlines)
        if project.isEmpty { return model.authorizationReason(for:.manageWorkspaceData) }
        guard let record = model.projectRecord(named:project) else {
            return "Проект сохранённого плана больше не найден."
        }
        return model.authorizationReason(for:.editTaskPlanning,projectID:record.id)
    }
}

@MainActor struct TimelineBlockView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let block:PlanBlock
    let task:PlannerTask?
    private var tint:Color { block.kind == "work" ? model.projectTint(named:block.project ?? "") : .secondary }
    private var mutationAuthorizationReason:String? {
        guard let task,let projectID = model.projectRecord(named:task.project)?.id else { return nil }
        return model.authorizationReason(for:.editProjectTasks,projectID:projectID)
    }
    var body:some View {
        HStack(alignment:.top,spacing:layout.scaled(13)) {
            VStack(alignment:.leading,spacing:layout.scaled(6)) {
                Text(block.start).foregroundStyle(.primary)
                Text(block.end).foregroundStyle(.secondary)
            }.plannerFont(size:11).monospacedDigit().frame(width:layout.scaled(42),alignment:.leading).padding(.top,layout.scaled(14))
            HStack(spacing:0) {
                if block.kind == "work" { RoundedRectangle(cornerRadius:layout.scaled(2)).fill(tint).frame(width:layout.scaled(3)).padding(.vertical,layout.scaled(8)) }
                VStack(alignment:.leading,spacing:layout.scaled(8)) {
                    HStack(spacing:layout.scaled(5)) {
                        if block.kind != "work" { Image(systemName:block.kind == "break" ? "cup.and.saucer" : "calendar") }
                        Text(block.kind == "work" ? "\(block.project ?? "") · \(block.minutes) мин" : block.kind == "break" ? "\(block.minutes) мин для себя" : "Внесено вручную")
                    }.plannerFont(size:11).foregroundStyle(tint)
                    Text(block.title).plannerFont(size:13,weight:block.kind == "work" ? .semibold : .regular)
                        .strikethrough(task?.status == "done").fixedSize(horizontal:false,vertical:true)
                    if let task {
                        Button { model.toggle(task) } label: {
                            Label(task.status == "done" ? "Выполнено · вернуть в работу" : "Задача готова целиком",systemImage:"checkmark")
                                .plannerFont(size:11).foregroundStyle(tint)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isTaskFamilyMutationPending(task) || mutationAuthorizationReason != nil)
                        .help(mutationAuthorizationReason ?? "Изменить состояние задачи")
                        .accessibilityHint(mutationAuthorizationReason ?? "Изменяет состояние задачи")
                        .accessibilityLabel(
                            task.status == "done"
                                ? "Вернуть задачу \(task.title) в работу"
                                : "Отметить задачу \(task.title) выполненной"
                        )
                    }
                }.padding(layout.scaled(13)).frame(maxWidth:.infinity,alignment:.leading)
            }
            .background(block.kind == "break" ? Color.clear : tint.opacity(0.09),in:RoundedRectangle(cornerRadius:layout.scaled(12)))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(12)).strokeBorder(
                tint.opacity(block.kind == "break" ? 0.2 : 0),
                style:StrokeStyle(lineWidth:1,dash:block.kind == "break" ? [layout.scaled(3),layout.scaled(3)] : [])
            ))
            .opacity(task?.status == "done" ? 0.55 : 1)
        }
    }
}
