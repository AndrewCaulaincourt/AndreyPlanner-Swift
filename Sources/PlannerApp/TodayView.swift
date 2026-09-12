import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct TodayView:View {
    @EnvironmentObject private var model:AppModel
    @State private var confirmReplace = false
    @State private var confirmClear = false
    @State private var advanced = false
    @State private var accounting = false
    @State private var focusText = "50"
    @State private var pauseText = "10"
    var body:some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment:.leading,spacing:22) {
                    heading
                    HStack(spacing:14) {
                        stat("В работе",value:"\(model.activeTasks.count)",caption:"задач в твоём списке",symbol:"checklist",tint:.blue)
                        stat(Calendar.current.isDateInToday(model.selectedDate) ? "Готово сегодня" : "Готово за день",
                             value:"\(model.completedForSelectedDay)",caption:"по отметкам за выбранную дату",symbol:"checkmark.circle",tint:.green)
                        stat("В плане",value:model.plan.map{PlannerTheme.duration($0.work_minutes)} ?? "—",
                             caption:"на \(PlannerTheme.dateLabel(model.selectedDate,format:"d MMM")) · запланировано",symbol:"clock",tint:.purple)
                    }
                    if geometry.size.width >= 915 {
                        HStack(alignment:.top,spacing:20) {
                            schedule.frame(maxWidth:.infinity)
                            inspector.frame(width:300)
                        }
                    } else {
                        schedule
                        inspector
                    }
                    Label("Задачи и переписка хранятся на этом устройстве.",systemImage:"lock")
                        .font(.system(size:11)).foregroundStyle(.secondary).padding(.vertical,12)
                }.padding(28).frame(maxWidth:1500).frame(maxWidth:.infinity)
            }
        }
        .onAppear { syncNumericFields() }
        .onChange(of:model.selectedDay) { _ in syncNumericFields() }
        .onChange(of:model.planSettings.focus) { focusText = String($0) }
        .onChange(of:model.planSettings.pause) { pauseText = String($0) }
        .confirmationDialog("Пересобрать план выбранного дня?",isPresented:$confirmReplace,titleVisibility:.visible) {
            Button("Пересобрать план") { model.savePlan() }
            Button("Отмена",role:.cancel) {}
        } message: { Text("Текущий план будет заменён. Задачи и отметки выполнения сохранятся.") }
        .confirmationDialog("Очистить план этого дня?",isPresented:$confirmClear,titleVisibility:.visible) {
            Button("Очистить план",role:.destructive) { model.clearPlan() }
            Button("Отмена",role:.cancel) {}
        } message: { Text("Удалится только расписание, не задачи.") }
    }
    private var heading:some View {
        HStack(alignment:.center) {
            VStack(alignment:.leading,spacing:10) {
                Text(PlannerTheme.dateLabel(model.selectedDate,format:"EEEE, d MMMM").capitalized)
                    .font(.system(size:12)).foregroundStyle(.secondary)
                Text("Твой день, Андрей.").font(.system(size:34,weight:.bold)).tracking(-1)
                Text("Понятный план. В твоём ритме.").font(.system(size:12)).foregroundStyle(.secondary)
            }
            Spacer(minLength:20)
            Button { model.newTask() } label: { Label("Новая задача",systemImage:"plus") }
                .buttonStyle(PlannerPrimaryStyle()).disabled(!model.dataReady)
        }.padding(.vertical,9)
    }
    private func stat(_ title:String,value:String,caption:String,symbol:String,tint:Color) -> some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:13) {
                HStack(spacing:9) { IconTile(symbol:symbol,tint:tint); Text(title).font(.system(size:12,weight:.semibold)).foregroundStyle(.secondary) }
                Text(value).font(.system(size:29,weight:.semibold)).tracking(-0.8).lineLimit(1).minimumScaleFactor(0.65)
                Text(caption).font(.system(size:11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("\(title). \(value). \(caption)")
    }
    private var schedule:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:20) {
                HStack {
                    VStack(alignment:.leading,spacing:6) {
                        Text("Расписание").font(.system(size:18,weight:.semibold))
                        Text(PlannerTheme.dateLabel(model.selectedDate,format:"LLLL yyyy")).font(.system(size:11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.shiftDate(-1) } label: { Image(systemName:"chevron.left") }
                        .buttonStyle(.plain).accessibilityLabel("Предыдущий день").help("Предыдущий день")
                        .disabled(model.isReloading || model.isSavingPlan)
                    DatePicker("Дата плана",selection:Binding(get:{model.selectedDate},set:{model.selectDate($0)}),displayedComponents:.date)
                        .labelsHidden().datePickerStyle(.field).fixedSize()
                        .disabled(model.isReloading || model.isSavingPlan)
                    Button { model.shiftDate(1) } label: { Image(systemName:"chevron.right") }
                        .buttonStyle(.plain).accessibilityLabel("Следующий день").help("Следующий день")
                        .disabled(model.isReloading || model.isSavingPlan)
                }
                weekStrip
                Divider()
                if model.isReloading {
                    VStack(spacing:12) {
                        ProgressView().controlSize(.small)
                        Text("Загружаю план выбранного дня…").font(.system(size:12)).foregroundStyle(.secondary)
                    }.padding(.vertical,44).frame(maxWidth:.infinity)
                        .accessibilityElement(children:.combine)
                        .accessibilityLabel("Загружаю план выбранного дня")
                } else if let plan = model.plan {
                    Text("\(PlannerTheme.dateLabel(model.selectedDate,format:"d MMMM")) · \(plan.start)–\(plan.end)")
                        .font(.system(size:11)).foregroundStyle(.secondary)
                    TimelineView(.periodic(from:Date(),by:30)) { context in
                        VStack(alignment:.leading,spacing:12) {
                            if plan.day == PlannerClock.day(context.date),
                               let current = plan.blocks.first(where:{$0.start <= PlannerClock.time(context.date) && PlannerClock.time(context.date) < $0.end}) {
                                Label("Сейчас в плане: \(current.title) · до \(current.end)",systemImage:"bolt")
                                    .font(.system(size:11)).foregroundStyle(.green).padding(11).frame(maxWidth:.infinity,alignment:.leading)
                                    .background(Color.green.opacity(0.09),in:RoundedRectangle(cornerRadius:9))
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
                    }.font(.system(size:11)).foregroundStyle(.secondary)
                    if !model.remaining.isEmpty {
                        VStack(alignment:.leading,spacing:7) {
                            Text("Не вместилось: \(PlannerTheme.duration(model.remaining.reduce(0){$0+$1.minutes}))").fontWeight(.medium)
                            ForEach(model.remaining,id:\.task_id) { work in Text("\(work.title) · ещё \(PlannerTheme.duration(work.minutes))") }
                        }.font(.system(size:11)).foregroundStyle(.orange)
                    }
                    DisclosureGroup("Как учитывается время",isExpanded:$accounting) {
                        Text("Это план, не учёт отработанного времени. Для частичного результата измени оставшиеся минуты и пересобери день. Дни рассчитываются независимо — объём между ними автоматически не вычитается.")
                            .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(4).padding(.top,8)
                    }.font(.system(size:11)).foregroundStyle(.secondary)
                    Button("Очистить план дня") { confirmClear = true }.buttonStyle(.plain).font(.system(size:11)).foregroundStyle(.secondary)
                        .disabled(model.isSavingPlan || model.isReloading)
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
        return HStack(spacing:6) {
            ForEach(0..<7,id:\.self) { i in
                let date = calendar.date(byAdding:.day,value:i,to:monday) ?? monday
                let selected = calendar.isDate(date,inSameDayAs:model.selectedDate)
                Button { model.selectDate(date) } label: {
                    VStack(spacing:7) {
                        Text(PlannerTheme.dateLabel(date,format:"EE")).font(.system(size:11))
                        Text(PlannerTheme.dateLabel(date,format:"d")).font(.system(size:16,weight:.semibold))
                        Circle().fill(calendar.isDateInToday(date) ? (selected ? Color.white : PlannerTheme.blue) : Color.clear).frame(width:3,height:3)
                    }.frame(maxWidth:.infinity).padding(.vertical,11)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(selected ? PlannerTheme.blue : Color.clear,in:RoundedRectangle(cornerRadius:13,style:.continuous))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(PlannerTheme.dateLabel(date,format:"EEEE, d MMMM"))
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
            _ = try Scheduler.make(tasks:model.tasks,settings:settings)
            model.planSettings = settings
            if model.plan == nil { model.savePlan() } else { confirmReplace = true }
        } catch { model.alert = AppAlert(message:error.localizedDescription) }
    }
    private var inspector:some View {
        VStack(spacing:16) {
            PlannerCard {
                VStack(alignment:.leading,spacing:17) {
                    HStack(spacing:9) { IconTile(symbol:"slider.horizontal.3"); Text("Настроить день").font(.system(size:14,weight:.semibold)) }
                    Text("Сколько времени ты готов выделить?").font(.system(size:11)).foregroundStyle(.secondary)
                    HStack(spacing:12) {
                        FieldCaption("Начало") { TextField("10:00",text:$model.planSettings.start).accessibilityLabel("Начало рабочего окна") }
                        FieldCaption("Конец") { TextField("12:00",text:$model.planSettings.end).accessibilityLabel("Конец рабочего окна") }
                    }
                    HStack(spacing:12) {
                        FieldCaption("Работа, мин") { TextField("50",text:$focusText).accessibilityLabel("Рабочий блок в минутах") }
                        FieldCaption("Перерыв, мин") { TextField("10",text:$pauseText).accessibilityLabel("Перерыв в минутах") }
                    }
                    Divider()
                    DisclosureGroup("Проект и занятое время",isExpanded:$advanced) {
                        VStack(alignment:.leading,spacing:14) {
                            FieldCaption("Проект") {
                                Picker("Проект",selection:$model.planSettings.project) {
                                    Text("Все проекты").tag("")
                                    ForEach(Array(Set(model.projects + (model.planSettings.project.isEmpty ? [] : [model.planSettings.project]))).sorted(),id:\.self) { Text($0).tag($0) }
                                }.labelsHidden()
                            }
                            FieldCaption("Занятые интервалы") {
                                TextEditor(text:$model.planSettings.busy).font(.system(size:12,design:.monospaced)).frame(height:72)
                                    .scrollContentBackground(.hidden).padding(6)
                                    .background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:8))
                                    .accessibilityLabel("Занятые интервалы. Один на строку: 14:00–15:30")
                            }
                            Text("Календарь не подключён. Встречи укажи вручную, по одной на строку:\n14:00–15:30\n17:00–17:30")
                                .font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(4)
                        }.padding(.top,12)
                    }.font(.system(size:11)).foregroundStyle(.secondary)
                    Button {
                        submitPlan()
                    } label: {
                        HStack {
                            Spacer()
                            if model.isSavingPlan {
                                HStack(spacing:7) { ProgressView().controlSize(.small); Text("Сохраняю…") }
                            }
                            else { Text(model.plan == nil ? "Составить план" : "Пересобрать план"); Image(systemName:"arrow.right") }
                            Spacer()
                        }
                    }.buttonStyle(PlannerPrimaryStyle()).disabled(model.isReloading || model.isSavingPlan)
                    Text("С перерывами и без пересечений.").font(.system(size:11)).foregroundStyle(.secondary).frame(maxWidth:.infinity)
                }.textFieldStyle(.roundedBorder)
            }.disabled(model.isReloading || model.isSavingPlan)
            PlannerCard {
                VStack(alignment:.leading,spacing:14) {
                    HStack(spacing:9) { IconTile(symbol:"leaf",tint:.green); Text("Без перегрузки").font(.system(size:14,weight:.semibold)) }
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
                }.font(.system(size:11)).foregroundStyle(.secondary).lineSpacing(4)
            }
            Button { model.page = .assistant } label: {
                HStack(spacing:11) {
                    IconTile(symbol:"sparkles",tint:.purple)
                    VStack(alignment:.leading,spacing:4) {
                        Text("Не знаешь, с чего начать?").font(.system(size:11,weight:.semibold))
                        Text("Разберём задачи вместе.").font(.system(size:11))
                    }
                    Spacer(); Image(systemName:"arrow.right")
                }.foregroundStyle(.secondary).padding(10)
            }.buttonStyle(.plain)
        }
    }
}

@MainActor struct TimelineBlockView:View {
    @EnvironmentObject private var model:AppModel
    let block:PlanBlock
    let task:PlannerTask?
    private var tint:Color { block.kind == "work" ? PlannerTheme.project(block.project ?? "") : .secondary }
    var body:some View {
        HStack(alignment:.top,spacing:13) {
            VStack(alignment:.leading,spacing:6) {
                Text(block.start).foregroundStyle(.primary)
                Text(block.end).foregroundStyle(.secondary)
            }.font(.system(size:11)).monospacedDigit().frame(width:42,alignment:.leading).padding(.top,14)
            HStack(spacing:0) {
                if block.kind == "work" { RoundedRectangle(cornerRadius:2).fill(tint).frame(width:3).padding(.vertical,8) }
                VStack(alignment:.leading,spacing:8) {
                    HStack(spacing:5) {
                        if block.kind != "work" { Image(systemName:block.kind == "break" ? "cup.and.saucer" : "calendar") }
                        Text(block.kind == "work" ? "\(block.project ?? "") · \(block.minutes) мин" : block.kind == "break" ? "\(block.minutes) мин для себя" : "Внесено вручную")
                    }.font(.system(size:11)).foregroundStyle(tint)
                    Text(block.title).font(.system(size:13,weight:block.kind == "work" ? .semibold : .regular))
                        .strikethrough(task?.status == "done").fixedSize(horizontal:false,vertical:true)
                    if let task {
                        Button { model.toggle(task) } label: {
                            Label(task.status == "done" ? "Выполнено · вернуть в работу" : "Задача готова целиком",systemImage:"checkmark")
                                .font(.system(size:11)).foregroundStyle(tint)
                        }.buttonStyle(.plain)
                    }
                }.padding(13).frame(maxWidth:.infinity,alignment:.leading)
            }
            .background(block.kind == "break" ? Color.clear : tint.opacity(0.09),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(tint.opacity(block.kind == "break" ? 0.2 : 0),style:StrokeStyle(lineWidth:1,dash:block.kind == "break" ? [3,3] : [])))
            .opacity(task?.status == "done" ? 0.55 : 1)
        }
    }
}
