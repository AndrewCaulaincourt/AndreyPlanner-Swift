import SwiftUI
import Foundation
#if canImport(PlannerCore)
import PlannerCore
#endif

enum PlannerProfilePreferences {
    static let displayNameKey = "profile.displayName"
    static let roleKey = "profile.role"
    static let workspaceNameKey = "profile.workspaceName"
    static let onboardingVersionKey = "onboarding.version"
    static let onboardingPendingFirstRunKey = "onboarding.pendingFirstRun"
    static let onboardingStepKey = "onboarding.step"
    static let onboardingStartPageKey = "onboarding.startPage"
    static let currentOnboardingVersion = 1
    static let defaultWorkspaceName = "Рабочее пространство"

    static func onboardingStartPage(from rawValue:String) -> PlannerPage {
        PlannerPage(rawValue:rawValue) ?? .projects
    }
}

enum PlannerOnboardingPolicy {
    static func shouldPresent(
        completedVersion:Int,
        isStandardLaunch:Bool,
        dataReady:Bool,
        hasBlockingPresentation:Bool
    ) -> Bool {
        isStandardLaunch && dataReady && !hasBlockingPresentation &&
            completedVersion < PlannerProfilePreferences.currentOnboardingVersion
    }

    static func prepareForLaunch(
        defaults:UserDefaults,
        databaseExistedBeforeLaunch:Bool,
        isStandardLaunch:Bool
    ) {
        guard isStandardLaunch,
              defaults.object(forKey:PlannerProfilePreferences.onboardingVersionKey) == nil else { return }
        if defaults.bool(forKey:PlannerProfilePreferences.onboardingPendingFirstRunKey) { return }
        if databaseExistedBeforeLaunch {
            defaults.set(
                PlannerProfilePreferences.currentOnboardingVersion,
                forKey:PlannerProfilePreferences.onboardingVersionKey
            )
        } else {
            defaults.set(true,forKey:PlannerProfilePreferences.onboardingPendingFirstRunKey)
        }
    }

    static func shouldRemainPresented(
        completedVersion:Int,
        isStandardLaunch:Bool,
        hasCriticalBlocker:Bool
    ) -> Bool {
        isStandardLaunch && !hasCriticalBlocker &&
            completedVersion < PlannerProfilePreferences.currentOnboardingVersion
    }
}

struct PlannerUserProfile:Equatable,Sendable {
    static let displayNameLimit = 60
    static let roleLimit = 80
    static let workspaceNameLimit = 80

    let displayName:String
    let role:String
    let workspaceName:String

    init(displayName:String,role:String,workspaceName:String) {
        self.displayName = Self.normalized(displayName,limit:Self.displayNameLimit)
        self.role = Self.normalized(role,limit:Self.roleLimit)
        let normalizedWorkspace = Self.normalized(workspaceName,limit:Self.workspaceNameLimit)
        self.workspaceName = normalizedWorkspace.isEmpty
            ? PlannerProfilePreferences.defaultWorkspaceName : normalizedWorkspace
    }

    var visibleName:String { displayName.isEmpty ? "Профиль" : displayName }
    var visibleRole:String { role.isEmpty ? "Настройки и данные" : role }
    var todayTitle:String { displayName.isEmpty ? "План на сегодня" : "Сегодня, \(displayName)." }
    var initials:String {
        let parts = displayName.split(whereSeparator:\.isWhitespace)
        let letters = parts.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "П" : letters
    }

    static func limitedInput(_ value:String,limit:Int) -> String {
        String(value.prefix(limit))
    }

    private static func normalized(_ value:String,limit:Int) -> String {
        var sanitized = ""
        for scalar in value.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                sanitized.append(" ")
            } else if !CharacterSet.controlCharacters.contains(scalar) {
                sanitized.unicodeScalars.append(scalar)
            }
        }
        let collapsed = sanitized
            .components(separatedBy:.whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator:" ")
        return String(collapsed.prefix(limit))
    }
}

struct PlannerProfileAvatar:View {
    @Environment(\.plannerLayout) private var layout
    let profile:PlannerUserProfile
    var size:CGFloat = 42

    var body:some View {
        let scaledSize = layout.scaled(size)
        Text(profile.initials)
            .font(.system(size:scaledSize*0.34,weight:.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.white)
            .frame(width:scaledSize,height:scaledSize)
            .background(
                LinearGradient(
                    colors:[PlannerTheme.blue,Color.indigo.opacity(0.82)],
                    startPoint:.topLeading,endPoint:.bottomTrailing
                ),
                in:Circle()
            )
            .accessibilityHidden(true)
    }
}

struct PlannerProfileEditorFields:View {
    private enum FocusedField:Hashable { case displayName }
    @Environment(\.plannerLayout) private var layout
    @Binding var displayName:String
    @Binding var role:String
    @Binding var workspaceName:String
    var autofocusName = false
    @FocusState private var focusedField:FocusedField?

    var body:some View {
        VStack(alignment:.leading,spacing:layout.scaled(13)) {
            FieldCaption("Как к тебе обращаться") {
                TextField("Например, Мария",text:limited($displayName,limit:PlannerUserProfile.displayNameLimit))
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField,equals:.displayName)
                    .accessibilityLabel("Как к тебе обращаться")
                    .accessibilityHint("Имя используется только в приветствии и карточке профиля")
            }
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(12)) { secondaryFields }
                VStack(alignment:.leading,spacing:layout.scaled(13)) { secondaryFields }
            }
        }
        .plannerFont(size:12)
        .controlSize(layout.controlSize)
        .onAppear {
            if autofocusName { focusedField = .displayName }
        }
    }

    @ViewBuilder private var secondaryFields:some View {
        FieldCaption("Роль — необязательно") {
            TextField("Например, руководитель проекта",text:limited($role,limit:PlannerUserProfile.roleLimit))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Роль, необязательно")
        }
        FieldCaption("Название пространства") {
            TextField(PlannerProfilePreferences.defaultWorkspaceName,
                      text:limited($workspaceName,limit:PlannerUserProfile.workspaceNameLimit))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Название пространства")
        }
    }

    private func limited(_ binding:Binding<String>,limit:Int) -> Binding<String> {
        Binding(
            get:{ binding.wrappedValue },
            set:{ binding.wrappedValue = PlannerUserProfile.limitedInput($0,limit:limit) }
        )
    }
}

@MainActor struct SettingsView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("reduceTransparency") private var reduceTransparency = false
    @AppStorage("reduceMotion") private var reduceMotion = false
    @AppStorage(PlannerProfilePreferences.displayNameKey) private var profileDisplayName = ""
    @AppStorage(PlannerProfilePreferences.roleKey) private var profileRole = ""
    @AppStorage(PlannerProfilePreferences.workspaceNameKey) private var profileWorkspaceName = PlannerProfilePreferences.defaultWorkspaceName
    @AppStorage(PlannerProfilePreferences.onboardingVersionKey) private var onboardingVersion = 0
    @AppStorage(PlannerProfilePreferences.onboardingStepKey) private var onboardingStep = 0
    @AppStorage(PlannerProfilePreferences.onboardingStartPageKey) private var onboardingStartPage = PlannerPage.projects.rawValue
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:layout.scaled(6)) {
                    Text("Настройки").plannerFont(size:23,weight:.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Text("Планировщик · Native 0.6.0").plannerFont(size:11).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { closeSettings() }.keyboardShortcut(.cancelAction)
                    .controlSize(layout.controlSize)
                    .disabled(model.recoveryActivity.isBusy || model.recoveryPreview != nil)
            }.padding(layout.scaled(24))
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(20)) {
                    profileCard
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
            .accessibilityIdentifier("planner.settings.sheet")
            .overlay { DataRecoveryOverlay().environmentObject(model) }
            .interactiveDismissDisabled(
                model.recoveryActivity.isBusy || model.recoveryPreview != nil ||
                    model.projectArchiveActivity.isBusy || model.projectArchivePreview != nil
            )
    }
    private var profileCard:some View {
        PlannerCard {
            VStack(alignment:.leading,spacing:layout.scaled(15)) {
                HStack(alignment:.center,spacing:layout.scaled(12)) {
                    PlannerProfileAvatar(profile:profile,size:44)
                    VStack(alignment:.leading,spacing:layout.scaled(4)) {
                        Label("Локальный профиль",systemImage:"person.crop.circle")
                            .plannerFont(size:14,weight:.semibold)
                            .accessibilityAddTraits(.isHeader)
                        Text("Используется в приветствии и навигации. Не отправляется в облако и не входит в экспорт проектов.")
                            .plannerFont(size:10).foregroundStyle(.secondary)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
                PlannerProfileEditorFields(
                    displayName:$profileDisplayName,
                    role:$profileRole,
                    workspaceName:$profileWorkspaceName
                )
                Divider()
                VStack(alignment:.leading,spacing:layout.scaled(9)) {
                    Label("Локальные права",systemImage:"person.badge.key.fill")
                        .plannerFont(size:12,weight:.semibold)
                    LocalAuthorizationPrincipalPicker().environmentObject(model)
                    Text("Этот выбор определяет права и автора локальных изменений в текущей базе. Профиль выше остаётся оформлением интерфейса и не используется как учётная запись.")
                        .plannerFont(size:9).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                Divider()
                HStack(spacing:layout.scaled(10)) {
                    Label("Язык интерфейса: русский",systemImage:"character.bubble")
                        .plannerFont(size:11).foregroundStyle(.secondary)
                    Spacer(minLength:layout.scaled(8))
                    Button("Повторить знакомство") { restartOnboarding() }
                        .buttonStyle(PlannerSecondaryStyle())
                }
            }
        }
    }
    private var profile:PlannerUserProfile {
        PlannerUserProfile(
            displayName:profileDisplayName,
            role:profileRole,
            workspaceName:profileWorkspaceName
        )
    }
    private func normalizeProfile() {
        let normalized = profile
        profileDisplayName = normalized.displayName
        profileRole = normalized.role
        profileWorkspaceName = normalized.workspaceName
    }
    private func closeSettings() {
        normalizeProfile()
        dismiss()
    }
    private func restartOnboarding() {
        normalizeProfile()
        onboardingStep = 0
        onboardingStartPage = PlannerPage.projects.rawValue
        onboardingVersion = 0
        dismiss()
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
                        .disabled(
                            model.isOpeningStore || model.recoveryActivity.isBusy ||
                                !model.can(.manageWorkspaceData)
                        )
                        .help(
                            model.authorizationReason(for:.manageWorkspaceData) ??
                                "Восстановить всю локальную базу"
                        )
                        .accessibilityHint(
                            model.authorizationReason(for:.manageWorkspaceData) ??
                                "Заменяет текущую базу после проверки и подтверждения"
                        )
                }
                Divider()
                recoveryRow(
                    symbol:"doc.text.fill",tint:.purple,title:"Безопасный JSON",
                    text:"Подходит для переноса записей. Локальные пути, закладки и сами файлы материалов в JSON не входят."
                ) {
                    Button("Экспорт JSON…") { model.exportData() }
                        .disabled(model.store == nil || model.isOpeningStore || model.recoveryActivity.blocksDataAccess)
                    Button("Импорт JSON…") { model.chooseJSONImport() }
                        .disabled(
                            model.isOpeningStore || model.recoveryActivity.isBusy ||
                                !model.can(.manageWorkspaceData)
                        )
                        .help(
                            model.authorizationReason(for:.manageWorkspaceData) ??
                                "Импортировать JSON с заменой локальных данных"
                        )
                        .accessibilityHint(
                            model.authorizationReason(for:.manageWorkspaceData) ??
                                "Заменяет текущие записи после проверки и подтверждения"
                        )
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
                                    model.projectArchiveActivity.isBusy || !model.can(.createProject)
                            )
                            .help(
                                model.authorizationReason(for:.createProject) ??
                                    "Импортировать проект как новый"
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

@MainActor struct PlannerOnboardingView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @AppStorage(PlannerProfilePreferences.displayNameKey) private var storedDisplayName = ""
    @AppStorage(PlannerProfilePreferences.roleKey) private var storedRole = ""
    @AppStorage(PlannerProfilePreferences.workspaceNameKey) private var storedWorkspaceName = PlannerProfilePreferences.defaultWorkspaceName
    @AppStorage(PlannerProfilePreferences.onboardingVersionKey) private var onboardingVersion = 0
    @AppStorage(PlannerProfilePreferences.onboardingPendingFirstRunKey) private var onboardingPendingFirstRun = false
    @AppStorage(PlannerProfilePreferences.onboardingStepKey) private var step = 0
    @AppStorage(PlannerProfilePreferences.onboardingStartPageKey) private var startPageRawValue = PlannerPage.projects.rawValue
    @AccessibilityFocusState private var accessibilityStep:Int?

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            onboardingHeader
            Divider()
            ScrollView {
                Group {
                    switch step {
                    case 0:welcomeStep
                    case 1:profileStep
                    default:readyStep
                    }
                }
                .padding(layout.scaled(26))
                .frame(maxWidth:.infinity,alignment:.leading)
            }
            Divider()
            onboardingFooter
        }
        .frame(width:layout.scaled(760),height:layout.scaled(650))
        .background(WorkspaceBackground())
        .interactiveDismissDisabled(true)
        .onAppear {
            step = min(max(step,0),2)
            startPageRawValue = selectedStartPage.rawValue
            accessibilityStep = step
        }
        .onChange(of:step) { value in accessibilityStep = value }
        .accessibilityElement(children:.contain)
    }

    private var onboardingHeader:some View {
        HStack(spacing:layout.scaled(13)) {
            IconTile(symbol:"checkmark.square",tint:PlannerTheme.blue,size:42)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("Знакомство с Планировщиком")
                    .plannerFont(size:17,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("Шаг \(step+1) из 3")
                    .plannerFont(size:10).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing:layout.scaled(6)) {
                ForEach(0..<3,id:\.self) { index in
                    Capsule()
                        .fill(index <= step ? PlannerTheme.blue : Color.secondary.opacity(0.18))
                        .frame(width:layout.scaled(index == step ? 30 : 12),height:layout.scaled(6))
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal,layout.scaled(24)).padding(.vertical,layout.scaled(19))
    }

    private var welcomeStep:some View {
        VStack(alignment:.leading,spacing:layout.scaled(22)) {
            PlannerPageHeader(
                kicker:"Добро пожаловать",
                title:"Проекты без лишнего шума",
                subtitle:"Задачи, этапы, сроки, заметки и материалы собраны в одном локальном рабочем пространстве."
            ) { EmptyView() }
            LazyVGrid(
                columns:Array(repeating:GridItem(.flexible(),spacing:layout.scaled(12)),count:3),
                spacing:layout.scaled(12)
            ) {
                onboardingFeature(
                    symbol:"folder.badge.gearshape",tint:.blue,title:"Управление проектами",
                    text:"Структурируй работу по этапам, зависимостям и проверяемым результатам."
                )
                onboardingFeature(
                    symbol:"calendar.badge.clock",tint:.purple,title:"Планирование",
                    text:"Собирай реалистичный день из оценок, сроков и доступного времени."
                )
                onboardingFeature(
                    symbol:"lock.shield",tint:.green,title:"Локальные данные",
                    text:"Рабочая база и профиль остаются на этом Mac. Резервные копии контролируешь ты."
                )
            }
            Label("Интерфейс текущей версии полностью русскоязычный.",systemImage:"character.bubble")
                .plannerFont(size:11).foregroundStyle(.secondary)
        }
        .accessibilityFocused($accessibilityStep,equals:0)
    }

    private var profileStep:some View {
        VStack(alignment:.leading,spacing:layout.scaled(20)) {
            PlannerPageHeader(
                kicker:"Локальный профиль",
                title:"Настрой пространство под себя",
                subtitle:"Имя, роль и название пространства можно изменить позже в настройках. Все поля, кроме названия пространства, необязательны."
            ) { EmptyView() }
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(16)) {
                    HStack(spacing:layout.scaled(12)) {
                        PlannerProfileAvatar(profile:draftProfile,size:48)
                        VStack(alignment:.leading,spacing:layout.scaled(4)) {
                            Text(draftProfile.visibleName).plannerFont(size:14,weight:.semibold)
                            Text(draftProfile.visibleRole).plannerFont(size:11).foregroundStyle(.secondary)
                        }
                    }
                    PlannerProfileEditorFields(
                        displayName:$storedDisplayName,
                        role:$storedRole,
                        workspaceName:$storedWorkspaceName,
                        autofocusName:true
                    )
                }
            }
            Label("Профиль не синхронизируется и не добавляется в экспортированные проекты.",systemImage:"lock")
                .plannerFont(size:11).foregroundStyle(.secondary)
        }
        .accessibilityFocused($accessibilityStep,equals:1)
    }

    private var readyStep:some View {
        VStack(alignment:.leading,spacing:layout.scaled(20)) {
            PlannerPageHeader(
                kicker:"Всё готово",
                title:"С чего начнём?",
                subtitle:"Выбери первый раздел. Это не ограничение — вся навигация останется доступной в боковой панели."
            ) { EmptyView() }
            PlannerCard {
                VStack(alignment:.leading,spacing:layout.scaled(15)) {
                    Label("Открыть после завершения",systemImage:"arrow.turn.down.right")
                        .plannerFont(size:14,weight:.semibold)
                    Picker("Первый раздел",selection:startPageSelection) {
                        Text(PlannerPage.today.title).tag(PlannerPage.today)
                        Text(PlannerPage.tasks.title).tag(PlannerPage.tasks)
                        Text(PlannerPage.projects.title).tag(PlannerPage.projects)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Divider()
                    HStack(spacing:layout.scaled(12)) {
                        PlannerProfileAvatar(profile:draftProfile,size:42)
                        VStack(alignment:.leading,spacing:layout.scaled(4)) {
                            Text(draftProfile.workspaceName).plannerFont(size:13,weight:.semibold)
                            Text(profileSummary).plannerFont(size:11).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Label("Совет: сначала создай проект и его этапы, затем добавляй задачи и зависимости.",
                  systemImage:"lightbulb")
                .plannerFont(size:11).foregroundStyle(.secondary)
        }
        .accessibilityFocused($accessibilityStep,equals:2)
    }

    private var onboardingFooter:some View {
        HStack(spacing:layout.scaled(10)) {
            if step == 0 {
                onboardingButton("Пропустить",primary:false,action:skip)
            } else {
                onboardingButton("Назад",primary:false) { step -= 1 }
            }
            Spacer()
            onboardingButton(step == 2 ? "Начать работу" : "Продолжить",primary:true) {
                if step == 2 { complete() } else { step += 1 }
            }
        }
        .padding(.horizontal,layout.scaled(24)).padding(.vertical,layout.scaled(17))
    }

    private func onboardingFeature(symbol:String,tint:Color,title:String,text:String) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(11)) {
            IconTile(symbol:symbol,tint:tint,size:38)
            Text(title).plannerFont(size:12,weight:.semibold)
            Text(text).plannerFont(size:10).foregroundStyle(.secondary)
                .lineSpacing(layout.scaled(2)).fixedSize(horizontal:false,vertical:true)
        }
        .padding(layout.scaled(16)).frame(maxWidth:.infinity,minHeight:layout.scaled(150),alignment:.topLeading)
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(14),style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(14),style:.continuous)
            .strokeBorder(Color.primary.opacity(0.07)))
    }

    @ViewBuilder private func onboardingButton(_ title:String,primary:Bool,action:@escaping ()->Void) -> some View {
        if primary {
            Button(action:action) {
                Text(title).frame(width:layout.scaled(135))
            }
            .buttonStyle(PlannerPrimaryStyle())
            .keyboardShortcut(.defaultAction)
        } else {
            Button(action:action) {
                Text(title).frame(width:layout.scaled(135))
            }
            .buttonStyle(PlannerSecondaryStyle())
            .keyboardShortcut(.cancelAction)
        }
    }

    private var draftProfile:PlannerUserProfile {
        PlannerUserProfile(
            displayName:storedDisplayName,
            role:storedRole,
            workspaceName:storedWorkspaceName
        )
    }
    private var profileSummary:String {
        let parts = [draftProfile.displayName,draftProfile.role].filter { !$0.isEmpty }
        return parts.isEmpty ? "Профиль можно заполнить позже" : parts.joined(separator:" · ")
    }
    private var selectedStartPage:PlannerPage {
        PlannerProfilePreferences.onboardingStartPage(from:startPageRawValue)
    }
    private var startPageSelection:Binding<PlannerPage> {
        Binding(
            get:{ selectedStartPage },
            set:{ startPageRawValue = $0.rawValue }
        )
    }
    private func persistProfile() {
        let normalized = draftProfile
        storedDisplayName = normalized.displayName
        storedRole = normalized.role
        storedWorkspaceName = normalized.workspaceName
    }
    private func skip() {
        persistProfile()
        onboardingVersion = PlannerProfilePreferences.currentOnboardingVersion
        onboardingPendingFirstRun = false
        step = 0
        startPageRawValue = PlannerPage.projects.rawValue
        model.showOnboarding = false
    }
    private func complete() {
        persistProfile()
        let destination = selectedStartPage
        onboardingVersion = PlannerProfilePreferences.currentOnboardingVersion
        onboardingPendingFirstRun = false
        step = 0
        startPageRawValue = PlannerPage.projects.rawValue
        model.showOnboarding = false
        switch destination {
        case .today:model.page = .today
        case .tasks:model.showTasks()
        case .projects:model.showProjects()
        case .assistant:model.page = .assistant
        }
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
            if !preview.teamMembers.isEmpty {
                projectArchiveTeamResolution(preview)
            }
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
        .frame(width:layout.scaled(preview.teamMembers.isEmpty ? 570 : 650))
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

    private func projectArchiveTeamResolution(_ preview:AppProjectArchivePreview) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(10)) {
            HStack(spacing:layout.scaled(8)) {
                Label("Команда проекта",systemImage:"person.2.fill")
                    .plannerFont(size:11,weight:.semibold)
                Spacer()
                Text("Участников: \(preview.teamMembers.count)")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
            }
            if model.projectArchiveTeamWorkspaces.isEmpty {
                Label(
                    "Нет доступного рабочего пространства. Восстанови его перед импортом проекта.",
                    systemImage:"exclamationmark.triangle.fill"
                )
                .plannerFont(size:10).foregroundStyle(.orange)
                .fixedSize(horizontal:false,vertical:true)
            } else {
                HStack(spacing:layout.scaled(12)) {
                    Text("Рабочее пространство")
                        .plannerFont(size:10,weight:.medium).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Рабочее пространство",selection:projectArchiveWorkspaceSelection) {
                        ForEach(model.projectArchiveTeamWorkspaces) { workspace in
                            Text(workspace.name).tag(Optional(workspace.id))
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).controlSize(layout.controlSize)
                    .frame(width:layout.scaled(250),alignment:.trailing)
                }
                Divider()
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(preview.teamMembers) { member in
                            projectArchiveTeamMemberRow(member)
                            if member.id != preview.teamMembers.last?.id { Divider() }
                        }
                    }
                }
                .frame(maxHeight:layout.scaled(190))
            }
            Label(
                "Для каждого человека выбери создание новой карточки или конкретного участника по UUID. Совпадение имён никогда не объединяет людей автоматически.",
                systemImage:"person.badge.key.fill"
            )
            .plannerFont(size:9).foregroundStyle(.secondary)
            .fixedSize(horizontal:false,vertical:true)
        }
        .padding(layout.scaled(12))
        .background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:layout.scaled(11)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(11))
            .strokeBorder(Color.primary.opacity(0.08)))
    }

    private var projectArchiveWorkspaceSelection:Binding<TeamEntityID?> {
        Binding(
            get:{ model.projectArchiveTeamWorkspaceID },
            set:{ workspaceID in
                if let workspaceID { model.selectProjectArchiveTeamWorkspace(workspaceID) }
            }
        )
    }

    private func projectArchiveTeamMemberRow(
        _ member:AppProjectArchiveTeamMemberPreview
    ) -> some View {
        HStack(spacing:layout.scaled(10)) {
            IconTile(
                symbol:"person.fill",tint:projectArchiveAccent(member.accent),size:34
            )
            VStack(alignment:.leading,spacing:layout.scaled(2)) {
                Text(member.displayName).plannerFont(size:10,weight:.semibold).lineLimit(1)
                Text("Роль в архиве: \(projectArchiveRoleTitle(member.sourceRole))")
                    .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength:layout.scaled(8))
            Picker(
                "Сопоставление для \(member.displayName)",
                selection:Binding(
                    get:{ model.projectArchiveTeamMemberChoice(for:member.ref) },
                    set:{ model.setProjectArchiveTeamMemberChoice($0,for:member.ref) }
                )
            ) {
                Text("Создать нового участника")
                    .tag(AppProjectArchiveTeamMemberChoice.createNew)
                ForEach(model.projectArchiveTeamDestinationMembers) { destination in
                    Text(projectArchiveDestinationMemberTitle(destination))
                        .tag(AppProjectArchiveTeamMemberChoice.existing(destination.id))
                }
            }
            .labelsHidden().pickerStyle(.menu).controlSize(layout.controlSize)
            .frame(width:layout.scaled(260),alignment:.trailing)
        }
        .padding(.vertical,layout.scaled(8))
        .accessibilityElement(children:.contain)
    }

    private func projectArchiveDestinationMemberTitle(_ member:TeamMember) -> String {
        let title = member.jobTitle.trimmingCharacters(in:.whitespacesAndNewlines)
        return title.isEmpty ? member.displayName : "\(member.displayName) · \(title)"
    }

    private func projectArchiveRoleTitle(_ role:ProjectMembershipRole) -> String {
        switch role {
        case .owner:return "Владелец"
        case .manager:return "Руководитель"
        case .member:return "Участник"
        case .viewer:return "Наблюдатель"
        }
    }

    private func projectArchiveAccent(_ accent:ProjectAccent) -> Color {
        switch accent {
        case .automatic:return PlannerTheme.blue
        case .blue:return .blue
        case .purple:return .purple
        case .teal:return .teal
        case .green:return .green
        case .orange:return .orange
        case .indigo:return .indigo
        case .red:return .red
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
