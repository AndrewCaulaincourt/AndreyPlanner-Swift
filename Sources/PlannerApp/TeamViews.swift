import SwiftUI
import AppKit
import Foundation
import UniformTypeIdentifiers
#if canImport(PlannerCore)
import PlannerCore
#endif

@ViewBuilder
private func authorizationNotice(_ reason:String?) -> some View {
    if let reason {
        Label(reason,systemImage:"lock.fill")
            .plannerFont(size:9,weight:.medium)
            .foregroundStyle(.orange)
            .padding(.horizontal,10).padding(.vertical,8)
            .frame(maxWidth:.infinity,alignment:.leading)
            .background(Color.orange.opacity(0.08),in:RoundedRectangle(cornerRadius:9))
            .fixedSize(horizontal:false,vertical:true)
            .accessibilityElement(children:.combine)
    }
}

// MARK: - Local authorization actor

/// Selects the local actor used for permission checks and audit events. This is
/// deliberately separate from the decorative profile: member UUIDs are stable,
/// while a profile name can be edited and is not a security identity.
@MainActor
struct LocalAuthorizationPrincipalPicker:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    @State private var isSwitching = false
    @State private var errorMessage:String?

    var body:some View {
        VStack(alignment:.leading,spacing:layout.scaled(6)) {
            Menu {
                principalButton(.localAdministrator,title:"Локальный администратор этого Mac")
                if !model.workspaceTeamMembers().isEmpty { Divider() }
                ForEach(model.workspaceTeamMembers()) { member in
                    principalButton(.member(member.id),title:member.displayName)
                }
            } label: {
                HStack(spacing:layout.scaled(8)) {
                    Image(systemName:principalSymbol)
                        .foregroundStyle(PlannerTheme.blue)
                        .accessibilityHidden(true)
                    Text(model.currentAuthorizationPrincipalTitle)
                        .plannerFont(size:10,weight:.medium).lineLimit(1)
                    Spacer(minLength:0)
                    if isSwitching {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName:"chevron.up.chevron.down")
                            .plannerFont(size:7,weight:.semibold).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal,layout.scaled(11))
                .frame(minWidth:layout.scaled(220),minHeight:layout.scaled(36))
                .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(Color.primary.opacity(0.09)))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .disabled(isSwitching || !model.canSwitchAuthorizationPrincipal)
            .help(
                model.canSwitchAuthorizationPrincipal
                    ? "Выбрать локального пользователя"
                    : "Закрой открытые редакторы и дождись завершения операций с данными"
            )
            .accessibilityLabel("Локальный пользователь для проверки прав")
            .accessibilityValue(model.currentAuthorizationPrincipalTitle)
            .accessibilityHint("Выбери администратора этого Mac или активного участника команды")
            .accessibilityIdentifier("planner.authorization.principal")
            if let errorMessage {
                Text(errorMessage).plannerFont(size:8,weight:.medium).foregroundStyle(.orange)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    @ViewBuilder private func principalButton(
        _ principal:ProjectAuthorizationPrincipal,title:String
    ) -> some View {
        Button {
            switchPrincipal(principal)
        } label: {
            if principal == model.currentAuthorizationPrincipal {
                Label(title,systemImage:"checkmark")
            } else {
                Text(title)
            }
        }
        .disabled(principal == model.currentAuthorizationPrincipal)
    }

    private var principalSymbol:String {
        switch model.currentAuthorizationPrincipal {
        case .localAdministrator:return "laptopcomputer.and.arrow.down"
        case .member:return "person.crop.circle"
        }
    }

    private func switchPrincipal(_ principal:ProjectAuthorizationPrincipal) {
        guard !isSwitching else { return }
        isSwitching = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSwitching = false }
            do { try await model.setCurrentAuthorizationPrincipal(principal) }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

// MARK: - Workspace team directory

@MainActor
struct WorkspaceTeamDirectorySheet:View {
    private enum DirectoryFilter:String,CaseIterable,Identifiable {
        case active
        case inactive

        var id:String { rawValue }
        var title:String { self == .active ? "Активные" : "Деактивированные" }
    }

    private struct EditorPresentation:Identifiable {
        let id = UUID()
        let member:TeamMember?
    }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout

    @State private var query = ""
    @State private var filter:DirectoryFilter = .active
    @State private var editorPresentation:EditorPresentation?
    @State private var transferSource:TeamMember?
    @State private var mergeSource:TeamMember?
    @State private var pendingDeactivation:TeamMember?
    @State private var isWorking = false
    @State private var errorMessage:String?
    @AccessibilityFocusState private var errorFocused:Bool
    @FocusState private var searchFocused:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            header
            Divider()
            controls
            Divider()
            content
        }
        .frame(
            width:min(layout.scaled(820),max(layout.scaled(660),layout.viewport.width-layout.scaled(80))),
            height:min(layout.scaled(740),max(layout.scaled(590),layout.viewport.height-layout.scaled(80)))
        )
        .background(WorkspaceBackground())
        .accessibilityIdentifier("planner.teamDirectory.sheet")
        .interactiveDismissDisabled(isWorking)
        .sheet(item:$editorPresentation) { presentation in
            TeamMemberEditorSheet(existing:presentation.member,projectIDForNewMember:nil)
                .environmentObject(model)
        }
        .sheet(item:$transferSource) { member in
            TeamMemberTransferSheet(source:member).environmentObject(model)
        }
        .sheet(item:$mergeSource) { member in
            TeamMemberMergeSheet(source:member).environmentObject(model)
        }
        .confirmationDialog(
            "Деактивировать участника?",
            isPresented:Binding(
                get:{ pendingDeactivation != nil },
                set:{ if !$0 { pendingDeactivation = nil } }
            ),
            titleVisibility:.visible
        ) {
            if let member = pendingDeactivation {
                if model.teamMemberImpact(member.id).activeAssignmentCount > 0 {
                    Button("Передать назначения…") {
                        pendingDeactivation = nil
                        transferSource = member
                    }
                } else {
                    Button("Деактивировать",role:.destructive) {
                        pendingDeactivation = nil
                        setActive(member,false)
                    }
                }
            }
            Button("Отмена",role:.cancel) { pendingDeactivation = nil }
        } message: {
            if let member = pendingDeactivation {
                let count = model.teamMemberImpact(member.id).activeAssignmentCount
                Text(count > 0
                     ? "У \(member.displayName) есть \(count) активных назначений. Сначала передай их другому участнику."
                     : "Участник исчезнет из активных списков, но его карточка и история сохранятся локально.")
            }
        }
    }

    private var header:some View {
        HStack(alignment:.center,spacing:layout.scaled(14)) {
            IconTile(symbol:"person.3.fill",tint:PlannerTheme.blue,size:42)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("Участники рабочего пространства")
                    .plannerFont(size:20,weight:.semibold).accessibilityAddTraits(.isHeader)
                Text(primaryWorkspace?.name ?? "Локальная команда")
                    .plannerFont(size:11,weight:.medium).foregroundStyle(.secondary)
                Text("Карточки и контакты хранятся только на этом Mac")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            }
            Spacer(minLength:layout.scaled(12))
            LocalAuthorizationPrincipalPicker().environmentObject(model)
            if isWorking { ProgressView().controlSize(.small).accessibilityLabel("Сохраняю участника") }
            Button("Готово") { dismiss() }
                .keyboardShortcut(.cancelAction).disabled(isWorking)
                .accessibilityIdentifier("planner.teamDirectory.close")
        }
        .padding(layout.scaled(22))
    }

    private var controls:some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(10)) {
                    searchField
                    filterPicker.frame(width:layout.scaled(260))
                    newMemberButton
                }
                VStack(alignment:.leading,spacing:layout.scaled(10)) {
                    searchField
                    HStack(spacing:layout.scaled(10)) { filterPicker; newMemberButton }
                }
            }
            HStack(spacing:layout.scaled(8)) {
                let activeCount = workspaceMembers.count(where:\.isActive)
                let inactiveCount = workspaceMembers.count-activeCount
                Label("\(activeCount) активных",systemImage:"person.2")
                Text("· \(inactiveCount) деактивированных")
                Spacer()
            }
            .plannerFont(size:10).foregroundStyle(.secondary)
            .accessibilityElement(children:.combine)
            .accessibilityIdentifier("planner.teamDirectory.summary")
            if !canManageWorkspace {
                authorizationNotice(workspaceDenialReason)
            }
            if let errorMessage {
                Label(errorMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                    .fixedSize(horizontal:false,vertical:true)
                    .accessibilityFocused($errorFocused)
                    .accessibilityIdentifier("planner.teamDirectory.error")
            }
        }
        .padding(.horizontal,layout.scaled(22)).padding(.vertical,layout.scaled(16))
    }

    private var searchField:some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Имя, должность или контакт",text:$query)
                .textFieldStyle(.plain).plannerFont(size:12).focused($searchFocused)
                .accessibilityLabel("Поиск в справочнике участников")
                .accessibilityIdentifier("planner.teamDirectory.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain).accessibilityLabel("Очистить поиск участников")
                .accessibilityIdentifier("planner.teamDirectory.clearSearch")
            }
        }
        .padding(.horizontal,layout.scaled(12)).frame(minHeight:layout.scaled(39))
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(Color.primary.opacity(0.08)))
        .frame(minWidth:layout.scaled(220),maxWidth:.infinity)
    }

    private var filterPicker:some View {
        Picker("Состояние участников",selection:$filter) {
            ForEach(DirectoryFilter.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("planner.teamDirectory.filter")
    }

    private var newMemberButton:some View {
        Button {
            editorPresentation = EditorPresentation(member:nil)
        } label: {
            Label("Новый участник",systemImage:"plus")
        }
        .buttonStyle(PlannerPrimaryStyle()).fixedSize().disabled(isWorking)
        .disabled(isWorking || !canManageWorkspace)
        .help(workspaceDenialReason ?? "Создать участника рабочего пространства")
        .accessibilityHint(workspaceDenialReason ?? "Создаёт локальную карточку участника")
        .accessibilityIdentifier("planner.teamDirectory.newMember")
    }

    @ViewBuilder private var content:some View {
        if displayedMembers.isEmpty {
            EmptyState(
                symbol:filter == .inactive ? "person.crop.circle.badge.checkmark" : "person.3",
                title:query.isEmpty
                    ? (filter == .active ? "В справочнике пока никого нет" : "Нет деактивированных участников")
                    : "Участники не найдены",
                text:query.isEmpty
                    ? (filter == .active
                       ? "Создай первую локальную карточку участника."
                       : "Деактивированные карточки появятся здесь и сохранят историю.")
                    : "Измени поисковый запрос или выбери другой раздел."
            )
        } else {
            ScrollView {
                LazyVStack(spacing:layout.scaled(10)) {
                    ForEach(displayedMembers) { member in
                        ProjectTeamMemberRow(
                            member:member,membership:nil,impact:model.teamMemberImpact(member.id),
                            projectOwnerID:nil,isWorking:isWorking,
                            canManageWorkspace:canManageWorkspace,
                            canManageMembership:false,canManageOwnership:false,
                            unavailableReason:workspaceDenialReason,
                            identifierPrefix:"planner.teamDirectory",
                            onEdit:{ editorPresentation = EditorPresentation(member:member) },
                            onAdd:nil,onRoleChange:{ _ in },onTransfer:{ transferSource = member },
                            onMerge:{ mergeSource = member },
                            onRemove:nil,onDeactivate:{ pendingDeactivation = member },
                            onRestore:{ setActive(member,true) }
                        )
                    }
                }
                .padding(layout.scaled(20))
            }
        }
    }

    private var primaryWorkspace:TeamWorkspace? {
        guard let id = model.primaryTeamWorkspaceID else { return nil }
        return model.teamDirectory.workspaces.first { $0.id == id }
    }
    private var canManageWorkspace:Bool { model.can(.manageWorkspaceMembers) }
    private var workspaceDenialReason:String? {
        model.authorizationReason(for:.manageWorkspaceMembers)
    }
    private var workspaceMembers:[TeamMember] {
        model.workspaceTeamMembers(includeInactive:true).filter {
            primaryWorkspace == nil || $0.workspaceID == primaryWorkspace?.id
        }
    }
    private var displayedMembers:[TeamMember] {
        let needle = canonicalTeamSearch(query)
        return workspaceMembers.filter { member in
            (filter == .active ? member.isActive : !member.isActive) &&
                (needle.isEmpty || [
                    member.displayName,member.jobTitle,member.email,member.phone,member.contactNote
                ].contains { canonicalTeamSearch($0).contains(needle) })
        }.sorted(by:teamMemberLessThan)
    }

    private func setActive(_ member:TeamMember,_ isActive:Bool) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            defer { isWorking = false }
            do { try await model.setTeamMemberActive(member,isActive:isActive) }
            catch {
                errorMessage = error.localizedDescription
                errorFocused = true
            }
        }
    }
}

// MARK: - Project team

@MainActor
struct ProjectTeamSheet:View {
    private enum DirectoryFilter:String,CaseIterable,Identifiable {
        case project
        case available
        case inactive

        var id:String { rawValue }
        var title:String {
            switch self {
            case .project:return "В проекте"
            case .available:return "Все активные"
            case .inactive:return "Деактивированы"
            }
        }
    }

    private struct EditorPresentation:Identifiable {
        let id = UUID()
        let member:TeamMember?
        let addToProject:Bool
    }

    private enum PendingAction:Identifiable {
        case deactivate(TeamMember)
        case remove(TeamMember)

        var id:String {
            switch self {
            case .deactivate(let member):return "deactivate:\(member.id.storageValue)"
            case .remove(let member):return "remove:\(member.id.storageValue)"
            }
        }
        var title:String {
            switch self {
            case .deactivate:return "Деактивировать участника?"
            case .remove:return "Удалить участника из проекта?"
            }
        }
        var confirmTitle:String {
            switch self {
            case .deactivate:return "Деактивировать"
            case .remove:return "Удалить из проекта"
            }
        }
        var member:TeamMember {
            switch self {
            case .deactivate(let member),.remove(let member):return member
            }
        }
    }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let projectID:Int64
    let projectName:String
    let focusMemberID:TeamEntityID?

    @State private var query = ""
    @State private var filter:DirectoryFilter = .project
    @State private var editorPresentation:EditorPresentation?
    @State private var showingMemberPicker = false
    @State private var transferSource:TeamMember?
    @State private var pendingAction:PendingAction?
    @State private var isWorking = false
    @State private var errorMessage:String?
    @AccessibilityFocusState private var errorFocused:Bool
    @FocusState private var searchFocused:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            header
            Divider()
            controls
            Divider()
            content
        }
        .frame(
            width:min(layout.scaled(860),max(layout.scaled(690),layout.viewport.width-layout.scaled(80))),
            height:min(layout.scaled(760),max(layout.scaled(610),layout.viewport.height-layout.scaled(80)))
        )
        .background(WorkspaceBackground())
        .accessibilityIdentifier("planner.project.team.sheet")
        .interactiveDismissDisabled(isWorking)
        .onAppear(perform:prepareFocusedMember)
        .sheet(item:$editorPresentation) { presentation in
            TeamMemberEditorSheet(
                existing:presentation.member,
                projectIDForNewMember:presentation.addToProject ? projectID : nil
            )
            .environmentObject(model)
        }
        .sheet(isPresented:$showingMemberPicker) {
            ProjectMemberPickerSheet(projectID:projectID,projectName:projectName)
                .environmentObject(model)
        }
        .sheet(item:$transferSource) { member in
            TeamMemberTransferSheet(source:member)
                .environmentObject(model)
        }
        .confirmationDialog(
            pendingAction?.title ?? "",
            isPresented:Binding(
                get:{ pendingAction != nil },
                set:{ if !$0 { pendingAction = nil } }
            ),
            titleVisibility:.visible
        ) {
            if let pendingAction {
                if actionRequiresTransfer(pendingAction) {
                    Button("Передать назначения…") {
                        self.pendingAction = nil
                        transferSource = pendingAction.member
                    }
                } else {
                    Button(pendingAction.confirmTitle,role:.destructive) {
                        confirm(pendingAction)
                    }
                }
            }
            Button("Отмена",role:.cancel) { pendingAction = nil }
        } message: {
            if let pendingAction { Text(confirmationMessage(pendingAction)) }
        }
        .alert("Не удалось изменить команду",isPresented:errorPresented) {
            Button("Понятно",role:.cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "Неизвестная ошибка.")
        }
    }

    private var header:some View {
        HStack(alignment:.center,spacing:layout.scaled(14)) {
            IconTile(symbol:"person.2.fill",tint:PlannerTheme.blue,size:42)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("Команда проекта")
                    .plannerFont(size:20,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(projectName).plannerFont(size:11,weight:.medium).foregroundStyle(.secondary)
                Text("Локальная команда · данные сохраняются только на этом Mac")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            }
            Spacer(minLength:layout.scaled(12))
            if isWorking { ProgressView().controlSize(.small).accessibilityLabel("Сохраняю изменения команды") }
            Button("Готово") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(isWorking)
                .accessibilityIdentifier("planner.project.team.close")
        }
        .padding(layout.scaled(22))
    }

    private var controls:some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(10)) {
                    searchField
                    Picker("Состав команды",selection:$filter) { directoryFilterOptions }
                        .pickerStyle(.segmented)
                        .frame(width:layout.scaled(330))
                        .accessibilityIdentifier("planner.project.team.filter")
                    actionButtons
                }
                VStack(alignment:.leading,spacing:layout.scaled(10)) {
                    searchField
                    Picker("Состав команды",selection:$filter) { directoryFilterOptions }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("planner.project.team.filter")
                    actionButtons
                }
            }
            summary
            if !canManageTeam {
                authorizationNotice(teamDenialReason)
            }
            if let errorMessage {
                Label(errorMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                    .fixedSize(horizontal:false,vertical:true)
                    .accessibilityFocused($errorFocused)
            }
        }
        .padding(.horizontal,layout.scaled(22)).padding(.vertical,layout.scaled(16))
    }

    private var searchField:some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Имя, должность или контакт",text:$query)
                .textFieldStyle(.plain).plannerFont(size:12)
                .focused($searchFocused)
                .accessibilityLabel("Поиск участников")
                .accessibilityIdentifier("planner.project.team.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Очистить поиск участников")
                .accessibilityIdentifier("planner.project.team.clearSearch")
            }
        }
        .padding(.horizontal,layout.scaled(12)).frame(minHeight:layout.scaled(39))
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(Color.primary.opacity(0.08)))
        .frame(minWidth:layout.scaled(220),maxWidth:.infinity)
    }

    @ViewBuilder private var directoryFilterOptions:some View {
        ForEach(DirectoryFilter.allCases) { item in Text(item.title).tag(item) }
    }

    private var actionButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button { showingMemberPicker = true } label: {
                Label("Добавить существующего",systemImage:"person.badge.plus")
            }
            .buttonStyle(PlannerSecondaryStyle())
            .disabled(isWorking || addableMembers.isEmpty || !canManageTeam)
            .help(teamDenialReason ?? "Добавить существующего участника")
            .accessibilityHint(teamDenialReason ?? "Открывает выбор участника")
            .accessibilityLabel("Добавить существующего участника в проект")
            .accessibilityIdentifier("planner.project.team.addMember")

            Button {
                editorPresentation = EditorPresentation(member:nil,addToProject:true)
            } label: {
                Label("Новый участник",systemImage:"plus")
            }
            .buttonStyle(PlannerPrimaryStyle())
            .disabled(isWorking || !canManageTeam || !canManageWorkspace)
            .help(newMemberDenialReason ?? "Создать участника и добавить в проект")
            .accessibilityHint(newMemberDenialReason ?? "Создаёт локальную карточку участника")
            .accessibilityIdentifier("planner.project.team.newMember")
        }
    }

    private var summary:some View {
        let count = projectMemberships.count
        let owner = model.projectTeamOwner(projectID:projectID)?.displayName
        return HStack(spacing:layout.scaled(8)) {
            Label(
                count == 0 ? "В проекте пока нет участников" :
                    "\(count) \(teamMemberWord(count)) в проекте",
                systemImage:"person.2"
            )
            if let owner {
                Text("· Владелец: \(owner)")
            }
            Spacer()
            if filter != .project {
                Button("Показать команду проекта") { filter = .project }
                    .buttonStyle(.plain).foregroundStyle(PlannerTheme.blue)
            }
        }
        .plannerFont(size:10).foregroundStyle(.secondary)
        .accessibilityElement(children:.combine)
        .accessibilityIdentifier("planner.project.team.summary")
    }

    @ViewBuilder private var content:some View {
        if displayedMembers.isEmpty {
            EmptyState(
                symbol:filter == .inactive ? "person.crop.circle.badge.checkmark" : "person.2",
                title:emptyTitle,
                text:emptyText
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:layout.scaled(10)) {
                        ForEach(displayedMembers) { member in
                            ProjectTeamMemberRow(
                            member:member,
                            membership:activeMembershipByMemberID[member.id],
                            impact:model.teamMemberImpact(member.id),
                            projectOwnerID:model.projectTeamOwner(projectID:projectID)?.id,
                            isWorking:isWorking,
                            canManageWorkspace:canManageWorkspace,
                            canManageMembership:canManageTeam,
                            canManageOwnership:canManageOwnership,
                            unavailableReason:teamDenialReason,
                            identifierPrefix:"planner.project.team",
                            onEdit:{ editorPresentation = EditorPresentation(member:member,addToProject:false) },
                            onAdd:{ add(member,role:.member) },
                            onRoleChange:{ updateRole(for:member,to:$0) },
                            onTransfer:{ transferSource = member },
                            onMerge:nil,
                            onRemove:{ pendingAction = .remove(member) },
                            onDeactivate:{ pendingAction = .deactivate(member) },
                            onRestore:{ setActive(member,true) }
                            )
                            .id(member.id.storageValue)
                        }
                    }
                    .padding(layout.scaled(20))
                }
                .onAppear { revealFocusedMember(with:proxy) }
                .onChange(of:displayedMembers.map(\.id)) { _ in revealFocusedMember(with:proxy) }
            }
        }
    }

    private func prepareFocusedMember() {
        guard let focusMemberID,let member = model.teamMember(id:focusMemberID) else { return }
        query = ""
        filter = member.isActive ? .project : .inactive
    }

    private func revealFocusedMember(with proxy:ScrollViewProxy) {
        guard let focusMemberID,
              displayedMembers.contains(where:{ $0.id == focusMemberID }) else { return }
        Task { @MainActor in
            await Task.yield()
            withAnimation(.easeInOut(duration:0.2)) {
                proxy.scrollTo(focusMemberID.storageValue,anchor:.center)
            }
        }
    }

    private var allMembers:[TeamMember] {
        model.teamDirectory.members.filter { member in
            projectWorkspaceID == nil || member.workspaceID == projectWorkspaceID
        }.sorted(by:teamMemberLessThan)
    }
    private var canManageTeam:Bool { model.can(.manageProjectTeam,projectID:projectID) }
    private var canManageOwnership:Bool { model.can(.manageProjectOwnership,projectID:projectID) }
    private var canManageWorkspace:Bool { model.can(.manageWorkspaceMembers) }
    private var teamDenialReason:String? {
        model.authorizationReason(for:.manageProjectTeam,projectID:projectID)
    }
    private var ownershipDenialReason:String? {
        model.authorizationReason(for:.manageProjectOwnership,projectID:projectID)
    }
    private var workspaceDenialReason:String? {
        model.authorizationReason(for:.manageWorkspaceMembers)
    }
    private var newMemberDenialReason:String? {
        if !canManageTeam { return teamDenialReason }
        if !canManageWorkspace { return workspaceDenialReason }
        return nil
    }
    private var projectWorkspaceID:TeamEntityID? {
        if let scoped = model.teamDirectory.projectScopes.first(where:{ $0.projectID == projectID }) {
            return scoped.workspaceID
        }
        return model.primaryTeamWorkspaceID
    }
    private var projectMemberships:[ProjectMembership] {
        model.teamMemberships(in:projectID)
    }
    private var activeMembershipByMemberID:[TeamEntityID:ProjectMembership] {
        Dictionary(uniqueKeysWithValues:projectMemberships.map { ($0.memberID,$0) })
    }
    private var addableMembers:[TeamMember] {
        let activeIDs = Set(projectMemberships.map(\.memberID))
        return allMembers.filter { $0.isActive && !activeIDs.contains($0.id) }
    }
    private var displayedMembers:[TeamMember] {
        let values:[TeamMember]
        switch filter {
        case .project:
            values = projectMemberships.compactMap { model.teamMember(id:$0.memberID) }
        case .available:
            values = allMembers.filter(\.isActive)
        case .inactive:
            values = allMembers.filter { !$0.isActive }
        }
        let needle = canonicalTeamSearch(query)
        guard !needle.isEmpty else { return values.sorted(by:teamMemberLessThan) }
        return values.filter { member in
            [member.displayName,member.jobTitle,member.email,member.phone,member.contactNote]
                .contains { canonicalTeamSearch($0).contains(needle) }
        }.sorted(by:teamMemberLessThan)
    }
    private var emptyTitle:String {
        if !query.isEmpty { return "Участники не найдены" }
        switch filter {
        case .project:return "Команда проекта пока пуста"
        case .available:return "В локальной команде пока никого нет"
        case .inactive:return "Нет деактивированных участников"
        }
    }
    private var emptyText:String {
        if !query.isEmpty { return "Измени запрос или выбери другой раздел списка." }
        switch filter {
        case .project:return "Создай нового участника или добавь существующего из локальной команды."
        case .available:return "Создай первого участника. Данные останутся на этом Mac."
        case .inactive:return "Деактивированные записи появятся здесь и сохранят историю назначений."
        }
    }
    private var errorPresented:Binding<Bool> {
        Binding(get:{ errorMessage != nil },set:{ if !$0 { errorMessage = nil } })
    }

    private func add(_ member:TeamMember,role:ProjectMembershipRole) {
        perform {
            try await model.addProjectMember(projectID:projectID,memberID:member.id,role:role)
            filter = .project
        }
    }
    private func updateRole(for member:TeamMember,to role:ProjectMembershipRole) {
        perform {
            try await model.updateProjectMembershipRole(projectID:projectID,memberID:member.id,role:role)
        }
    }
    private func setActive(_ member:TeamMember,_ isActive:Bool) {
        perform {
            try await model.setTeamMemberActive(member,isActive:isActive)
        }
    }
    private func remove(_ member:TeamMember) {
        perform {
            try await model.removeProjectMember(projectID:projectID,memberID:member.id)
        }
    }
    private func confirm(_ action:PendingAction) {
        pendingAction = nil
        switch action {
        case .deactivate(let member):setActive(member,false)
        case .remove(let member):remove(member)
        }
    }
    private func confirmationMessage(_ action:PendingAction) -> String {
        switch action {
        case .deactivate(let member):
            let impact = model.teamMemberImpact(member.id)
            if impact.activeAssignmentCount > 0 {
                return "У \(member.displayName) есть \(impact.activeAssignmentCount) активных назначений. Сначала передай их другому участнику. История сохранится."
            }
            return "Участник исчезнет из активных списков, но его история и прежние связи сохранятся."
        case .remove(let member):
            let count = projectAssignmentCount(for:member)
            if count > 0 {
                return "У \(member.displayName) есть \(count) активных назначений в этом проекте. Сначала передай назначения другому участнику."
            }
            return "\(member.displayName) больше не будет входить в команду «\(projectName)». История участия сохранится."
        }
    }
    private func actionRequiresTransfer(_ action:PendingAction) -> Bool {
        switch action {
        case .deactivate(let member):return model.teamMemberImpact(member.id).activeAssignmentCount > 0
        case .remove(let member):return projectAssignmentCount(for:member) > 0
        }
    }
    private func projectAssignmentCount(for member:TeamMember) -> Int {
        model.teamDirectory.assignments.count {
            $0.projectID == projectID && $0.memberID == member.id && $0.isActive
        }
    }
    private func perform(_ operation:@escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            defer { isWorking = false }
            do { try await operation() }
            catch {
                errorMessage = error.localizedDescription
                errorFocused = true
            }
        }
    }
}

@MainActor
private struct ProjectTeamMemberRow:View {
    @Environment(\.plannerLayout) private var layout
    let member:TeamMember
    let membership:ProjectMembership?
    let impact:TeamMemberImpact
    let projectOwnerID:TeamEntityID?
    let isWorking:Bool
    let canManageWorkspace:Bool
    let canManageMembership:Bool
    let canManageOwnership:Bool
    let unavailableReason:String?
    let identifierPrefix:String
    let onEdit:()->Void
    let onAdd:(()->Void)?
    let onRoleChange:(ProjectMembershipRole)->Void
    let onTransfer:()->Void
    let onMerge:(()->Void)?
    let onRemove:(()->Void)?
    let onDeactivate:()->Void
    let onRestore:()->Void

    var body:some View {
        PlannerCard(padding:14) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.center,spacing:layout.scaled(12)) {
                    identity
                    Spacer(minLength:layout.scaled(10))
                    controls
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    identity
                    controls
                }
            }
        }
        .accessibilityIdentifier("\(identifierPrefix).member.\(member.id.storageValue)")
    }

    private var identity:some View {
        HStack(alignment:.center,spacing:layout.scaled(11)) {
            TeamMemberAvatar(member:member,size:40)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                HStack(spacing:layout.scaled(7)) {
                    Text(member.displayName).plannerFont(size:12,weight:.semibold)
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                    if !member.isActive {
                        MetadataBadge(text:"Деактивирован",color:.orange)
                    } else if projectOwnerID == member.id {
                        MetadataBadge(text:"Владелец проекта",color:PlannerTheme.blue)
                    }
                }
                Text(teamMemberSecondaryText(member))
                    .plannerFont(size:9).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                if impact.activeAssignmentCount > 0 {
                    Text("\(impact.activeAssignmentCount) \(teamAssignmentWord(impact.activeAssignmentCount))")
                        .plannerFont(size:8,weight:.medium).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children:.combine)
        .accessibilityLabel(teamMemberAccessibilityLabel(member,membership:membership))
    }

    private var controls:some View {
        HStack(spacing:layout.scaled(8)) {
            if let membership {
                Menu {
                    ForEach(ProjectMembershipRole.allCases) { role in
                        Button {
                            onRoleChange(role)
                        } label: {
                            if role == membership.role {
                                Label(teamRoleTitle(role),systemImage:"checkmark")
                            } else {
                                Text(teamRoleTitle(role))
                            }
                        }
                        .disabled(role == membership.role || !canChangeRole(from:membership.role,to:role))
                    }
                } label: {
                    HStack(spacing:layout.scaled(8)) {
                        Text(teamRoleTitle(membership.role))
                            .plannerFont(size:10,weight:.medium)
                            .lineLimit(1)
                        Spacer(minLength:0)
                        Image(systemName:"chevron.up.chevron.down")
                            .plannerFont(size:8,weight:.semibold)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal,layout.scaled(11))
                    .frame(width:layout.scaled(150),height:layout.scaled(36))
                    .background(
                        RoundedRectangle(cornerRadius:layout.scaled(9))
                            .fill(Color.primary.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius:layout.scaled(9))
                            .strokeBorder(Color.primary.opacity(0.1))
                    )
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .disabled(isWorking || !member.isActive || !hasAvailableRoleChange(membership.role))
                .help(unavailableReason ?? "Изменить роль участника")
                .accessibilityLabel("Роль \(member.displayName) в проекте")
                .accessibilityValue(teamRoleTitle(membership.role))
                .accessibilityHint(unavailableReason ?? "Выбери новую роль в проекте")
                .accessibilityIdentifier("\(identifierPrefix).role.\(member.id.storageValue)")
            } else if member.isActive,let onAdd {
                Button("Добавить",action:onAdd)
                    .buttonStyle(PlannerSecondaryStyle()).disabled(isWorking || !canManageMembership)
                    .help(unavailableReason ?? "Добавить участника в проект")
                    .accessibilityLabel("Добавить \(member.displayName) в проект")
                    .accessibilityHint(unavailableReason ?? "Добавляет участника в команду проекта")
                    .accessibilityIdentifier("\(identifierPrefix).add.\(member.id.storageValue)")
            }

            Menu {
                if member.isActive {
                    Button("Изменить карточку",action:onEdit)
                        .disabled(!canManageWorkspace)
                        .accessibilityIdentifier("\(identifierPrefix).edit.\(member.id.storageValue)")
                    if impact.activeAssignmentCount > 0 {
                        Button("Передать все назначения…",action:onTransfer)
                            .disabled(!canManageWorkspace)
                            .accessibilityIdentifier("\(identifierPrefix).transfer.\(member.id.storageValue)")
                    }
                    if let onMerge {
                        Button("Объединить дубликат…",action:onMerge)
                            .disabled(!canManageWorkspace)
                            .accessibilityIdentifier("\(identifierPrefix).merge.\(member.id.storageValue)")
                    }
                    if membership != nil,projectOwnerID != member.id,let onRemove {
                        Button("Удалить из проекта…",role:.destructive,action:onRemove)
                            .disabled(!canManageMembership)
                            .accessibilityIdentifier("\(identifierPrefix).remove.\(member.id.storageValue)")
                    }
                    Divider()
                    Button("Деактивировать…",role:.destructive,action:onDeactivate)
                        .disabled(!canManageWorkspace)
                        .accessibilityIdentifier("\(identifierPrefix).deactivate.\(member.id.storageValue)")
                } else {
                    Button("Восстановить участника",action:onRestore)
                        .disabled(!canManageWorkspace)
                        .accessibilityIdentifier("\(identifierPrefix).restore.\(member.id.storageValue)")
                }
            } label: {
                Image(systemName:"ellipsis").frame(width:layout.scaled(36),height:layout.scaled(36))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(isWorking || (!canManageWorkspace && !canManageMembership))
            .help(unavailableReason ?? "Действия с участником")
            .accessibilityLabel("Действия с участником \(member.displayName)")
            .accessibilityHint(unavailableReason ?? "Открывает доступные действия")
            .accessibilityIdentifier("\(identifierPrefix).member.\(member.id.storageValue).actions")
        }
    }

    private func canChangeRole(from current:ProjectMembershipRole,
                               to proposed:ProjectMembershipRole) -> Bool {
        if current == .owner || proposed == .owner { return canManageOwnership }
        return canManageMembership
    }

    private func hasAvailableRoleChange(_ current:ProjectMembershipRole) -> Bool {
        ProjectMembershipRole.allCases.contains {
            $0 != current && canChangeRole(from:current,to:$0)
        }
    }
}

// MARK: - Member editor

@MainActor
private struct TeamMemberEditorSheet:View {
    private enum Field:Hashable { case name,jobTitle,email,phone,note }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let existing:TeamMember?
    let projectIDForNewMember:Int64?

    @State private var input:TeamMemberInput
    @State private var isSaving = false
    @State private var errorMessage:String?
    @FocusState private var focusedField:Field?
    @AccessibilityFocusState private var errorFocused:Bool

    init(existing:TeamMember?,projectIDForNewMember:Int64?) {
        self.existing = existing
        self.projectIDForNewMember = projectIDForNewMember
        _input = State(initialValue:existing?.input ?? TeamMemberInput())
    }

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            header
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(18)) {
                    if !canEdit { authorizationNotice(editDenialReason) }
                    identityPreview
                    mainFields
                    contactFields
                    accentField
                    if let errorMessage {
                        Label(errorMessage,systemImage:"exclamationmark.triangle.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                            .fixedSize(horizontal:false,vertical:true)
                            .accessibilityFocused($errorFocused)
                            .accessibilityIdentifier("planner.memberEditor.error")
                    }
                    Text("Карточка хранится локально на этом Mac. Она не приглашает человека и не создаёт облачную учётную запись.")
                        .plannerFont(size:9).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                .padding(layout.scaled(22))
                .disabled(!canEdit)
            }
            Divider()
            footer
        }
        .frame(
            width:min(layout.scaled(680),max(layout.scaled(560),layout.viewport.width-layout.scaled(100))),
            height:min(layout.scaled(720),max(layout.scaled(600),layout.viewport.height-layout.scaled(100)))
        )
        .background(WorkspaceBackground())
        .accessibilityIdentifier("planner.memberEditor.sheet")
        .interactiveDismissDisabled(isSaving)
        .onAppear { if canEdit { focusedField = .name } }
    }

    private var header:some View {
        HStack(spacing:layout.scaled(12)) {
            IconTile(symbol:existing == nil ? "person.badge.plus" : "person.crop.circle",tint:teamAccentColor(input.accent,seed:input.displayName),size:38)
            VStack(alignment:.leading,spacing:layout.scaled(3)) {
                Text(existing == nil ? "Новый участник" : "Карточка участника")
                    .plannerFont(size:18,weight:.semibold).accessibilityAddTraits(.isHeader)
                Text(existing == nil ? "Локальная команда" : existing?.displayName ?? "")
                    .plannerFont(size:10).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Закрыть") { dismiss() }
                .keyboardShortcut(.cancelAction).disabled(isSaving)
                .accessibilityIdentifier("planner.memberEditor.cancel")
        }
        .padding(layout.scaled(20))
    }

    private var identityPreview:some View {
        VStack(alignment:.leading,spacing:layout.scaled(12)) {
            HStack(spacing:layout.scaled(13)) {
                TeamMemberDraftAvatar(input:input,size:54)
                VStack(alignment:.leading,spacing:layout.scaled(4)) {
                    Text(trimmedName.isEmpty ? "Имя участника" : trimmedName)
                        .plannerFont(size:14,weight:.semibold)
                    Text(input.jobTitle.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                         ? "Должность не указана" : input.jobTitle)
                        .plannerFont(size:10).foregroundStyle(.secondary)
                }
            }
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(10)) { avatarButtons; avatarHelp; Spacer(minLength:0) }
                VStack(alignment:.leading,spacing:layout.scaled(8)) { avatarButtons; avatarHelp }
            }
        }
        .padding(layout.scaled(15)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(13)))
    }

    private var avatarButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button(input.avatarData == nil ? "Выбрать аватар…" : "Заменить аватар…") {
                chooseAvatar()
            }
            .buttonStyle(PlannerSecondaryStyle())
            .disabled(isSaving)
            .accessibilityIdentifier("planner.memberEditor.avatar.choose")
            if input.avatarData != nil {
                Button("Удалить аватар",role:.destructive) { input.avatarData = nil }
                    .buttonStyle(.plain).foregroundStyle(.red).disabled(isSaving)
                    .accessibilityIdentifier("planner.memberEditor.avatar.remove")
            }
        }
    }

    private var avatarHelp:some View {
        Text("Локальный файл изображения до 2 МБ")
            .plannerFont(size:9).foregroundStyle(.secondary)
    }

    private var mainFields:some View {
        PlannerCard(padding:16) {
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                Text("Основное").plannerFont(size:13,weight:.semibold).accessibilityAddTraits(.isHeader)
                FieldCaption("Имя") {
                    TextField("Например, Мария Иванова",text:$input.displayName)
                        .textFieldStyle(.roundedBorder).focused($focusedField,equals:.name)
                        .accessibilityLabel("Имя участника")
                        .accessibilityIdentifier("planner.memberEditor.name")
                }
                FieldCaption("Должность — необязательно") {
                    TextField("Например, дизайнер продукта",text:$input.jobTitle)
                        .textFieldStyle(.roundedBorder).focused($focusedField,equals:.jobTitle)
                        .accessibilityLabel("Должность, необязательно")
                        .accessibilityIdentifier("planner.memberEditor.jobTitle")
                }
            }
        }
    }

    private var contactFields:some View {
        PlannerCard(padding:16) {
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                Text("Контакты").plannerFont(size:13,weight:.semibold).accessibilityAddTraits(.isHeader)
                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.top,spacing:layout.scaled(12)) { emailField; phoneField }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) { emailField; phoneField }
                }
                FieldCaption("Заметка о контакте — необязательно") {
                    TextEditor(text:$input.contactNote)
                        .plannerFont(size:11).scrollContentBackground(.hidden)
                        .padding(layout.scaled(6)).frame(minHeight:layout.scaled(82))
                        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                        .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(Color.primary.opacity(0.08)))
                        .focused($focusedField,equals:.note)
                        .accessibilityLabel("Заметка о контакте, необязательно")
                        .accessibilityIdentifier("planner.memberEditor.contactNote")
                }
            }
        }
    }

    private var emailField:some View {
        FieldCaption("Электронная почта — необязательно") {
            TextField("name@example.com",text:$input.email)
                .textFieldStyle(.roundedBorder).focused($focusedField,equals:.email)
                .accessibilityLabel("Электронная почта, необязательно")
                .accessibilityIdentifier("planner.memberEditor.email")
        }
    }
    private var phoneField:some View {
        FieldCaption("Телефон — необязательно") {
            TextField("+7 900 000-00-00",text:$input.phone)
                .textFieldStyle(.roundedBorder).focused($focusedField,equals:.phone)
                .accessibilityLabel("Телефон, необязательно")
                .accessibilityIdentifier("planner.memberEditor.phone")
        }
    }

    private var accentField:some View {
        PlannerCard(padding:16) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                Text("Цвет участника").plannerFont(size:13,weight:.semibold).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns:[GridItem(.adaptive(minimum:layout.scaled(54)))],spacing:layout.scaled(10)) {
                    ForEach(ProjectAccent.allCases) { accent in
                        let tint = teamAccentColor(accent,seed:trimmedName)
                        Button { input.accent = accent } label: {
                            ZStack {
                                Circle().fill(tint.opacity(accent == .automatic ? 0.16 : 0.9))
                                if accent == .automatic {
                                    Image(systemName:"wand.and.stars").foregroundStyle(tint)
                                } else if input.accent == accent {
                                    Image(systemName:"checkmark").foregroundStyle(.white)
                                }
                            }
                            .frame(width:layout.scaled(34),height:layout.scaled(34))
                            .overlay(Circle().strokeBorder(input.accent == accent ? tint : Color.clear,lineWidth:layout.scaled(2)))
                            .padding(layout.scaled(3))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(teamAccentTitle(accent))
                        .accessibilityValue(input.accent == accent ? "Выбрано" : "Не выбрано")
                        .accessibilityAddTraits(input.accent == accent ? .isSelected : [])
                        .accessibilityIdentifier("planner.memberEditor.accent.\(accent.rawValue)")
                    }
                }
            }
        }
    }

    private var footer:some View {
        HStack(spacing:layout.scaled(10)) {
            Spacer()
            Button("Отмена") { dismiss() }
                .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction)
                .disabled(isSaving)
            Button(action:save) {
                if isSaving { ProgressView().controlSize(.small) }
                else { Text(saveTitle) }
            }
            .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction)
            .disabled(isSaving || trimmedName.isEmpty || !canEdit)
            .help(editDenialReason ?? saveTitle)
            .accessibilityLabel(isSaving ? "Сохраняю участника" : saveTitle)
            .accessibilityHint(editDenialReason ?? "Сохраняет локальную карточку участника")
            .accessibilityIdentifier("planner.memberEditor.save")
        }
        .padding(layout.scaled(18))
    }

    private var trimmedName:String { input.displayName.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var canEdit:Bool {
        guard model.can(.manageWorkspaceMembers) else { return false }
        guard let projectIDForNewMember else { return true }
        return model.can(.manageProjectTeam,projectID:projectIDForNewMember)
    }
    private var editDenialReason:String? {
        if let reason = model.authorizationReason(for:.manageWorkspaceMembers) { return reason }
        if let projectIDForNewMember {
            return model.authorizationReason(for:.manageProjectTeam,projectID:projectIDForNewMember)
        }
        return nil
    }
    private var saveTitle:String {
        existing == nil && projectIDForNewMember != nil ? "Создать и добавить" :
            existing == nil ? "Создать" : "Сохранить"
    }
    private func save() {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                if existing == nil,let projectIDForNewMember {
                    _ = try await model.createProjectMember(
                        projectID:projectIDForNewMember,input:input,role:.member
                    )
                } else {
                    _ = try await model.saveTeamMember(existing:existing,input:input)
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                errorFocused = true
                if trimmedName.isEmpty { focusedField = .name }
            }
        }
    }

    private func chooseAvatar() {
        let panel = NSOpenPanel()
        panel.title = "Выбрать аватар участника"
        panel.message = "Выбери локальное изображение размером не более 2 МБ."
        panel.prompt = "Выбрать"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK,let url = panel.url else { return }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
            guard values.isRegularFile != false else {
                errorMessage = "Выбери обычный файл изображения."
                errorFocused = true
                return
            }
            let limit = 2*1024*1024
            guard values.fileSize.map({ $0 <= limit }) != false else {
                errorMessage = "Аватар должен занимать не более 2 МБ."
                errorFocused = true
                return
            }
            let handle = try FileHandle(forReadingFrom:url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount:limit+1) ?? Data()
            guard !data.isEmpty,data.count <= limit,NSImage(data:data) != nil else {
                errorMessage = data.count > limit
                    ? "Аватар должен занимать не более 2 МБ."
                    : "Не удалось распознать выбранный файл как изображение."
                errorFocused = true
                return
            }
            input.avatarData = data
            errorMessage = nil
        } catch {
            errorMessage = "Не удалось прочитать изображение: \(error.localizedDescription)"
            errorFocused = true
        }
    }
}

// MARK: - Existing member picker

@MainActor
private struct ProjectMemberPickerSheet:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let projectID:Int64
    let projectName:String

    @State private var query = ""
    @State private var selectedMemberID:TeamEntityID?
    @State private var role:ProjectMembershipRole = .member
    @State private var isSaving = false
    @State private var errorMessage:String?
    @FocusState private var searchFocused:Bool
    @AccessibilityFocusState private var errorFocused:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            header
            Divider()
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                searchField
                FieldCaption("Роль в проекте") {
                    Picker("Роль в проекте",selection:$role) {
                        ForEach(ProjectMembershipRole.allCases) { value in
                            Text(teamRoleTitle(value)).tag(value)
                                .disabled(
                                    value == .owner &&
                                        !model.can(.manageProjectOwnership,projectID:projectID)
                                )
                        }
                    }
                    .labelsHidden().frame(maxWidth:.infinity)
                    .accessibilityValue(teamRoleTitle(role))
                    .accessibilityIdentifier("planner.memberPicker.role")
                    .disabled(!canManageTeam)
                }
                if !canManageTeam { authorizationNotice(teamDenialReason) }
                selectionSummary
            }
            .padding(layout.scaled(18))
            Divider()
            memberList
            Divider()
            footer
        }
        .frame(
            width:min(layout.scaled(620),max(layout.scaled(500),layout.viewport.width-layout.scaled(120))),
            height:min(layout.scaled(650),max(layout.scaled(520),layout.viewport.height-layout.scaled(120)))
        )
        .background(WorkspaceBackground())
        .accessibilityIdentifier("planner.memberPicker.sheet")
        .interactiveDismissDisabled(isSaving)
        .onAppear { searchFocused = true }
    }

    private var header:some View {
        HStack(spacing:layout.scaled(12)) {
            IconTile(symbol:"person.badge.plus",tint:PlannerTheme.blue,size:38)
            VStack(alignment:.leading,spacing:layout.scaled(3)) {
                Text("Добавить участника")
                    .plannerFont(size:18,weight:.semibold).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("planner.memberPicker.title")
                Text("В проект «\(projectName)»")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
                .accessibilityIdentifier("planner.memberPicker.cancel")
        }
        .padding(layout.scaled(19))
    }

    private var searchField:some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Имя, должность или контакт",text:$query)
                .textFieldStyle(.plain).focused($searchFocused)
                .accessibilityLabel("Поиск участников для добавления")
                .accessibilityIdentifier("planner.memberPicker.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain).accessibilityLabel("Очистить поиск")
                .accessibilityIdentifier("planner.memberPicker.clearSearch")
            }
        }
        .padding(.horizontal,layout.scaled(12)).frame(minHeight:layout.scaled(39))
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(Color.primary.opacity(0.08)))
    }

    private var selectionSummary:some View {
        Group {
            if let selectedMember {
                Text("Выбран: \(selectedMember.displayName) · \(teamRoleTitle(role))")
            } else {
                Text("Выбери одного участника локальной команды")
            }
        }
        .plannerFont(size:10).foregroundStyle(.secondary)
        .accessibilityIdentifier("planner.memberPicker.selectionSummary")
    }

    @ViewBuilder private var memberList:some View {
        if candidates.isEmpty {
            EmptyState(
                symbol:"person.crop.circle.badge.checkmark",
                title:query.isEmpty ? "Все активные участники уже в проекте" : "Ничего не найдено",
                text:query.isEmpty ? "Нового участника можно создать в предыдущем окне." : "Измени поисковый запрос."
            )
        } else {
            ScrollView {
                LazyVStack(spacing:layout.scaled(8)) {
                    ForEach(candidates) { member in
                        let selected = selectedMemberID == member.id
                        Button { selectedMemberID = member.id } label: {
                            HStack(spacing:layout.scaled(11)) {
                                TeamMemberAvatar(member:member,size:38)
                                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                                    Text(member.displayName).plannerFont(size:11,weight:.semibold)
                                    Text(teamMemberSecondaryText(member))
                                        .plannerFont(size:9).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? PlannerTheme.blue : Color.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(layout.scaled(12)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(selected ? PlannerTheme.blue.opacity(0.08) : Color.primary.opacity(0.025),
                                        in:RoundedRectangle(cornerRadius:layout.scaled(11)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(teamMemberAccessibilityLabel(member,membership:nil))
                        .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("planner.memberPicker.member.\(member.id.storageValue)")
                    }
                }
                .padding(layout.scaled(16))
            }
        }
    }

    private var footer:some View {
        VStack(alignment:.leading,spacing:layout.scaled(10)) {
            if let errorMessage {
                Label(errorMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                    .accessibilityFocused($errorFocused)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction).disabled(isSaving)
                Button(action:addSelected) {
                    if isSaving { ProgressView().controlSize(.small) } else { Text("Добавить") }
                }
                .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction)
                .disabled(isSaving || selectedMemberID == nil || !canManageTeam || !roleAllowed)
                .help(addDenialReason ?? "Добавить выбранного участника")
                .accessibilityLabel(isSaving ? "Добавляю участника" : "Добавить выбранного участника")
                .accessibilityHint(addDenialReason ?? "Добавляет участника в команду проекта")
                .accessibilityIdentifier("planner.memberPicker.apply")
            }
        }
        .padding(layout.scaled(17))
    }

    private var existingMemberIDs:Set<TeamEntityID> {
        Set(model.teamMemberships(in:projectID).map(\.memberID))
    }
    private var projectWorkspaceID:TeamEntityID? {
        if let scoped = model.teamDirectory.projectScopes.first(where:{ $0.projectID == projectID }) {
            return scoped.workspaceID
        }
        return model.primaryTeamWorkspaceID
    }
    private var candidates:[TeamMember] {
        let needle = canonicalTeamSearch(query)
        return model.teamDirectory.members.filter {
            $0.isActive && (projectWorkspaceID == nil || $0.workspaceID == projectWorkspaceID) &&
                !existingMemberIDs.contains($0.id) &&
                (needle.isEmpty || [
                    $0.displayName,$0.jobTitle,$0.email,$0.phone,$0.contactNote
                ].contains { canonicalTeamSearch($0).contains(needle) })
        }.sorted(by:teamMemberLessThan)
    }
    private var selectedMember:TeamMember? {
        selectedMemberID.flatMap { model.teamMember(id:$0) }
    }
    private var canManageTeam:Bool { model.can(.manageProjectTeam,projectID:projectID) }
    private var roleAllowed:Bool {
        role != .owner || model.can(.manageProjectOwnership,projectID:projectID)
    }
    private var teamDenialReason:String? {
        model.authorizationReason(for:.manageProjectTeam,projectID:projectID)
    }
    private var addDenialReason:String? {
        if !canManageTeam { return teamDenialReason }
        if !roleAllowed {
            return model.authorizationReason(for:.manageProjectOwnership,projectID:projectID)
        }
        return nil
    }

    private func addSelected() {
        guard let selectedMemberID,!isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await model.addProjectMember(projectID:projectID,memberID:selectedMemberID,role:role)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                errorFocused = true
            }
        }
    }
}

// MARK: - Duplicate merge

@MainActor
private struct TeamMemberMergeSheet:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let source:TeamMember

    @State private var survivorID:TeamEntityID?
    @State private var isSaving = false
    @State private var isConfirming = false
    @State private var errorMessage:String?
    @AccessibilityFocusState private var errorFocused:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:layout.scaled(12)) {
                IconTile(symbol:"person.2.badge.gearshape",tint:.orange,size:38)
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text("Объединить дубликат")
                        .plannerFont(size:18,weight:.semibold).accessibilityAddTraits(.isHeader)
                    Text("Исходная карточка: \(source.displayName)")
                        .plannerFont(size:10).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
                    .accessibilityIdentifier("planner.memberMerge.cancel")
            }
            .padding(layout.scaled(19))
            Divider()
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                Label(
                    "\(sourceImpact.activeAssignmentCount) назначений в \(sourceImpact.activeProjectIDs.count) проектах будут перенесены.",
                    systemImage:"arrow.triangle.merge"
                )
                .plannerFont(size:10,weight:.semibold)
                Text("Выбери карточку, которая останется активной. «\(source.displayName)» будет деактивирован, но его UUID, карточка и прежняя история сохранятся. Контакты выбранной карточки не перезаписываются.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            .padding(layout.scaled(18))
            Divider()
            if candidates.isEmpty {
                EmptyState(
                    symbol:"person.crop.circle.badge.exclamationmark",
                    title:"Нет карточки для объединения",
                    text:"Сначала создай или восстанови второго активного участника."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing:layout.scaled(8)) {
                        ForEach(candidates) { member in
                            let selected = survivorID == member.id
                            Button { survivorID = member.id } label: {
                                HStack(spacing:layout.scaled(11)) {
                                    TeamMemberAvatar(member:member,size:38)
                                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                                        Text(member.displayName).plannerFont(size:11,weight:.semibold)
                                        Text(teamMemberSecondaryText(member))
                                            .plannerFont(size:9).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? PlannerTheme.blue : Color.secondary)
                                        .accessibilityHidden(true)
                                }
                                .padding(layout.scaled(12)).frame(maxWidth:.infinity,alignment:.leading)
                                .background(
                                    selected ? PlannerTheme.blue.opacity(0.08) : Color.primary.opacity(0.025),
                                    in:RoundedRectangle(cornerRadius:layout.scaled(11))
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Оставить карточку \(member.displayName)")
                            .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("planner.memberMerge.member.\(member.id.storageValue)")
                        }
                    }
                    .padding(layout.scaled(16))
                }
            }
            Divider()
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                if let errorMessage {
                    Label(errorMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                        .accessibilityFocused($errorFocused)
                        .accessibilityIdentifier("planner.memberMerge.error")
                }
                HStack {
                    Spacer()
                    Button("Отмена") { dismiss() }
                        .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction)
                        .disabled(isSaving)
                    Button("Объединить…",role:.destructive) { isConfirming = true }
                        .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction)
                        .disabled(isSaving || survivorID == nil)
                        .accessibilityIdentifier("planner.memberMerge.apply")
                }
            }
            .padding(layout.scaled(17))
        }
        .frame(
            width:min(layout.scaled(620),max(layout.scaled(500),layout.viewport.width-layout.scaled(120))),
            height:min(layout.scaled(680),max(layout.scaled(520),layout.viewport.height-layout.scaled(100)))
        )
        .background(WorkspaceBackground())
        .accessibilityIdentifier("planner.memberMerge.sheet")
        .interactiveDismissDisabled(isSaving)
        .confirmationDialog(
            "Объединить карточки участников?",isPresented:$isConfirming,
            titleVisibility:.visible
        ) {
            if selectedSurvivor != nil {
                Button("Объединить карточки",role:.destructive,action:merge)
                    .accessibilityIdentifier("planner.memberMerge.confirm")
            }
            Button("Отмена",role:.cancel) {}
        } message: {
            Text(confirmationMessage)
        }
    }

    private var candidates:[TeamMember] {
        let sourceKey = canonicalTeamSearch(source.displayName)
        return model.teamDirectory.members.filter {
            $0.isActive && $0.id != source.id && $0.workspaceID == source.workspaceID
        }.sorted { lhs,rhs in
            let leftMatch = canonicalTeamSearch(lhs.displayName) == sourceKey
            let rightMatch = canonicalTeamSearch(rhs.displayName) == sourceKey
            if leftMatch != rightMatch { return leftMatch }
            return teamMemberLessThan(lhs,rhs)
        }
    }

    private var selectedSurvivor:TeamMember? {
        guard let survivorID else { return nil }
        return candidates.first { $0.id == survivorID }
    }

    private var sourceImpact:TeamMemberImpact {
        model.teamMemberImpact(source.id)
    }

    private var confirmationMessage:String {
        guard let survivor = selectedSurvivor else {
            return "Выбранная карточка больше недоступна."
        }
        let ownerText = sourceImpact.projectOwnerCount == 0
            ? "Владение проектами не переносится."
            : "Будет передано владение проектами: \(sourceImpact.projectOwnerCount)."
        return "«\(survivor.displayName)» останется активной карточкой. " +
            "Активных назначений: \(sourceImpact.activeAssignmentCount), " +
            "связей с проектами: \(sourceImpact.activeProjectIDs.count). \(ownerText) " +
            "«\(source.displayName)» будет деактивирован, а его UUID и история сохранятся."
    }

    private func merge() {
        guard let survivorID,!isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await model.mergeTeamMembers(from:source.id,into:survivorID)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                errorFocused = true
            }
        }
    }
}

// MARK: - Assignment transfer

@MainActor
private struct TeamMemberTransferSheet:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    let source:TeamMember

    @State private var selectedDestinationID:TeamEntityID?
    @State private var isSaving = false
    @State private var errorMessage:String?
    @AccessibilityFocusState private var errorFocused:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:layout.scaled(12)) {
                IconTile(symbol:"arrow.left.arrow.right",tint:.orange,size:38)
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text("Передать назначения")
                        .plannerFont(size:18,weight:.semibold).accessibilityAddTraits(.isHeader)
                    Text(source.displayName).plannerFont(size:10).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
                    .accessibilityIdentifier("planner.memberTransfer.cancel")
            }
            .padding(layout.scaled(19))
            Divider()
            VStack(alignment:.leading,spacing:layout.scaled(13)) {
                let count = model.teamMemberImpact(source.id).activeAssignmentCount
                Label(
                    "Будут переданы все активные назначения во всех рабочих локальных проектах: \(count).",
                    systemImage:"exclamationmark.triangle"
                )
                .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                .fixedSize(horizontal:false,vertical:true)
                Text("Выбери другого активного участника того же рабочего пространства. Роли проекта будут добавлены при необходимости; история исходного участника сохранится.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            .padding(layout.scaled(18))
            Divider()
            if destinations.isEmpty {
                EmptyState(
                    symbol:"person.crop.circle.badge.exclamationmark",
                    title:"Некому передать назначения",
                    text:"Сначала создай или восстанови другого участника локальной команды."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing:layout.scaled(8)) {
                        ForEach(destinations) { member in
                            let selected = selectedDestinationID == member.id
                            Button { selectedDestinationID = member.id } label: {
                                HStack(spacing:layout.scaled(11)) {
                                    TeamMemberAvatar(member:member,size:38)
                                    VStack(alignment:.leading,spacing:layout.scaled(3)) {
                                        Text(member.displayName).plannerFont(size:11,weight:.semibold)
                                        Text(teamMemberSecondaryText(member))
                                            .plannerFont(size:9).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? PlannerTheme.blue : Color.secondary)
                                        .accessibilityHidden(true)
                                }
                                .padding(layout.scaled(12)).frame(maxWidth:.infinity,alignment:.leading)
                                .background(selected ? PlannerTheme.blue.opacity(0.08) : Color.primary.opacity(0.025),
                                            in:RoundedRectangle(cornerRadius:layout.scaled(11)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Передать назначения участнику \(member.displayName). \(teamMemberSecondaryText(member))")
                            .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("planner.memberTransfer.member.\(member.id.storageValue)")
                        }
                    }
                    .padding(layout.scaled(16))
                }
            }
            Divider()
            VStack(alignment:.leading,spacing:layout.scaled(10)) {
                if let errorMessage {
                    Label(errorMessage,systemImage:"exclamationmark.triangle.fill")
                        .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
                        .accessibilityFocused($errorFocused)
                        .accessibilityIdentifier("planner.memberTransfer.error")
                }
                HStack {
                    Spacer()
                    Button("Отмена") { dismiss() }
                        .buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction).disabled(isSaving)
                    Button(action:transfer) {
                        if isSaving { ProgressView().controlSize(.small) } else { Text("Передать назначения") }
                    }
                    .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.defaultAction)
                    .disabled(isSaving || selectedDestinationID == nil)
                    .accessibilityIdentifier("planner.memberTransfer.apply")
                }
            }
            .padding(layout.scaled(17))
        }
        .frame(
            width:min(layout.scaled(620),max(layout.scaled(500),layout.viewport.width-layout.scaled(120))),
            height:min(layout.scaled(620),max(layout.scaled(500),layout.viewport.height-layout.scaled(120)))
        )
        .background(WorkspaceBackground())
        .accessibilityIdentifier("planner.memberTransfer.sheet")
        .interactiveDismissDisabled(isSaving)
    }

    private var destinations:[TeamMember] {
        model.teamDirectory.members.filter {
            $0.isActive && $0.id != source.id && $0.workspaceID == source.workspaceID
        }.sorted(by:teamMemberLessThan)
    }

    private func transfer() {
        guard let selectedDestinationID,!isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await model.transferTeamMemberAssignments(from:source.id,to:selectedDestinationID)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                errorFocused = true
            }
        }
    }
}

// MARK: - Shared team presentation

struct InactiveTeamAssignmentNotice:View {
    @Environment(\.plannerLayout) private var layout
    let member:TeamMember
    let role:String
    let identifier:String

    var body:some View {
        HStack(alignment:.top,spacing:layout.scaled(8)) {
            Image(systemName:"person.crop.circle.badge.exclamationmark")
                .plannerFont(size:11,weight:.semibold).foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:layout.scaled(2)) {
                Text("\(member.displayName) · деактивирован")
                    .plannerFont(size:10,weight:.semibold)
                Text("\(role) сохранён для истории и доступен здесь только для просмотра.")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            }
            Spacer(minLength:0)
        }
        .padding(layout.scaled(9)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(8)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(8)).strokeBorder(Color.orange.opacity(0.15)))
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("\(role): \(member.displayName). Участник деактивирован, только просмотр")
        .accessibilityIdentifier(identifier)
    }
}

private struct TeamMemberAvatar:View {
    let member:TeamMember
    let size:CGFloat

    var body:some View {
        Group {
            if let data = member.avatarData,let image = NSImage(data:data) {
                Image(nsImage:image).resizable().scaledToFill()
            } else {
                Text(teamInitials(member.displayName))
                    .font(.system(size:size*0.34,weight:.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(teamAccentColor(member.accent,seed:member.id.storageValue))
            }
        }
        .frame(width:size,height:size).clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
        .accessibilityHidden(true)
    }
}

private struct TeamMemberDraftAvatar:View {
    let input:TeamMemberInput
    let size:CGFloat

    var body:some View {
        Group {
            if let data = input.avatarData,let image = NSImage(data:data) {
                Image(nsImage:image).resizable().scaledToFill()
            } else {
                Text(teamInitials(input.displayName))
                    .font(.system(size:size*0.34,weight:.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(teamAccentColor(input.accent,seed:input.displayName))
            }
        }
        .frame(width:size,height:size).clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
        .accessibilityHidden(true)
    }
}

private func canonicalTeamSearch(_ value:String) -> String {
    value.trimmingCharacters(in:.whitespacesAndNewlines)
        .folding(options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"ru_RU"))
        .lowercased(with:Locale(identifier:"ru_RU"))
}

private func teamMemberLessThan(_ lhs:TeamMember,_ rhs:TeamMember) -> Bool {
    let names = lhs.displayName.localizedStandardCompare(rhs.displayName)
    if names != .orderedSame { return names == .orderedAscending }
    let jobs = lhs.jobTitle.localizedStandardCompare(rhs.jobTitle)
    return jobs == .orderedSame ? lhs.id < rhs.id : jobs == .orderedAscending
}

private func teamInitials(_ name:String) -> String {
    let result = name.split(whereSeparator:\.isWhitespace).prefix(2)
        .compactMap(\.first).map { String($0).uppercased() }.joined()
    return result.isEmpty ? "У" : result
}

private func teamMemberSecondaryText(_ member:TeamMember) -> String {
    let values = [member.jobTitle,member.email,member.phone]
        .map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    return values.isEmpty ? "Контакты не указаны" : values.joined(separator:" · ")
}

private func teamMemberAccessibilityLabel(
    _ member:TeamMember,membership:ProjectMembership?
) -> String {
    var parts = [member.displayName]
    let secondary = teamMemberSecondaryText(member)
    if secondary != "Контакты не указаны" { parts.append(secondary) }
    if let membership { parts.append("Роль в проекте: \(teamRoleTitle(membership.role))") }
    parts.append(member.isActive ? "Активный участник" : "Деактивирован")
    return parts.joined(separator:". ")
}

private func teamRoleTitle(_ role:ProjectMembershipRole) -> String {
    switch role {
    case .owner:return "Владелец"
    case .manager:return "Руководитель"
    case .member:return "Участник"
    case .viewer:return "Наблюдатель"
    }
}

private func teamAccentColor(_ accent:ProjectAccent,seed:String) -> Color {
    switch accent {
    case .automatic:return PlannerTheme.project(seed.isEmpty ? "Участник" : seed)
    case .blue:return .blue
    case .purple:return .purple
    case .teal:return .teal
    case .green:return .green
    case .orange:return .orange
    case .indigo:return .indigo
    case .red:return .red
    }
}

private func teamAccentTitle(_ accent:ProjectAccent) -> String {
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

private func teamMemberWord(_ count:Int) -> String {
    let mod100 = count % 100,mod10 = count % 10
    if mod100 >= 11 && mod100 <= 14 { return "участников" }
    if mod10 == 1 { return "участник" }
    if mod10 >= 2 && mod10 <= 4 { return "участника" }
    return "участников"
}

private func teamAssignmentWord(_ count:Int) -> String {
    let mod100 = count % 100,mod10 = count % 10
    if mod100 >= 11 && mod100 <= 14 { return "активных назначений" }
    if mod10 == 1 { return "активное назначение" }
    if mod10 >= 2 && mod10 <= 4 { return "активных назначения" }
    return "активных назначений"
}

// Historical links stay separate from the active editor selection.  This is
// used by record cards to keep a deactivated participant visible without
// accidentally restoring their assignment when the record is edited.
@MainActor
extension AppModel {
    func inactiveHistoricalTeamMembers(
        targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibilities:Set<TeamResponsibilityKind>
    ) -> [TeamMember] {
        let membersByID = Dictionary(uniqueKeysWithValues:teamDirectory.members.map { ($0.id,$0) })
        let matches = teamDirectory.assignments
            .filter {
                $0.targetKind == targetKind && $0.targetID == targetID &&
                responsibilities.contains($0.responsibility) &&
                !$0.isActive &&
                membersByID[$0.memberID]?.isActive == false
            }
            .sorted {
                if $0.metadata.updatedAt != $1.metadata.updatedAt {
                    return $0.metadata.updatedAt > $1.metadata.updatedAt
                }
                return $0.id < $1.id
            }
        var seen = Set<TeamEntityID>()
        return matches.compactMap { assignment in
            guard seen.insert(assignment.memberID).inserted else { return nil }
            return membersByID[assignment.memberID]
        }
    }
}
