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
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min:205,ideal:225,max:280)
        } detail: {
            ZStack(alignment:.bottom) {
                WorkspaceBackground()
                if let error = launchConfiguration.errorMessage {
                    launchFailure(error)
                } else if model.isOpeningStore {
                    startupLoading
                } else if let error = model.startupError {
                    startupFailure(error)
                } else {
                    switch model.page {
                    case .today:TodayView()
                    case .tasks:TasksView()
                    case .assistant:AssistantView()
                    }
                }
                if let toast = model.toast {
                    Label(toast,systemImage:"checkmark.circle.fill")
                        .font(.system(size:12,weight:.medium)).padding(.horizontal,20).padding(.vertical,13)
                        .background(.regularMaterial,in:Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                        .shadow(color:.black.opacity(0.1),radius:16,y:5)
                        .padding(.bottom,22).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .toolbar {
                ToolbarItem(placement:.navigation) {
                    HStack(spacing:12) {
                        Text("Моё пространство").foregroundStyle(.secondary)
                        Text("/").foregroundStyle(.tertiary)
                        Text(model.page.title).fontWeight(.medium)
                    }.font(.system(size:11))
                }
                ToolbarItem(placement:.automatic) {
                    if launchConfiguration.isQADatabase {
                        Label("Тестовая база",systemImage:"testtube.2")
                            .font(.system(size:11,weight:.semibold)).foregroundStyle(.orange)
                            .help(model.databaseURL.path)
                    } else if launchConfiguration.errorMessage != nil {
                        Label("QA-запуск заблокирован",systemImage:"exclamationmark.shield")
                            .font(.system(size:11,weight:.semibold)).foregroundStyle(.orange)
                    } else {
                        Label("На этом Mac",systemImage:"lock").font(.system(size:11)).foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement:.primaryAction) {
                    Button { model.showSettings = true } label: { Image(systemName:"slider.horizontal.3") }
                        .accessibilityLabel("Открыть настройки")
                        .help("Настройки · ⌘,")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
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
    private var startupLoading:some View {
        VStack(spacing:14) {
            ProgressView().controlSize(.regular)
            Text("Открываю локальные данные…").font(.system(size:13,weight:.medium))
            Text("Проверяю базу и безопасную резервную копию.")
                .font(.system(size:11)).foregroundStyle(.secondary)
        }.padding(40)
            .accessibilityElement(children:.combine)
            .accessibilityLabel("Открываю локальные данные. Проверяю базу и безопасную резервную копию")
    }
    private var sidebar:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:11) {
                Image(systemName:"checkmark.square")
                    .font(.system(size:24,weight:.medium)).foregroundStyle(.white)
                    .frame(width:39,height:39)
                    .background(LinearGradient(colors:[.blue,PlannerTheme.blue],startPoint:.topLeading,endPoint:.bottomTrailing),
                                in:RoundedRectangle(cornerRadius:12,style:.continuous))
                    .shadow(color:.blue.opacity(0.15),radius:8,y:4)
                    .accessibilityHidden(true)
                VStack(alignment:.leading,spacing:4) {
                    Text("Планировщик").font(.system(size:14,weight:.semibold))
                    Text("Личное пространство").font(.system(size:11)).foregroundStyle(.secondary)
                }
            }.padding(.horizontal,20).padding(.top,22).padding(.bottom,26)
            Button {
                model.showTaskSearch()
            } label: {
                HStack { Image(systemName:"magnifyingglass"); Text("Найти задачу"); Spacer(); Text("⌘F").foregroundStyle(.tertiary) }
                    .font(.system(size:11)).foregroundStyle(.secondary).padding(10)
                    .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:9))
                    .overlay(RoundedRectangle(cornerRadius:9).strokeBorder(Color.primary.opacity(0.06)))
            }.buttonStyle(.plain).padding(.horizontal,17).padding(.bottom,22)
                .disabled(!model.dataReady)
            ScrollView {
                VStack(alignment:.leading,spacing:6) {
                    Text("Моё пространство").font(.system(size:11,weight:.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal,13).padding(.bottom,5)
                    ForEach(PlannerPage.allCases) { page in
                        Button {
                            if page == .tasks { model.showTasks() } else { model.page = page }
                        } label: {
                            HStack(spacing:10) {
                                IconTile(symbol:page.symbol,tint:page.tint,size:26)
                                Text(page.title).font(.system(size:12,weight:model.page == page ? .semibold : .regular))
                                Spacer()
                                if page == .tasks { Text("\(model.activeTasks.count)").font(.system(size:11)).foregroundStyle(.secondary) }
                            }.padding(.horizontal,10).padding(.vertical,9)
                                .background(model.page == page ? Color(nsColor:.controlBackgroundColor) : Color.clear,
                                            in:RoundedRectangle(cornerRadius:11,style:.continuous))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(model.page == page ? .isSelected : [])
                            .disabled(!model.dataReady)
                    }
                    Text("Проекты").font(.system(size:11,weight:.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal,13).padding(.top,25).padding(.bottom,6)
                    if model.activeProjects.isEmpty {
                        Text("Появятся вместе с задачами").font(.system(size:11)).foregroundStyle(.secondary)
                            .padding(.horizontal,13)
                    }
                    ForEach(model.activeProjects,id:\.self) { project in
                        Button {
                            model.projectFilter = project; model.taskStatus = "todo"; model.search = ""; model.page = .tasks
                        } label: {
                            HStack(spacing:12) {
                                Circle().fill(PlannerTheme.project(project)).frame(width:6,height:6)
                                Text(project).lineLimit(1)
                                Spacer()
                                Text("\(model.activeTasks.filter{$0.project == project}.count)").foregroundStyle(.tertiary)
                            }.font(.system(size:11)).foregroundStyle(.secondary).padding(.horizontal,13).padding(.vertical,9)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal,12)
            }
            Spacer(minLength:12)
            VStack(alignment:.leading,spacing:9) {
                if launchConfiguration.isQADatabase {
                    Label("Тестовая база",systemImage:"testtube.2")
                        .font(.system(size:11,weight:.semibold)).foregroundStyle(.orange)
                        .help(model.databaseURL.path)
                    Divider()
                }
                Label("На твоём Mac",systemImage:"desktopcomputer").font(.system(size:11,weight:.semibold))
                HStack(spacing:6) {
                    Circle().fill(model.health.ready ? Color.green : Color.orange).frame(width:5,height:5)
                    Text(model.checkingHealth ? "Проверяю Ollama…" : model.health.ready ? "Модель готова к работе" : "ИИ требует внимания")
                        .font(.system(size:11)).foregroundStyle(.secondary)
                }
                Button { Task { await model.checkHealth() } } label: {
                    Label("Проверить связь",systemImage:"arrow.triangle.2.circlepath").font(.system(size:11))
                }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(model.checkingHealth)
                    .accessibilityLabel(model.checkingHealth ? "Проверяю связь с Ollama" : "Проверить связь с Ollama")
            }.padding(13).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:12))
                .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(Color.primary.opacity(0.06)))
                .padding(.horizontal,17).padding(.bottom,16)
            Button { model.showSettings = true } label: {
                HStack(spacing:10) {
                    Text("А").font(.system(size:12,weight:.semibold)).foregroundStyle(.white).frame(width:32,height:32)
                        .background(LinearGradient(colors:[Color.gray,Color.blue.opacity(0.6)],startPoint:.topLeading,endPoint:.bottomTrailing),in:Circle())
                    VStack(alignment:.leading,spacing:3) {
                        Text("Андрей").font(.system(size:12,weight:.semibold))
                        Text("Настройки и данные").font(.system(size:11)).foregroundStyle(.secondary)
                    }
                    Spacer(); Image(systemName:"gearshape").foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal,20).padding(.bottom,20)
                .accessibilityLabel("Открыть настройки и данные")
        }
        .background((reduceTransparency || systemReduceTransparency) ? AnyShapeStyle(Color(nsColor:.windowBackgroundColor)) : AnyShapeStyle(.ultraThinMaterial))
    }
    private func launchFailure(_ error:String) -> some View {
        VStack(spacing:20) {
            EmptyState(symbol:"exclamationmark.shield",title:"QA-запуск заблокирован",text:error)
            Text("Приложение не пыталось открыть рабочую базу. Исправь аргумент запуска и открой его снова.")
                .font(.system(size:12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(40).frame(maxWidth:620)
    }
    private func startupFailure(_ error:String) -> some View {
        let canRecover = model.store != nil
        return VStack(spacing:20) {
            EmptyState(symbol:"externaldrive.badge.exclamationmark",
                       title:canRecover ? "Не удалось прочитать данные" : "Не удалось открыть данные",text:error)
            Text(canRecover
                 ? "База открыта в режиме восстановления. Можно сохранить исходную копию или экспортировать необработанные записи; приложение не заменяет файл пустой базой."
                 : "Исходная база не заменена пустой. Закрой старую версию и проверь доступ к папке данных.")
                .font(.system(size:12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                Button("Открыть папку данных") { model.revealData() }
                if canRecover {
                    Button("Экспорт JSON…") { model.exportData() }
                    Button("Копия базы…") { model.backupData() }
                }
                Button("Повторить") { model.openStore() }.buttonStyle(PlannerPrimaryStyle())
            }
        }.padding(40).frame(maxWidth:600)
    }
}
