import SwiftUI
import AppKit
#if canImport(PlannerCore)
import PlannerCore
#endif

@MainActor struct RootView:View {
    @EnvironmentObject private var model:AppModel
    let launchConfiguration:PlannerLaunchConfiguration
    @AppStorage("reduceTransparency") private var reduceTransparency = false
    @AppStorage("reduceMotion") private var reduceMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    var body:some View {
        GeometryReader { viewport in
            let metrics = PlannerLayoutMetrics(viewport:viewport.size)
            content(metrics:metrics)
                .environment(\.plannerLayout,metrics)
        }
    }
    private func content(metrics:PlannerLayoutMetrics) -> some View {
        NavigationSplitView {
            sidebar(metrics:metrics).navigationSplitViewColumnWidth(
                min:metrics.sidebarMinimum,
                ideal:metrics.sidebarIdeal,
                max:metrics.sidebarMaximum
            )
        } detail: {
            ZStack(alignment:.bottom) {
                WorkspaceBackground()
                if let error = launchConfiguration.errorMessage {
                    launchFailure(error,metrics:metrics)
                } else if model.isOpeningStore {
                    startupLoading(metrics:metrics)
                } else if let error = model.startupError {
                    startupFailure(error,metrics:metrics)
                } else {
                    switch model.page {
                    case .today:TodayView()
                    case .tasks:TasksView()
                    case .assistant:AssistantView()
                    }
                }
                if let toast = model.toast {
                    Label(toast,systemImage:"checkmark.circle.fill")
                        .plannerFont(size:12,weight:.medium)
                        .padding(.horizontal,metrics.scaled(20)).padding(.vertical,metrics.scaled(13))
                        .background(.regularMaterial,in:Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                        .shadow(color:.black.opacity(0.1),radius:metrics.scaled(16),y:metrics.scaled(5))
                        .padding(.bottom,metrics.scaled(22)).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .toolbar {
                ToolbarItem(placement:.navigation) {
                    HStack(spacing:metrics.scaled(12)) {
                        Text("Моё пространство").foregroundStyle(.secondary)
                        Text("/").foregroundStyle(.tertiary)
                        Text(model.page.title).fontWeight(.medium)
                    }.plannerFont(size:11)
                }
                ToolbarItem(placement:.automatic) {
                    if launchConfiguration.isQADatabase {
                        Label("Тестовая база",systemImage:"testtube.2")
                            .plannerFont(size:11,weight:.semibold).foregroundStyle(.orange)
                            .help(model.databaseURL.path)
                    } else if launchConfiguration.errorMessage != nil {
                        Label("QA-запуск заблокирован",systemImage:"exclamationmark.shield")
                            .plannerFont(size:11,weight:.semibold).foregroundStyle(.orange)
                    } else {
                        Label("На этом Mac",systemImage:"lock").plannerFont(size:11).foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement:.primaryAction) {
                    Button { model.showSettings = true } label: {
                        Image(systemName:"slider.horizontal.3").plannerFont(size:13)
                    }
                        .accessibilityLabel("Открыть настройки")
                        .help("Настройки · ⌘,")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .plannerFont(size:13)
        .controlSize(metrics.controlSize)
        .tint(PlannerTheme.blue)
        .transaction { if reduceMotion || systemReduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .sheet(item:$model.editor) { item in TaskEditorView(item:item).environmentObject(model) }
        .sheet(isPresented:$model.showSettings) { SettingsView().environmentObject(model) }
        .alert(item:$model.alert) { alert in
            Alert(title:Text("Планировщик"),message:Text(alert.message),dismissButton:.default(Text("Понятно")))
        }
        .task { if model.store != nil, model.startupError == nil { await model.checkHealth() } }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            if model.store != nil, model.startupError == nil { model.perform { try model.reload() } }
        }
    }
    private func startupLoading(metrics:PlannerLayoutMetrics) -> some View {
        VStack(spacing:metrics.scaled(14)) {
            ProgressView().controlSize(metrics.controlSize)
            Text("Открываю локальные данные…").plannerFont(size:13,weight:.medium)
            Text("Проверяю базу и безопасную резервную копию.")
                .plannerFont(size:11).foregroundStyle(.secondary)
        }.padding(metrics.scaled(40))
            .accessibilityElement(children:.combine)
            .accessibilityLabel("Открываю локальные данные. Проверяю базу и безопасную резервную копию")
    }
    private func sidebar(metrics:PlannerLayoutMetrics) -> some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:metrics.scaled(11)) {
                Image(systemName:"checkmark.square")
                    .plannerFont(size:24,weight:.medium).foregroundStyle(.white)
                    .frame(width:metrics.scaled(39),height:metrics.scaled(39))
                    .background(LinearGradient(colors:[.blue,PlannerTheme.blue],startPoint:.topLeading,endPoint:.bottomTrailing),
                                in:RoundedRectangle(cornerRadius:metrics.scaled(12),style:.continuous))
                    .shadow(color:.blue.opacity(0.15),radius:metrics.scaled(8),y:metrics.scaled(4))
                    .accessibilityHidden(true)
                VStack(alignment:.leading,spacing:metrics.scaled(4)) {
                    Text("Планировщик").plannerFont(size:14,weight:.semibold)
                    Text("Личное пространство").plannerFont(size:11).foregroundStyle(.secondary)
                }
            }.padding(.horizontal,metrics.scaled(20)).padding(.top,metrics.scaled(22)).padding(.bottom,metrics.scaled(26))
            Button {
                model.showTaskSearch()
            } label: {
                HStack(spacing:metrics.scaled(8)) { Image(systemName:"magnifyingglass"); Text("Найти задачу"); Spacer(); Text("⌘F").foregroundStyle(.tertiary) }
                    .plannerFont(size:11).foregroundStyle(.secondary).padding(metrics.scaled(10))
                    .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:metrics.scaled(9)))
                    .overlay(RoundedRectangle(cornerRadius:metrics.scaled(9)).strokeBorder(Color.primary.opacity(0.06)))
            }.buttonStyle(.plain).padding(.horizontal,metrics.scaled(17)).padding(.bottom,metrics.scaled(22))
                .disabled(!model.dataReady)
            ScrollView {
                VStack(alignment:.leading,spacing:metrics.scaled(6)) {
                    Text("Моё пространство").plannerFont(size:11,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,metrics.scaled(13)).padding(.bottom,metrics.scaled(5))
                    ForEach(PlannerPage.allCases) { page in
                        Button {
                            if page == .tasks { model.showTasks() } else { model.page = page }
                        } label: {
                            HStack(spacing:metrics.scaled(10)) {
                                IconTile(symbol:page.symbol,tint:page.tint,size:26)
                                Text(page.title).plannerFont(size:12,weight:model.page == page ? .semibold : .regular)
                                Spacer()
                                if page == .tasks { Text("\(model.activeTasks.count)").plannerFont(size:11).foregroundStyle(.secondary) }
                            }.padding(.horizontal,metrics.scaled(10)).padding(.vertical,metrics.scaled(9))
                                .background(model.page == page ? Color(nsColor:.controlBackgroundColor) : Color.clear,
                                            in:RoundedRectangle(cornerRadius:metrics.scaled(11),style:.continuous))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(model.page == page ? .isSelected : [])
                            .disabled(!model.dataReady)
                    }
                    Text("Проекты").plannerFont(size:11,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,metrics.scaled(13)).padding(.top,metrics.scaled(25)).padding(.bottom,metrics.scaled(6))
                    if model.activeProjects.isEmpty {
                        Text("Появятся вместе с задачами").plannerFont(size:11).foregroundStyle(.secondary)
                            .padding(.horizontal,metrics.scaled(13))
                    }
                    ForEach(model.activeProjects,id:\.self) { project in
                        Button {
                            model.projectFilter = project; model.taskStatus = "todo"; model.search = ""; model.page = .tasks
                        } label: {
                            HStack(spacing:metrics.scaled(12)) {
                                Circle().fill(PlannerTheme.project(project)).frame(width:metrics.scaled(6),height:metrics.scaled(6))
                                Text(project).lineLimit(1)
                                Spacer()
                                Text("\(model.activeTasks.filter{$0.project == project}.count)").foregroundStyle(.tertiary)
                            }.plannerFont(size:11).foregroundStyle(.secondary)
                                .padding(.horizontal,metrics.scaled(13)).padding(.vertical,metrics.scaled(9))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal,metrics.scaled(12))
            }
            Spacer(minLength:metrics.scaled(12))
            VStack(alignment:.leading,spacing:metrics.scaled(9)) {
                if launchConfiguration.isQADatabase {
                    Label("Тестовая база",systemImage:"testtube.2")
                        .plannerFont(size:11,weight:.semibold).foregroundStyle(.orange)
                        .help(model.databaseURL.path)
                    Divider()
                }
                Label("На твоём Mac",systemImage:"desktopcomputer").plannerFont(size:11,weight:.semibold)
                HStack(spacing:metrics.scaled(6)) {
                    Circle().fill(model.health.ready ? Color.green : Color.orange)
                        .frame(width:metrics.scaled(5),height:metrics.scaled(5))
                    Text(model.checkingHealth ? "Проверяю Ollama…" : model.health.ready ? "Модель готова к работе" : "ИИ требует внимания")
                        .plannerFont(size:11).foregroundStyle(.secondary)
                }
                Button { Task { await model.checkHealth() } } label: {
                    Label("Проверить связь",systemImage:"arrow.triangle.2.circlepath").plannerFont(size:11)
                }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(model.checkingHealth)
                    .accessibilityLabel(model.checkingHealth ? "Проверяю связь с Ollama" : "Проверить связь с Ollama")
            }.padding(metrics.scaled(13)).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:metrics.scaled(12)))
                .overlay(RoundedRectangle(cornerRadius:metrics.scaled(12)).strokeBorder(Color.primary.opacity(0.06)))
                .padding(.horizontal,metrics.scaled(17)).padding(.bottom,metrics.scaled(16))
            Button { model.showSettings = true } label: {
                HStack(spacing:metrics.scaled(10)) {
                    Text("А").plannerFont(size:12,weight:.semibold).foregroundStyle(.white)
                        .frame(width:metrics.scaled(32),height:metrics.scaled(32))
                        .background(LinearGradient(colors:[Color.gray,Color.blue.opacity(0.6)],startPoint:.topLeading,endPoint:.bottomTrailing),in:Circle())
                    VStack(alignment:.leading,spacing:metrics.scaled(3)) {
                        Text("Андрей").plannerFont(size:12,weight:.semibold)
                        Text("Настройки и данные").plannerFont(size:11).foregroundStyle(.secondary)
                    }
                    Spacer(); Image(systemName:"gearshape").plannerFont(size:12).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal,metrics.scaled(20)).padding(.bottom,metrics.scaled(20))
                .accessibilityLabel("Открыть настройки и данные")
        }
        .background((reduceTransparency || systemReduceTransparency) ? AnyShapeStyle(Color(nsColor:.windowBackgroundColor)) : AnyShapeStyle(.ultraThinMaterial))
    }
    private func launchFailure(_ error:String,metrics:PlannerLayoutMetrics) -> some View {
        VStack(spacing:metrics.scaled(20)) {
            EmptyState(symbol:"exclamationmark.shield",title:"QA-запуск заблокирован",text:error)
            Text("Приложение не пыталось открыть рабочую базу. Исправь аргумент запуска и открой его снова.")
                .plannerFont(size:12).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(metrics.scaled(40)).frame(maxWidth:metrics.scaled(620))
    }
    private func startupFailure(_ error:String,metrics:PlannerLayoutMetrics) -> some View {
        let canRecover = model.store != nil
        return VStack(spacing:metrics.scaled(20)) {
            EmptyState(symbol:"externaldrive.badge.exclamationmark",
                       title:canRecover ? "Не удалось прочитать данные" : "Не удалось открыть данные",text:error)
            Text(canRecover
                 ? "База открыта в режиме восстановления. Можно сохранить исходную копию или экспортировать необработанные записи; приложение не заменяет файл пустой базой."
                 : "Исходная база не заменена пустой. Закрой старую версию и проверь доступ к папке данных.")
                .plannerFont(size:12).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing:metrics.scaled(8)) {
                Button("Открыть папку данных") { model.revealData() }
                if canRecover {
                    Button("Экспорт JSON…") { model.exportData() }
                    Button("Копия базы…") { model.backupData() }
                }
                Button("Повторить") { model.openStore() }.buttonStyle(PlannerPrimaryStyle())
            }
        }.padding(metrics.scaled(40)).frame(maxWidth:metrics.scaled(600))
    }
}
