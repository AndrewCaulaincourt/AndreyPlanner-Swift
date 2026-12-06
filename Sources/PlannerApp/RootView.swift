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
    @AppStorage(PlannerProfilePreferences.displayNameKey) private var profileDisplayName = ""
    @AppStorage(PlannerProfilePreferences.roleKey) private var profileRole = ""
    @AppStorage(PlannerProfilePreferences.workspaceNameKey) private var profileWorkspaceName = PlannerProfilePreferences.defaultWorkspaceName
    @AppStorage(PlannerProfilePreferences.onboardingVersionKey) private var onboardingVersion = 0
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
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
                } else if let error = model.startupError,!model.hasRecoveryProtectedDraft {
                    startupFailure(error,metrics:metrics)
                } else {
                    switch model.page {
                    case .today:TodayView().accessibilityIdentifier("planner.screen.today")
                    case .tasks:TasksView().accessibilityIdentifier("planner.screen.tasks")
                    case .projects:ProjectsView().accessibilityIdentifier("planner.screen.projects")
                    case .assistant:AssistantView().accessibilityIdentifier("planner.screen.assistant")
                    }
                    if let error = model.recoveryError,model.hasRecoveryProtectedDraft {
                        protectedDraftRecoveryNotice(error,metrics:metrics)
                    }
                }
                if let toast = model.toast {
                    Label(toast,systemImage:"checkmark.circle.fill")
                        .plannerFont(size:12,weight:.medium)
                        .padding(.horizontal,metrics.scaled(20)).padding(.vertical,metrics.scaled(13))
                        .background(
                            (reduceTransparency || systemReduceTransparency)
                                ? AnyShapeStyle(Color(nsColor:.windowBackgroundColor))
                                : AnyShapeStyle(.regularMaterial),
                            in:Capsule()
                        )
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                        .shadow(color:.black.opacity(0.1),radius:metrics.scaled(16),y:metrics.scaled(5))
                        .padding(.bottom,metrics.scaled(22)).allowsHitTesting(false)
                        .accessibilityElement(children:.combine)
                        .accessibilityLabel("Готово: \(toast)")
                        .accessibilitySortPriority(100)
                }
            }
            .toolbar {
                ToolbarItem(placement:.navigation) {
                    HStack(spacing:metrics.scaled(12)) {
                        Text(profile.workspaceName).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth:metrics.scaled(220),alignment:.leading)
                        ForEach(Array(model.projectBreadcrumbs.enumerated()),id:\.offset) { index,title in
                            Text("/").foregroundStyle(.tertiary)
                            Text(title).fontWeight(index == model.projectBreadcrumbs.count-1 ? .semibold : .regular)
                                .foregroundStyle(index == model.projectBreadcrumbs.count-1 ? Color.primary : Color.secondary)
                                .lineLimit(1)
                        }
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
                        .accessibilityIdentifier("planner.settings.open")
                        .help("Настройки · ⌘,")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .accessibilityIdentifier(model.dataReady ? "planner.app.ready" : "planner.app.loading")
        .plannerFont(size:13)
        .controlSize(metrics.controlSize)
        .tint(PlannerTheme.blue)
        .transaction { if reduceMotion || systemReduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .sheet(item:$model.editor) { item in TaskEditorView(item:item).environmentObject(model) }
        .sheet(isPresented:$model.showSettings) { SettingsView().environmentObject(model) }
        .sheet(isPresented:$model.showOnboarding) { PlannerOnboardingView().environmentObject(model) }
        .sheet(isPresented:$model.showGlobalSearch) {
            GlobalSearchSheet(
                index:model.makeGlobalSearchIndex(),
                onSelect:{ model.openGlobalSearchAction($0) },
                onDismiss:{ model.showGlobalSearch = false }
            )
            .environmentObject(model)
        }
        .alert(item:$model.alert) { alert in
            Alert(title:Text("Планировщик"),message:Text(alert.message),dismissButton:.default(Text("Понятно")))
        }
        .overlay {
            if !model.showSettings { DataRecoveryOverlay().environmentObject(model) }
        }
        .task {
            let isIsolatedUITest = launchConfiguration.isQADatabase
                && ProcessInfo.processInfo.environment["PLANNER_UI_TESTING"] == "1"
            if model.store != nil,model.startupError == nil,!isIsolatedUITest {
                await model.checkHealth()
            }
            synchronizeOnboardingPresentation()
        }
        .onChange(of:onboardingShouldPresent) { _ in synchronizeOnboardingPresentation() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            model.applicationDidBecomeActive()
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
                    Text(profile.workspaceName).plannerFont(size:11).foregroundStyle(.secondary).lineLimit(1)
                }
            }.padding(.horizontal,metrics.scaled(20)).padding(.top,metrics.scaled(22)).padding(.bottom,metrics.scaled(26))
            Button {
                model.presentGlobalSearch()
            } label: {
                HStack(spacing:metrics.scaled(8)) { Image(systemName:"magnifyingglass"); Text("Поиск по всему"); Spacer(); Text("⌘F").foregroundStyle(.tertiary) }
                    .plannerFont(size:11).foregroundStyle(.secondary).padding(metrics.scaled(10))
                    .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:metrics.scaled(9)))
                    .overlay(RoundedRectangle(cornerRadius:metrics.scaled(9)).strokeBorder(Color.primary.opacity(0.06)))
            }.buttonStyle(.plain).padding(.horizontal,metrics.scaled(17)).padding(.bottom,metrics.scaled(22))
                .accessibilityIdentifier("planner.globalSearch.open")
                .disabled(!model.dataReady || model.showGlobalSearch)
            ScrollView {
                VStack(alignment:.leading,spacing:metrics.scaled(6)) {
                    Text("Навигация").plannerFont(size:11,weight:.semibold).foregroundStyle(.secondary)
                        .padding(.horizontal,metrics.scaled(13)).padding(.bottom,metrics.scaled(5))
                        .accessibilityAddTraits(.isHeader)
                    ForEach(PlannerPage.allCases) { page in
                        Button {
                            if page == .tasks { model.showTasks() }
                            else if page == .projects { model.showProjects() }
                            else { model.page = page }
                        } label: {
                            HStack(spacing:metrics.scaled(10)) {
                                IconTile(symbol:page.symbol,tint:page.tint,size:26)
                                Text(page.title).plannerFont(size:12,weight:model.page == page ? .semibold : .regular)
                                Spacer()
                                if model.page == page && differentiateWithoutColor {
                                    Image(systemName:"checkmark")
                                        .plannerFont(size:9,weight:.bold)
                                        .accessibilityHidden(true)
                                }
                                if page == .tasks {
                                    Text("\(model.activeTasks.count)").plannerFont(size:11).foregroundStyle(.secondary)
                                } else if page == .projects {
                                    Text("\(model.projectSummaries.count)").plannerFont(size:11).foregroundStyle(.secondary)
                                }
                            }.padding(.horizontal,metrics.scaled(10)).padding(.vertical,metrics.scaled(9))
                                .background(model.page == page ? Color(nsColor:.controlBackgroundColor) : Color.clear,
                                            in:RoundedRectangle(cornerRadius:metrics.scaled(11),style:.continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(page.title)
                        .accessibilityIdentifier("planner.navigation.\(page.rawValue)")
                        .accessibilityValue(model.page == page ? "Выбрано" : "Не выбрано")
                        .accessibilityAddTraits(model.page == page ? .isSelected : [])
                            .disabled(!model.dataReady)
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
                    PlannerProfileAvatar(profile:profile,size:32)
                    VStack(alignment:.leading,spacing:metrics.scaled(3)) {
                        Text(profile.visibleName).plannerFont(size:12,weight:.semibold).lineLimit(1)
                        Text(profile.visibleRole).plannerFont(size:11).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(); Image(systemName:"gearshape").plannerFont(size:12).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal,metrics.scaled(20)).padding(.bottom,metrics.scaled(20))
                .accessibilityLabel("Профиль: \(profile.visibleName), \(profile.visibleRole). Открыть настройки")
        }
        .background((reduceTransparency || systemReduceTransparency) ? AnyShapeStyle(Color(nsColor:.windowBackgroundColor)) : AnyShapeStyle(.ultraThinMaterial))
    }
    private var profile:PlannerUserProfile {
        PlannerUserProfile(
            displayName:profileDisplayName,
            role:profileRole,
            workspaceName:profileWorkspaceName
        )
    }
    private var onboardingShouldPresent:Bool {
        let hasBlockingPresentation = onboardingHasCriticalBlocker
        if model.showOnboarding {
            return PlannerOnboardingPolicy.shouldRemainPresented(
                completedVersion:onboardingVersion,
                isStandardLaunch:launchConfiguration.isStandardLaunch,
                hasCriticalBlocker:hasBlockingPresentation
            )
        }
        return PlannerOnboardingPolicy.shouldPresent(
            completedVersion:onboardingVersion,
            isStandardLaunch:launchConfiguration.isStandardLaunch,
            dataReady:model.dataReady,
            hasBlockingPresentation:hasBlockingPresentation
        )
    }
    private var onboardingHasCriticalBlocker:Bool {
        let recoveryBlocks:Bool
        switch model.recoveryActivity {
        case .inspecting,.applying:recoveryBlocks = true
        case .idle,.automaticBackup:recoveryBlocks = false
        }
        return model.showSettings || model.showGlobalSearch || model.editor != nil ||
            model.alert != nil || model.pendingExternalProjectArchiveOpenCount > 0 ||
            recoveryBlocks || model.recoveryPreview != nil || model.recoveryReport != nil ||
            model.recoveryError != nil || model.startupError != nil ||
            model.projectArchiveActivity.isBusy || model.projectArchivePreview != nil ||
            model.projectArchiveReport != nil
    }
    private func synchronizeOnboardingPresentation() {
        if onboardingShouldPresent {
            model.showOnboarding = true
        } else if model.showOnboarding {
            model.showOnboarding = false
        }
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
        let isRuntimeRecovery = model.recoveryError != nil
        return VStack(spacing:metrics.scaled(20)) {
            EmptyState(symbol:"externaldrive.badge.exclamationmark",
                       title:isRuntimeRecovery ? "Работа с данными остановлена" :
                        (canRecover ? "Не удалось прочитать данные" : "Не удалось открыть данные"),text:error)
            Text(isRuntimeRecovery
                 ? "Последний проверенный снимок сохранён в памяти, но изменения заблокированы до полного повторного открытия базы."
                 : canRecover
                    ? "База открыта в режиме восстановления. Можно сохранить исходную копию или экспортировать необработанные записи; приложение не заменяет файл пустой базой."
                    : "Исходная база не заменена пустой. Закрой старую версию и проверь доступ к папке данных.")
                .plannerFont(size:12).foregroundStyle(.secondary).multilineTextAlignment(.center)
            ViewThatFits(in:.horizontal) {
                HStack(spacing:metrics.scaled(8)) { recoveryActions(canRecover:canRecover) }
                VStack(spacing:metrics.scaled(8)) { recoveryActions(canRecover:canRecover) }
            }
        }.padding(metrics.scaled(40)).frame(maxWidth:metrics.scaled(680))
    }
    @ViewBuilder private func recoveryActions(canRecover:Bool) -> some View {
        Button("Открыть папку данных") { model.revealData() }
        if canRecover {
            Menu("Сохранить повреждённые данные") {
                Button("Экспорт JSON…") { model.exportData() }
                Button("Копия базы…") { model.backupData() }
            }
        }
        Button("Восстановить из копии…") { model.chooseSQLiteRestore() }
            .buttonStyle(PlannerPrimaryStyle())
            .disabled(model.isOpeningStore || model.recoveryActivity.isBusy || model.hasRecoveryProtectedDraft)
        Button("Повторить открытие") { model.openStore() }
            .disabled(model.hasRecoveryProtectedDraft || model.recoveryActivity.isBusy)
    }
    private func protectedDraftRecoveryNotice(_ error:String,metrics:PlannerLayoutMetrics) -> some View {
        HStack(alignment:.top,spacing:metrics.scaled(12)) {
            Image(systemName:"externaldrive.badge.exclamationmark")
                .plannerFont(size:18,weight:.medium).foregroundStyle(.orange)
                .frame(width:metrics.scaled(28),height:metrics.scaled(28))
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:metrics.scaled(4)) {
                Text("Данные доступны только для чтения")
                    .plannerFont(size:12,weight:.semibold)
                Text("Несохранённый ввод оставлен на экране. Скопируй его или закрой редактор — затем появится безопасное повторное открытие базы.")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(metrics.scaled(2))
                Text(error)
                    .plannerFont(size:9).foregroundStyle(.orange).lineLimit(2).textSelection(.enabled)
            }
        }
        .padding(.horizontal,metrics.scaled(17)).padding(.vertical,metrics.scaled(13))
        .frame(maxWidth:metrics.scaled(680),alignment:.leading)
        .background(
            (reduceTransparency || systemReduceTransparency)
                ? AnyShapeStyle(Color(nsColor:.windowBackgroundColor))
                : AnyShapeStyle(.regularMaterial),
            in:RoundedRectangle(cornerRadius:metrics.scaled(13),style:.continuous)
        )
        .overlay(RoundedRectangle(cornerRadius:metrics.scaled(13),style:.continuous)
            .strokeBorder(Color.orange.opacity(0.22)))
        .shadow(color:.black.opacity(0.1),radius:metrics.scaled(16),y:metrics.scaled(5))
        .padding(.horizontal,metrics.scaled(20)).padding(.bottom,metrics.scaled(22))
        .accessibilityElement(children:.combine)
    }
}
