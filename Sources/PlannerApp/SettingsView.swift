import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct SettingsView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("reduceTransparency") private var reduceTransparency = false
    @AppStorage("reduceMotion") private var reduceMotion = false
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:layout.scaled(6)) {
                    Text("Твоё пространство").plannerFont(size:23,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Text("Планировщик Андрея · Native 0.6.0").plannerFont(size:11).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
                    .controlSize(layout.controlSize)
                    .disabled(model.recoveryActivity.isBusy || model.recoveryPreview != nil)
            }.padding(layout.scaled(24))
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(20)) {
                    PlannerCard {
                        VStack(alignment:.leading,spacing:layout.scaled(16)) {
                            Label("Оформление",systemImage:"paintbrush").plannerFont(size:14,weight:.semibold)
                                .accessibilityAddTraits(.isHeader)
                            Picker("Тема",selection:$appearance) {
                                Text("Как в системе").tag("system"); Text("Светлая").tag("light"); Text("Тёмная").tag("dark")
                            }.pickerStyle(.segmented)
                            Toggle("Уменьшить прозрачность",isOn:effectiveReduceTransparency)
                                .disabled(systemReduceTransparency)
                            Toggle("Уменьшить движение",isOn:effectiveReduceMotion)
                                .disabled(systemReduceMotion)
                            if systemReduceTransparency || systemReduceMotion {
                                Label("Часть параметров включена в системных настройках Универсального доступа.",
                                      systemImage:"accessibility")
                                    .plannerFont(size:10).foregroundStyle(.secondary)
                            }
                        }.plannerFont(size:12).controlSize(layout.controlSize)
                    }
                    PlannerCard {
                        VStack(alignment:.leading,spacing:layout.scaled(13)) {
                            Label("Локальный помощник",systemImage:"sparkles").plannerFont(size:14,weight:.semibold)
                                .accessibilityAddTraits(.isHeader)
                            Text("Qwen3 · 4B через Ollama").plannerFont(size:12,weight:.medium)
                            Text(model.health.message).plannerFont(size:11).foregroundStyle(model.health.ready ? Color.green : Color.secondary).textSelection(.enabled)
                            Text("Адрес: 127.0.0.1:11434. Без облачного запасного сервиса. Задачи и расчёт расписания работают без ИИ.")
                                .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                            ViewThatFits(in:.horizontal) {
                                HStack(spacing:layout.scaled(8)) { assistantButtons }
                                VStack(alignment:.leading,spacing:layout.scaled(8)) { assistantButtons }
                            }.controlSize(layout.controlSize)
                            Text("Если модели нет: ollama pull qwen3:4b").plannerFont(size:11,design:.monospaced).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    dataLocationCard
                    automaticBackupsCard
                    recoveryAndTransferCard
                    Text("Это локальный планировщик, не круглосуточный агент. Внешние чаты, календари и облачные хранилища пока не подключены. Обычные материалы проектов остаются в выбранных тобой папках; только материалы импортированного архива проекта копируются в защищённую папку приложения. Автозапуска и фоновой службы нет. Закрытие последнего окна завершает приложение.")
                        .plannerFont(size:11).foregroundStyle(.secondary).lineSpacing(layout.scaled(4))
                }.padding(layout.scaled(22))
            }
        }.frame(width:layout.scaled(720),height:layout.scaled(700))
            .background(WorkspaceBackground())
            .overlay { DataRecoveryOverlay().environmentObject(model) }
            .interactiveDismissDisabled(
                model.recoveryActivity.isBusy || model.recoveryPreview != nil ||
                    model.projectArchiveActivity.isBusy || model.projectArchivePreview != nil
            )
    }
    private var effectiveReduceTransparency:Binding<Bool> {
        Binding(
            get:{ reduceTransparency || systemReduceTransparency },
            set:{ if !systemReduceTransparency { reduceTransparency = $0 } }
        )
    }
    private var effectiveReduceMotion:Binding<Bool> {
        Binding(
            get:{ reduceMotion || systemReduceMotion },
            set:{ if !systemReduceMotion { reduceMotion = $0 } }
        )
    }
    @ViewBuilder private var assistantButtons:some View {
        Button(model.checkingHealth ? "Проверяю…" : "Проверить связь") { Task { await model.checkHealth() } }.disabled(model.checkingHealth)
        Button("Открыть Ollama") { model.openOllama() }
    }
    private var dataLocationCard:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                HStack(spacing:layout.scaled(10)) {
                    Label("Локальное хранилище",systemImage:"externaldrive").plannerFont(size:14,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Показать в Finder") { model.revealData() }
                        .buttonStyle(PlannerSecondaryStyle())
                }
                if PlannerLaunchConfiguration.validatedQADatabaseURL(model.databaseURL.path) != nil {
                    Label("Тестовая база",systemImage:"testtube.2")
                        .plannerFont(size:12,weight:.semibold).foregroundStyle(.orange)
                }
                Text(model.databaseURL.path)
                    .plannerFont(size:10,design:.monospaced).foregroundStyle(.secondary).textSelection(.enabled)
                if let backup = model.backupPath {
                    Label("Перед обновлением создана защищённая копия",systemImage:"checkmark.shield.fill")
                        .plannerFont(size:11,weight:.medium).foregroundStyle(.green)
                        .help(backup)
                }
            }
        }
    }

    private var automaticBackupsCard:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                HStack(alignment:.top,spacing:layout.scaled(12)) {
                    VStack(alignment:.leading,spacing:layout.scaled(5)) {
                        Label("Автоматические копии",systemImage:"clock.arrow.circlepath")
                            .plannerFont(size:14,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                        automaticBackupStatus
                    }
                    Spacer(minLength:layout.scaled(12))
                    equalActions {
                        Button(model.automaticBackupStatus.isRunning ? "Создаю…" : "Создать сейчас") {
                            model.createAutomaticBackupNow()
                        }
                        .disabled(model.automaticBackupStatus.isRunning || model.recoveryActivity.blocksDataAccess)
                        Button("Показать копии") { model.revealAutomaticBackups() }
                    }
                }
                Text("Планировщик проверяет копию после успешного открытия базы, хранит до 14 последних снимков и никогда не удаляет ручные или миграционные копии.")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            }
        }
    }

    @ViewBuilder private var automaticBackupStatus:some View {
        if model.automaticBackupStatus.isRunning {
            Label("Создаю согласованный снимок базы…",systemImage:"arrow.triangle.2.circlepath")
                .plannerFont(size:11).foregroundStyle(.secondary)
        } else if let error = model.automaticBackupStatus.lastError {
            Label("Последняя попытка не удалась",systemImage:"exclamationmark.triangle.fill")
                .plannerFont(size:11,weight:.medium).foregroundStyle(.orange).help(error)
        } else if let date = model.automaticBackupStatus.lastSuccess {
            HStack(spacing:layout.scaled(7)) {
                Label("Последняя:",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                Text(date,format:.dateTime.day().month().year().hour().minute())
                if model.automaticBackupStatus.retainedCount > 0 {
                    Text("· \(model.automaticBackupStatus.retainedCount) сохранено").foregroundStyle(.secondary)
                }
            }.plannerFont(size:11)
        } else {
            Text("Копия будет создана после открытия готовой базы.")
                .plannerFont(size:11).foregroundStyle(.secondary)
        }
    }

    private var recoveryAndTransferCard:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(15)) {
                Label("Восстановление и перенос",systemImage:"arrow.triangle.2.circlepath.circle")
                    .plannerFont(size:14,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                recoveryRow(
                    symbol:"externaldrive.fill",tint:.blue,title:"Полная копия SQLite",
                    text:"Сохраняет задачи, переписку и защищённые ссылки на материалы. Исходные файлы материалов остаются на диске."
                ) {
                    Button("Сохранить копию…") { model.backupData() }
                        .disabled(model.store == nil || model.isOpeningStore || model.recoveryActivity.blocksDataAccess)
                    Button("Восстановить…") { model.chooseSQLiteRestore() }
                        .disabled(model.isOpeningStore || model.recoveryActivity.isBusy)
                }
                Divider()
                recoveryRow(
                    symbol:"doc.text.fill",tint:.purple,title:"Безопасный JSON",
                    text:"Подходит для переноса записей. Локальные пути, закладки и сами файлы материалов в JSON не входят."
                ) {
                    Button("Экспорт JSON…") { model.exportData() }
                        .disabled(model.store == nil || model.isOpeningStore || model.recoveryActivity.blocksDataAccess)
                    Button("Импорт JSON…") { model.chooseJSONImport() }
                        .disabled(model.isOpeningStore || model.recoveryActivity.isBusy)
                }
                Divider()
                VStack(alignment:.leading,spacing:layout.scaled(11)) {
                    recoveryDescription(
                        symbol:"shippingbox.fill",tint:.teal,title:"Архив проекта",
                        text:"Переносит один проект вместе с этапами, задачами, зависимостями, заметками и копиями его материалов. Импорт всегда создаёт новый проект."
                    )
                    if !model.projectRecords.isEmpty {
                        Picker("Проект для экспорта",selection:$model.projectArchiveExportProjectID) {
                            ForEach(model.projectRecords.sorted {
                                $0.name.localizedStandardCompare($1.name) == .orderedAscending
                            }) { project in
                                Text(project.name).tag(Optional(project.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .controlSize(layout.controlSize)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    }
                    equalActions {
                        Button("Экспорт проекта…") {
                            if let id = model.projectArchiveExportProjectID {
                                model.exportProjectArchive(projectID:id)
                            }
                        }
                        .disabled(
                            model.projectArchiveExportProjectID == nil || model.isOpeningStore ||
                                model.recoveryActivity.isBusy || model.projectArchiveActivity.isBusy
                        )
                        Button("Импорт проекта…") { model.chooseProjectArchiveImport() }
                            .disabled(
                                model.isOpeningStore || model.recoveryActivity.isBusy ||
                                    model.projectArchiveActivity.isBusy
                            )
                    }
                }
                Text("Перед любым восстановлением текущая база автоматически сохраняется в отдельную аварийную копию. Новые копии создаются с правами 0600 и не перезаписывают существующие файлы.")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            }
        }
    }

    private func recoveryRow<Actions:View>(symbol:String,tint:Color,title:String,text:String,
                                           @ViewBuilder actions:()->Actions) -> some View {
        ViewThatFits(in:.horizontal) {
            HStack(alignment:.center,spacing:layout.scaled(12)) {
                recoveryDescription(symbol:symbol,tint:tint,title:title,text:text)
                Spacer(minLength:layout.scaled(14))
                equalActions(actions:actions)
            }
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                recoveryDescription(symbol:symbol,tint:tint,title:title,text:text)
                equalActions(actions:actions)
            }
        }
    }

    private func recoveryDescription(symbol:String,tint:Color,title:String,text:String) -> some View {
        HStack(alignment:.top,spacing:layout.scaled(10)) {
            IconTile(symbol:symbol,tint:tint,size:32)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(title).plannerFont(size:12,weight:.semibold)
                Text(text).plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(2))
                    .fixedSize(horizontal:false,vertical:true)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func equalActions<Actions:View>(@ViewBuilder actions:()->Actions) -> some View {
        HStack(spacing:layout.scaled(8)) {
            actions()
        }
        .buttonStyle(RecoveryEqualButtonStyle())
        .controlSize(layout.controlSize)
    }
}

private struct RecoveryEqualButtonStyle:ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.plannerLayout) private var layout

    func makeBody(configuration:Configuration) -> some View {
        configuration.label
            .plannerFont(size:11,weight:.semibold)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal:false,vertical:true)
            .padding(.vertical,layout.scaled(9))
            .frame(width:layout.scaled(150))
            .frame(minHeight:layout.scaled(36))
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .background(background(configuration.isPressed),
                        in:RoundedRectangle(cornerRadius:layout.scaled(10),style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(10),style:.continuous)
                .strokeBorder(Color.primary.opacity(isEnabled ? 0.13 : 0.07)))
    }

    private func background(_ pressed:Bool) -> Color {
        guard isEnabled else { return Color.secondary.opacity(0.08) }
        if colorScheme == .dark { return Color.white.opacity(pressed ? 0.12 : 0.055) }
        return Color.white.opacity(pressed ? 0.7 : 1)
    }
}

@MainActor struct DataRecoveryOverlay:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @AppStorage("reduceTransparency") private var reduceTransparency = false

    var body:some View {
        Group {
            if let preview = model.projectArchivePreview {
                backdrop { projectArchivePreviewCard(preview) }
            } else if model.projectArchiveActivity == .inspecting {
                backdrop {
                    progressCard(
                        title:"Проверяю архив проекта",
                        text:"Проверяю структуру, связи, размеры и контрольные суммы материалов."
                    )
                }
            } else if model.projectArchiveActivity == .exporting {
                backdrop {
                    progressCard(
                        title:"Создаю архив проекта",
                        text:"Копирую материалы и формирую переносимый пакет. Не закрывай приложение."
                    )
                }
            } else if model.projectArchiveActivity == .importing {
                backdrop {
                    progressCard(
                        title:"Импортирую проект",
                        text:"Копирую проверенные материалы и создаю независимый проект в одной транзакции."
                    )
                }
            } else if let report = model.projectArchiveReport {
                backdrop { projectArchiveReportCard(report) }
            } else if let preview = model.recoveryPreview {
                backdrop { previewCard(preview) }
            } else if case .inspecting(let kind) = model.recoveryActivity {
                backdrop { progressCard(title:"Проверяю источник",text:kind == .sqliteRestore
                    ? "Проверяю целостность, версию и содержимое копии."
                    : "Проверяю формат, связи и данные безопасного JSON.") }
            } else if case .applying(let kind) = model.recoveryActivity {
                backdrop { progressCard(title:kind == .sqliteRestore ? "Восстанавливаю данные" : "Импортирую данные",
                                        text:"Сначала сохраняю текущую базу. Не закрывай приложение до завершения проверки.") }
            } else if let report = model.recoveryReport {
                backdrop { reportCard(report) }
            }
        }
    }

    private func projectArchivePreviewCard(_ preview:AppProjectArchivePreview) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(17)) {
            dialogHeader(
                symbol:"shippingbox.fill",tint:.teal,
                title:"Импорт проекта",
                text:"Архив «\(preview.sourceName)» проверен. Он будет добавлен как новый проект и не изменит существующие данные."
            )
            Divider()
            VStack(alignment:.leading,spacing:layout.scaled(7)) {
                Text("Название нового проекта").plannerFont(size:10,weight:.semibold)
                TextField("Название проекта",text:$model.projectArchiveImportName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(layout.controlSize)
            }
            projectArchiveSummary(
                stages:preview.stageCount,tasks:preview.taskCount,
                notes:preview.noteCount,materials:preview.materialCount
            )
            Label(
                "Материалы будут скопированы в локальное хранилище Планировщика. Исходный архив после импорта больше не нужен.",
                systemImage:"checkmark.shield.fill"
            )
            .plannerFont(size:10).foregroundStyle(.secondary)
            .fixedSize(horizontal:false,vertical:true)
            HStack(spacing:layout.scaled(10)) {
                dialogButton("Отмена",tint:nil) { model.cancelProjectArchivePreview() }
                dialogButton("Импортировать проект",tint:PlannerTheme.blue) {
                    model.confirmProjectArchiveImport()
                }
            }.frame(maxWidth:.infinity,alignment:.trailing)
        }
        .padding(layout.scaled(22))
        .frame(width:layout.scaled(570))
        .background(dialogBackground,in:RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color:.black.opacity(0.2),radius:layout.scaled(30),y:layout.scaled(12))
        .accessibilityElement(children:.contain)
    }

    private func projectArchiveReportCard(_ report:AppProjectArchiveReport) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(17)) {
            dialogHeader(
                symbol:"checkmark.shield.fill",tint:.green,
                title:"Проект импортирован",
                text:"«\(report.projectName)» добавлен как независимый проект и готов к работе."
            )
            Divider()
            projectArchiveSummary(
                stages:report.stageCount,tasks:report.taskCount,
                notes:report.noteCount,materials:report.materialCount
            )
            HStack(spacing:layout.scaled(10)) {
                dialogButton("Показать материалы",tint:nil) { model.revealImportedProjectMaterials() }
                dialogButton("Готово",tint:PlannerTheme.blue) { model.dismissProjectArchiveReport() }
            }.frame(maxWidth:.infinity,alignment:.trailing)
        }
        .padding(layout.scaled(22))
        .frame(width:layout.scaled(570))
        .background(dialogBackground,in:RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color:.black.opacity(0.2),radius:layout.scaled(30),y:layout.scaled(12))
        .accessibilityElement(children:.contain)
    }

    private func projectArchiveSummary(stages:Int,tasks:Int,notes:Int,materials:Int) -> some View {
        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:layout.scaled(8)),count:4),
                  spacing:layout.scaled(8)) {
            summaryCell("Этапы",stages)
            summaryCell("Задачи",tasks)
            summaryCell("Заметки",notes)
            summaryCell("Материалы",materials)
        }
    }

    private func backdrop<Content:View>(@ViewBuilder content:()->Content) -> some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea()
            content()
                .padding(layout.scaled(24))
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .transition(.opacity)
        .zIndex(100)
    }

    private func previewCard(_ preview:AppRecoveryPreview) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(17)) {
            dialogHeader(
                symbol:preview.kind == .sqliteRestore ? "externaldrive.badge.checkmark" : "doc.badge.arrow.up",
                tint:preview.kind == .sqliteRestore ? .blue : .purple,
                title:preview.kind.title,
                text:"Проверь содержимое «\(preview.sourceName)» перед заменой текущих данных."
            )
            Divider()
            Text(preview.versionText).plannerFont(size:11,weight:.semibold).foregroundStyle(.secondary)
            summaryGrid(preview.summary)
            if !preview.warnings.isEmpty {
                VStack(alignment:.leading,spacing:layout.scaled(7)) {
                    ForEach(Array(preview.warnings.enumerated()),id:\.offset) { _,warning in
                        Label(warning,systemImage:"exclamationmark.triangle.fill")
                            .plannerFont(size:10).foregroundStyle(.orange)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
                .padding(layout.scaled(12)).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
            }
            HStack(spacing:layout.scaled(10)) {
                dialogButton("Отмена",tint:nil) { model.cancelRecoveryPreview() }
                dialogButton(preview.kind.actionTitle,tint:.red) { model.confirmRecoveryPreview() }
            }.frame(maxWidth:.infinity,alignment:.trailing)
        }
        .padding(layout.scaled(22))
        .frame(width:layout.scaled(570))
        .background(dialogBackground,in:RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color:.black.opacity(0.2),radius:layout.scaled(30),y:layout.scaled(12))
        .accessibilityElement(children:.contain)
    }

    private func reportCard(_ report:AppRecoveryReport) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(17)) {
            dialogHeader(
                symbol:"checkmark.shield.fill",tint:.green,
                title:report.kind == .sqliteRestore ? "Данные восстановлены" : "JSON импортирован",
                text:"Новая база проверена и готова к работе."
            )
            Divider()
            summaryGrid(report.summary)
            VStack(alignment:.leading,spacing:layout.scaled(5)) {
                Text("Аварийная копия прежней базы").plannerFont(size:10,weight:.semibold)
                Text(report.emergencyBackupURL.path)
                    .plannerFont(size:9,design:.monospaced).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(2)
            }
            if !report.warnings.isEmpty {
                ForEach(Array(report.warnings.enumerated()),id:\.offset) { _,warning in
                    Text(warning).plannerFont(size:9).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
            HStack(spacing:layout.scaled(10)) {
                dialogButton("Показать копию",tint:nil) {
                    model.revealRecoveryBackup(report.emergencyBackupURL)
                }
                dialogButton("Готово",tint:PlannerTheme.blue) { model.dismissRecoveryReport() }
            }.frame(maxWidth:.infinity,alignment:.trailing)
        }
        .padding(layout.scaled(22))
        .frame(width:layout.scaled(570))
        .background(dialogBackground,in:RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color:.black.opacity(0.2),radius:layout.scaled(30),y:layout.scaled(12))
        .accessibilityElement(children:.contain)
    }

    private func progressCard(title:String,text:String) -> some View {
        VStack(spacing:layout.scaled(14)) {
            ProgressView().controlSize(.large)
            Text(title).plannerFont(size:16,weight:.semibold)
            Text(text).plannerFont(size:11).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth:layout.scaled(360))
        }
        .padding(layout.scaled(30))
        .frame(width:layout.scaled(450))
        .background(dialogBackground,in:RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(18),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color:.black.opacity(0.2),radius:layout.scaled(30),y:layout.scaled(12))
        .accessibilityElement(children:.combine)
    }

    private func dialogHeader(symbol:String,tint:Color,title:String,text:String) -> some View {
        HStack(alignment:.top,spacing:layout.scaled(12)) {
            IconTile(symbol:symbol,tint:tint,size:42)
            VStack(alignment:.leading,spacing:layout.scaled(5)) {
                Text(title).plannerFont(size:18,weight:.semibold)
                Text(text).plannerFont(size:11).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private func summaryGrid(_ summary:DatabaseSummary) -> some View {
        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:layout.scaled(8)),count:3),
                  spacing:layout.scaled(8)) {
            summaryCell("Проекты",summary.projects)
            summaryCell("Задачи",summary.tasks)
            summaryCell("Заметки",summary.notes)
            summaryCell("Материалы",summary.materials)
            summaryCell("Сообщения",summary.messages)
            summaryCell("SQLite",summary.sqliteVersion)
        }
    }

    private func summaryCell(_ title:String,_ value:Int) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(3)) {
            Text("\(value)").plannerFont(size:15,weight:.semibold)
            Text(title).plannerFont(size:9).foregroundStyle(.secondary)
        }
        .padding(layout.scaled(10)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
    }

    private func dialogButton(_ title:String,tint:Color?,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Text(title).plannerFont(size:12,weight:.semibold)
                .lineLimit(2).multilineTextAlignment(.center)
                .fixedSize(horizontal:false,vertical:true)
                .padding(.vertical,layout.scaled(11))
                .frame(width:layout.scaled(190))
                .frame(minHeight:layout.scaled(42))
                .foregroundStyle(tint == nil ? Color.primary : Color.white)
                .background(
                    tint ?? Color.primary.opacity(0.06),
                    in:RoundedRectangle(cornerRadius:layout.scaled(11),style:.continuous)
                )
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(11),style:.continuous)
                    .strokeBorder(Color.primary.opacity(tint == nil ? 0.13 : 0)))
        }.buttonStyle(.plain)
    }

    private var dialogBackground:AnyShapeStyle {
        (reduceTransparency || systemReduceTransparency)
            ? AnyShapeStyle(Color(nsColor:.windowBackgroundColor))
            : AnyShapeStyle(.regularMaterial)
    }
}
