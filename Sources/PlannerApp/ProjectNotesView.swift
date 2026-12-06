import SwiftUI
#if canImport(PlannerCore)
import PlannerCore
#endif

private enum ProjectNoteFilter:String,CaseIterable,Identifiable {
    case all = "Все"
    case general = "Заметки"
    case requirement = "Требования"
    case decision = "Решения"
    case risk = "Риски"
    case meeting = "Встречи"

    var id:String { rawValue }
    var kind:ProjectNoteKind? {
        switch self {
        case .all:return nil
        case .general:return .general
        case .requirement:return .requirement
        case .decision:return .decision
        case .risk:return .risk
        case .meeting:return .meeting
        }
    }
}

private enum ProjectNoteStatusFilter:String,CaseIterable,Identifiable {
    case current = "Актуальные"
    case active = "В работе"
    case draft = "Черновики"
    case resolved = "Закрытые"
    case archived = "Архив"

    var id:String { rawValue }
    func includes(_ status:ProjectNoteStatus) -> Bool {
        switch self {
        case .current:return status != .archived
        case .active:return status == .active
        case .draft:return status == .draft
        case .resolved:return status == .resolved
        case .archived:return status == .archived
        }
    }
}

struct ProjectNotesView:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let project:String
    let availableWidth:CGFloat

    @State private var search = ""
    @State private var selectedFilter:ProjectNoteFilter = .all
    @State private var selectedStatusFilter:ProjectNoteStatusFilter = .current
    /// `nil` means every stage, while `0` is the explicit "whole project"
    /// filter. Persisted stage identifiers are always positive.
    @State private var selectedStageFilterID:Int64?
    @State private var editor:ProjectNoteEditorItem?
    @State private var noteToDelete:ProjectNote?
    @State private var operationError:String?

    private var allNotes:[ProjectNote] { model.notes(in:project) }
    private var stages:[ProjectStage] { model.stages(in:project) }
    private var filteredNotes:[ProjectNote] {
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        return allNotes.filter { note in
            (selectedFilter.kind == nil || note.kind == selectedFilter.kind) &&
            selectedStatusFilter.includes(note.status) &&
            matchesSelectedStage(note) &&
            (query.isEmpty || note.title.localizedCaseInsensitiveContains(query) ||
                note.body.localizedCaseInsensitiveContains(query) ||
                note.owner.localizedCaseInsensitiveContains(query) ||
                model.noteTeamOwner(noteID:note.id)?.displayName.localizedCaseInsensitiveContains(query) == true ||
                note.tags.contains(where:{ $0.localizedCaseInsensitiveContains(query) }) ||
                note.mitigation.localizedCaseInsensitiveContains(query) ||
                note.decision_rationale.localizedCaseInsensitiveContains(query) ||
                note.participants.contains(where:{ $0.localizedCaseInsensitiveContains(query) }) ||
                model.meetingTeamParticipants(noteID:note.id).contains {
                    $0.displayName.localizedCaseInsensitiveContains(query) ||
                    $0.jobTitle.localizedCaseInsensitiveContains(query)
                } ||
                note.action_items.contains(where:{ $0.localizedCaseInsensitiveContains(query) }))
        }.sorted { lhs,rhs in
            if lhs.is_pinned != rhs.is_pinned { return lhs.is_pinned && !rhs.is_pinned }
            if lhs.position != rhs.position { return lhs.position < rhs.position }
            return lhs.id < rhs.id
        }
    }
    private var pinnedNotes:[ProjectNote] { filteredNotes.filter(\.is_pinned) }
    private var regularNotes:[ProjectNote] { filteredNotes.filter { !$0.is_pinned } }

    var body:some View {
        VStack(alignment:.leading,spacing:layout.scaled(16)) {
            notesToolbar
            if allNotes.isEmpty {
                PlannerCard {
                    VStack(spacing:layout.scaled(16)) {
                        EmptyState(
                            symbol:"note.text.badge.plus",
                            title:"Заметок пока нет",
                            text:"Сохраняй требования, решения, риски и итоги встреч прямо в контексте проекта."
                        )
                        Button { editor = ProjectNoteEditorItem(note:nil) } label: {
                            Label("Создать заметку",systemImage:"plus")
                        }
                        .buttonStyle(PlannerPrimaryStyle())
                        .disabled(mutationsBlocked)
                        .help(mutationDenialReason ?? "Создать заметку")
                        .accessibilityHint(mutationDenialReason ?? "Открывает редактор новой заметки")
                    }
                    .frame(maxWidth:.infinity)
                }
            } else if filteredNotes.isEmpty {
                PlannerCard {
                    VStack(spacing:layout.scaled(16)) {
                        EmptyState(
                            symbol:"line.3.horizontal.decrease.circle",
                            title:"Ничего не найдено",
                            text:"Измени запрос или сбрось фильтры — сами заметки остались в проекте."
                        )
                        Button("Сбросить фильтры") { resetFilters() }
                            .buttonStyle(PlannerSecondaryStyle())
                    }
                    .frame(maxWidth:.infinity)
                }
            } else {
                if !pinnedNotes.isEmpty {
                    notesSection(title:"Закреплённые",symbol:"pin.fill",notes:pinnedNotes,tint:.orange)
                }
                if !regularNotes.isEmpty {
                    notesSection(
                        title:pinnedNotes.isEmpty ? "Заметки проекта" : "Остальные заметки",
                        symbol:"note.text",notes:regularNotes,tint:model.projectTint(named:project)
                    )
                }
            }
        }
        .sheet(item:$editor) { item in
            ProjectNoteEditorSheet(project:project,item:item).environmentObject(model)
        }
        .confirmationDialog(
            noteToDelete.map { "Удалить навсегда «\($0.title)»?" } ?? "Удалить заметку навсегда?",
            isPresented:Binding(
                get:{ noteToDelete != nil },
                set:{ if !$0 { noteToDelete = nil } }
            ),
            titleVisibility:.visible
        ) {
            Button("Удалить навсегда",role:.destructive) {
                guard let note = noteToDelete else { return }
                noteToDelete = nil
                Task { await delete(note) }
            }
            .disabled(mutationsBlocked)
            Button("Отмена",role:.cancel) { noteToDelete = nil }
        } message: {
            Text("Отменить это действие нельзя. Для обычного хранения без удаления используй архив.")
        }
        .alert("Не удалось изменить заметку",isPresented:Binding(
            get:{ operationError != nil },set:{ if !$0 { operationError = nil } }
        )) { Button("Понятно",role:.cancel) {} } message: {
            Text(operationError ?? "Неизвестная ошибка.")
        }
        .onChange(of:stages.map(\.id)) { ids in
            if let selectedStageFilterID,selectedStageFilterID != 0,
               !ids.contains(selectedStageFilterID) {
                self.selectedStageFilterID = nil
            }
        }
        .onAppear(perform:openPendingSearchResult)
        .onChange(of:model.pendingProjectContentRoute) { _ in openPendingSearchResult() }
    }

    private var notesToolbar:some View {
        PlannerCard(padding:18) {
            VStack(alignment:.leading,spacing:layout.scaled(14)) {
                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.center,spacing:layout.scaled(14)) {
                        toolbarIdentity
                        Spacer(minLength:layout.scaled(16))
                        Button { editor = ProjectNoteEditorItem(note:nil) } label: {
                            Label("Новая заметка",systemImage:"plus")
                        }.buttonStyle(PlannerPrimaryStyle()).fixedSize().disabled(mutationsBlocked)
                            .help(mutationDenialReason ?? "Создать заметку")
                            .accessibilityHint(mutationDenialReason ?? "Открывает редактор новой заметки")
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        toolbarIdentity
                        Button { editor = ProjectNoteEditorItem(note:nil) } label: {
                            Label("Новая заметка",systemImage:"plus")
                        }.buttonStyle(PlannerPrimaryStyle()).disabled(mutationsBlocked)
                            .help(mutationDenialReason ?? "Создать заметку")
                            .accessibilityHint(mutationDenialReason ?? "Открывает редактор новой заметки")
                    }
                }
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:layout.scaled(10)) { searchField; filterControls }
                    VStack(alignment:.leading,spacing:layout.scaled(10)) { searchField; filterControls }
                }
            }
        }
    }

    private var toolbarIdentity:some View {
        HStack(spacing:layout.scaled(11)) {
            IconTile(symbol:"note.text",tint:model.projectTint(named:project),size:38)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text("Заметки проекта").plannerFont(size:16,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(notesSummary).plannerFont(size:10).foregroundStyle(.secondary)
            }
            if model.projectNotesPending(in:project) {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Сохраняю изменения заметок")
            }
        }
    }

    private var notesSummary:String {
        let active = allNotes.filter { $0.status != .archived }.count
        let archived = allNotes.count-active
        let pinned = allNotes.filter { $0.status != .archived && $0.is_pinned }.count
        var parts = ["\(active) \(projectNoteCountForm(active))"]
        if pinned > 0 { parts.append("закреплено \(pinned)") }
        if archived > 0 { parts.append("в архиве \(archived)") }
        return parts.joined(separator:" · ")
    }

    private var searchField:some View {
        HStack(spacing:layout.scaled(8)) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Найти в заметках",text:$search).textFieldStyle(.plain)
                .plannerFont(size:12).accessibilityLabel("Поиск по заметкам проекта")
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.tertiary)
                }.buttonStyle(.plain).accessibilityLabel("Очистить поиск")
            }
        }
        .padding(.horizontal,layout.scaled(11)).frame(minHeight:layout.scaled(38))
        .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(10)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(10)).strokeBorder(Color.primary.opacity(0.08)))
        .frame(minWidth:min(layout.scaled(280),max(180,availableWidth*0.34)),maxWidth:.infinity)
    }

    private var filterControls:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:layout.scaled(9)) { noteFilterPickers }
            VStack(alignment:.leading,spacing:layout.scaled(9)) { noteFilterPickers }
        }
    }

    @ViewBuilder private var noteFilterPickers:some View {
            Picker("Тип заметки",selection:$selectedFilter) {
                ForEach(ProjectNoteFilter.allCases) { filter in Text(filter.rawValue).tag(filter) }
            }
            .labelsHidden().frame(minWidth:layout.scaled(150))
            Picker("Состояние заметки",selection:$selectedStatusFilter) {
                ForEach(ProjectNoteStatusFilter.allCases) { filter in Text(filter.rawValue).tag(filter) }
            }
            .labelsHidden().frame(minWidth:layout.scaled(145))
            Picker("Этап",selection:$selectedStageFilterID) {
                Text("Все этапы").tag(Optional<Int64>.none)
                Text("Весь проект").tag(Optional<Int64>.some(0))
                ForEach(stages) { stage in Text(stage.name).tag(Optional(stage.id)) }
            }
            .labelsHidden().frame(minWidth:layout.scaled(170)).disabled(stages.isEmpty)
            if selectedFilter != .all || selectedStatusFilter != .current ||
                selectedStageFilterID != nil || !search.isEmpty {
                Button { resetFilters() } label: {
                    Image(systemName:"arrow.counterclockwise")
                        .frame(width:layout.scaled(34),height:layout.scaled(34))
                }.buttonStyle(.plain).help("Сбросить фильтры").accessibilityLabel("Сбросить фильтры")
            }
    }

    private func notesSection(title:String,symbol:String,notes:[ProjectNote],tint:Color) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(11)) {
            HStack(spacing:layout.scaled(8)) {
                Image(systemName:symbol).foregroundStyle(tint)
                Text(title).plannerFont(size:14,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text("\(notes.count)").plannerFont(size:10,weight:.semibold).foregroundStyle(tint)
                    .padding(.horizontal,layout.scaled(7)).padding(.vertical,layout.scaled(3))
                    .background(tint.opacity(0.10),in:Capsule())
            }.padding(.horizontal,layout.scaled(2))
            LazyVGrid(
                columns:[GridItem(.adaptive(minimum:layout.scaled(300),maximum:layout.scaled(480)),spacing:layout.scaled(14),alignment:.top)],
                alignment:.leading,spacing:layout.scaled(14)
            ) {
                ForEach(notes) { note in
                    ProjectNoteCard(
                        note:note,stage:stages.first(where:{ $0.id == note.stage_id }),
                        actionsDisabled:mutationsBlocked,unavailableReason:mutationDenialReason,
                        onEdit:{ editor = ProjectNoteEditorItem(note:note) },
                        onTogglePin:{ Task { await togglePin(note) } },
                        onToggleArchive:{ Task { await toggleArchive(note) } },
                        onDelete:{ noteToDelete = note }
                    )
                }
            }
        }
    }

    private var mutationsBlocked:Bool { !model.canEditProjectContent(project:project) }
    private var mutationDenialReason:String? {
        guard let record = model.projectRecord(named:project) else { return "Проект больше не найден." }
        if record.isArchived { return "Сначала восстанови проект из архива, затем изменяй заметки." }
        return model.authorizationReason(for:.editProjectContent,projectID:record.id)
    }
    private func matchesSelectedStage(_ note:ProjectNote) -> Bool {
        guard let selectedStageFilterID else { return true }
        return selectedStageFilterID == 0
            ? note.stage_id == nil
            : note.stage_id == selectedStageFilterID
    }
    private func resetFilters() {
        search = ""; selectedFilter = .all; selectedStatusFilter = .current; selectedStageFilterID = nil
    }
    private func openPendingSearchResult() {
        guard let route = model.pendingProjectContentRoute,
              route.projectName == project,route.destination == .notes,
              let noteID = route.entityID,let note = allNotes.first(where:{ $0.id == noteID }) else {
            return
        }
        search = ""
        selectedFilter = .all
        selectedStatusFilter = note.status == .archived ? .archived : .current
        selectedStageFilterID = nil
        editor = ProjectNoteEditorItem(note:note)
        model.pendingProjectContentRoute = nil
    }
    private func togglePin(_ note:ProjectNote) async {
        do { try await model.setProjectNotePinned(note,!note.is_pinned) }
        catch is CancellationError { return }
        catch { operationError = error.localizedDescription }
    }
    private func toggleArchive(_ note:ProjectNote) async {
        do { try await model.setProjectNoteArchived(note,note.status != .archived) }
        catch is CancellationError { return }
        catch { operationError = error.localizedDescription }
    }
    private func delete(_ note:ProjectNote) async {
        do { try await model.deleteProjectNote(note) }
        catch is CancellationError { return }
        catch { operationError = error.localizedDescription }
    }
}

private struct ProjectNoteCard:View {
    @EnvironmentObject private var model:AppModel
    @Environment(\.plannerLayout) private var layout
    let note:ProjectNote
    let stage:ProjectStage?
    let actionsDisabled:Bool
    let unavailableReason:String?
    let onEdit:()->Void
    let onTogglePin:()->Void
    let onToggleArchive:()->Void
    let onDelete:()->Void

    var body:some View {
        PlannerCard(padding:17) {
            VStack(alignment:.leading,spacing:layout.scaled(12)) {
                HStack(alignment:.top,spacing:layout.scaled(10)) {
                    IconTile(symbol:noteKindSymbol(note.kind),tint:noteKindTint(note.kind),size:34)
                    VStack(alignment:.leading,spacing:layout.scaled(5)) {
                        ViewThatFits(in:.horizontal) {
                            HStack(spacing:layout.scaled(6)) { noteBadges }
                            VStack(alignment:.leading,spacing:layout.scaled(5)) { noteBadges }
                        }
                        Button(action:onEdit) {
                            Text(note.title).plannerFont(size:15,weight:.semibold).foregroundStyle(.primary)
                                .multilineTextAlignment(.leading).lineLimit(3)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        .buttonStyle(.plain).help(note.title)
                        .accessibilityLabel("Открыть заметку \(note.title)")
                        .accessibilityHint("Открывает редактор заметки")
                    }
                    Spacer(minLength:layout.scaled(4))
                    Menu {
                        Button(actionsDisabled ? "Открыть" : "Изменить…",
                               systemImage:actionsDisabled ? "doc.text.magnifyingglass" : "pencil",action:onEdit)
                        Button(note.is_pinned ? "Открепить" : "Закрепить",
                               systemImage:note.is_pinned ? "pin.slash" : "pin",action:onTogglePin)
                            .disabled(actionsDisabled)
                        Divider()
                        Button(note.status == .archived ? "Восстановить" : "В архив",
                               systemImage:note.status == .archived ? "arrow.uturn.backward" : "archivebox",
                               action:onToggleArchive)
                            .disabled(actionsDisabled)
                        if note.status == .archived {
                            Divider()
                            Button("Удалить навсегда…",systemImage:"trash",role:.destructive,action:onDelete)
                                .disabled(actionsDisabled)
                        }
                    } label: {
                        Image(systemName:"ellipsis").frame(width:layout.scaled(28),height:layout.scaled(28))
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Действия с заметкой \(note.title)")
                        .help(unavailableReason ?? "Действия с заметкой")
                        .accessibilityHint(unavailableReason ?? "Открывает доступные действия с заметкой")
                }
                Button(action:onEdit) {
                    Text(note.body.isEmpty ? "Черновик без текста" : note.body)
                        .plannerFont(size:11)
                        .foregroundStyle(note.body.isEmpty ? .tertiary : .secondary)
                        .lineSpacing(layout.scaled(3)).lineLimit(4).multilineTextAlignment(.leading)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(note.body.isEmpty
                    ? "Черновик без текста"
                    : "Текст заметки: \(String(note.body.prefix(400)))")
                .accessibilityHint("Открывает редактор заметки")
                if hasStructuredSummary { structuredSummary }
                if !historySummary.isEmpty {
                    Label(historySummary,systemImage:"clock.arrow.circlepath")
                        .plannerFont(size:9,weight:.medium)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("planner.note.teamHistory.\(note.id)")
                }
                if !note.tags.isEmpty {
                    LazyVGrid(
                        columns:[GridItem(.adaptive(minimum:layout.scaled(58)),spacing:layout.scaled(5),alignment:.leading)],
                        alignment:.leading,spacing:layout.scaled(5)
                    ) {
                        ForEach(note.tags,id:\.self) { tag in
                            Text("#\(tag)").plannerFont(size:8,weight:.medium)
                                .padding(.horizontal,layout.scaled(7)).padding(.vertical,layout.scaled(4))
                                .foregroundStyle(noteKindTint(note.kind))
                                .background(noteKindTint(note.kind).opacity(0.08),in:Capsule())
                        }
                    }
                }
                Divider()
                HStack(spacing:layout.scaled(8)) {
                    if let stage {
                        Label(stage.name,systemImage:"square.stack.3d.up")
                            .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Label("Весь проект",systemImage:"folder")
                            .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary)
                    }
                    if !displayOwner.isEmpty {
                        Label(displayOwner,systemImage:"person")
                            .plannerFont(size:9,weight:.medium).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(projectNoteUpdatedLabel(note.updated_at))
                        .plannerFont(size:9).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .accessibilityElement(children:.contain)
    }

    @ViewBuilder private var noteBadges:some View {
        MetadataBadge(text:noteKindTitle(note.kind),color:noteKindTint(note.kind))
        MetadataBadge(text:noteStatusTitle(note.status),color:noteStatusTint(note.status))
        if note.is_pinned {
            Label("Закреплено",systemImage:"pin.fill")
                .plannerFont(size:9,weight:.semibold)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var structuredSummary:some View {
        VStack(alignment:.leading,spacing:layout.scaled(6)) {
            if !note.target_date.isEmpty {
                noteMetadataLine(symbol:"calendar",text:"Целевая дата: \(projectNoteDateLabel(note.target_date))",tint:.purple)
            }
            if note.kind == .risk {
                if note.risk_impact != .unspecified || note.risk_probability != .unspecified {
                    noteMetadataLine(
                        symbol:"exclamationmark.triangle",
                        text:"Влияние: \(riskLevelTitle(note.risk_impact)) · Вероятность: \(riskLevelTitle(note.risk_probability))",
                        tint:riskSummaryTint
                    )
                }
                if !note.mitigation.isEmpty {
                    noteMetadataLine(symbol:"shield",text:"Снижение: \(note.mitigation)",tint:.orange)
                }
            }
            if note.kind == .decision {
                if !note.decision_date.isEmpty {
                    noteMetadataLine(symbol:"calendar.badge.checkmark",text:"Решение: \(projectNoteDateLabel(note.decision_date))",tint:.green)
                }
                if !note.decision_rationale.isEmpty {
                    noteMetadataLine(symbol:"text.quote",text:note.decision_rationale,tint:.green)
                }
            }
            if note.kind == .meeting {
                if !note.occurred_date.isEmpty {
                    noteMetadataLine(symbol:"calendar",text:"Встреча: \(projectNoteDateLabel(note.occurred_date))",tint:.teal)
                }
                if !displayParticipants.isEmpty {
                    noteMetadataLine(symbol:"person.2",text:displayParticipants.joined(separator:", "),tint:.teal)
                }
                if !note.action_items.isEmpty {
                    noteMetadataLine(
                        symbol:"checklist",text:"Действия: \(note.action_items.count)",tint:.blue
                    )
                }
            }
        }
        .padding(layout.scaled(9)).frame(maxWidth:.infinity,alignment:.leading)
        .background(noteKindTint(note.kind).opacity(0.045),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
    }

    private func noteMetadataLine(symbol:String,text:String,tint:Color) -> some View {
        HStack(alignment:.top,spacing:layout.scaled(7)) {
            Image(systemName:symbol).plannerFont(size:9,weight:.semibold).foregroundStyle(tint)
                .frame(width:layout.scaled(13))
            Text(text).plannerFont(size:9).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength:0)
        }
    }

    private var hasStructuredSummary:Bool {
        !note.target_date.isEmpty ||
        (note.kind == .risk && (note.risk_impact != .unspecified || note.risk_probability != .unspecified || !note.mitigation.isEmpty)) ||
        (note.kind == .decision && (!note.decision_date.isEmpty || !note.decision_rationale.isEmpty)) ||
        (note.kind == .meeting && (!note.occurred_date.isEmpty || !displayParticipants.isEmpty || !note.action_items.isEmpty))
    }
    private var displayOwner:String {
        if let member = model.noteTeamOwner(noteID:note.id) {
            return member.isActive ? member.displayName : "\(member.displayName) (деактивирован)"
        }
        if model.hasTeamAssignmentHistory(
            targetKind:.note,targetID:note.id,responsibilities:[.noteOwner]
        ) { return "" }
        return note.owner
    }
    private var displayParticipants:[String] {
        let linked = model.meetingTeamParticipants(noteID:note.id).map {
            $0.isActive ? $0.displayName : "\($0.displayName) (деактивирован)"
        }
        if !linked.isEmpty { return linked }
        if model.hasTeamAssignmentHistory(
            targetKind:.note,targetID:note.id,responsibilities:[.meetingParticipant]
        ) { return [] }
        return note.participants
    }
    private var historySummary:String {
        var parts:[String] = []
        let owners = model.inactiveHistoricalTeamMembers(
            targetKind:.note,targetID:note.id,responsibilities:[.noteOwner]
        ).map { "\($0.displayName) (деактивирован)" }
        if !owners.isEmpty { parts.append("Ответственный ранее: \(owners.joined(separator:", "))") }
        let participants = model.inactiveHistoricalTeamMembers(
            targetKind:.note,targetID:note.id,responsibilities:[.meetingParticipant]
        ).map { "\($0.displayName) (деактивирован)" }
        if !participants.isEmpty {
            parts.append("Участники встречи ранее: \(participants.joined(separator:", "))")
        }
        return parts.joined(separator:" · ")
    }
    private var riskSummaryTint:Color {
        note.risk_impact == .critical || note.risk_probability == .critical ? .red : .orange
    }
}

struct ProjectNoteEditorItem:Identifiable {
    let id = UUID()
    let note:ProjectNote?
}

@MainActor private struct ProjectNoteEditorSheet:View {
    private enum Field:Hashable { case title,body,owner,tags,mitigation,rationale,participants,actions }

    @EnvironmentObject private var model:AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.plannerLayout) private var layout
    @ScaledMetric(relativeTo:.body) private var textAreaHeightScale:CGFloat = 1
    let project:String
    let item:ProjectNoteEditorItem

    @State private var input:ProjectNoteInput
    @State private var tagsText:String
    @State private var participantsText:String
    @State private var actionItemsText:String
    @State private var includesTargetDate:Bool
    @State private var targetDate:Date
    @State private var includesDecisionDate:Bool
    @State private var decisionDate:Date
    @State private var includesOccurredDate:Bool
    @State private var occurredDate:Date
    @State private var position:Int
    @State private var originalPosition:Int
    @State private var teamOwnerID:TeamEntityID?
    @State private var teamParticipantIDs:Set<TeamEntityID> = []
    @State private var didLoad = false
    @State private var saving = false
    @State private var error:String?
    @State private var confirmDiscard = false
    @State private var hasAttemptedSave = false
    @FocusState private var focusedField:Field?

    init(project:String,item:ProjectNoteEditorItem) {
        self.project = project
        self.item = item
        let initial = item.note?.input ?? ProjectNoteInput()
        _input = State(initialValue:initial)
        _tagsText = State(initialValue:initial.tags.joined(separator:", "))
        _participantsText = State(initialValue:initial.participants.joined(separator:", "))
        _actionItemsText = State(initialValue:initial.action_items.joined(separator:"\n"))
        _includesTargetDate = State(initialValue:!initial.target_date.isEmpty)
        _targetDate = State(initialValue:projectNoteDate(initial.target_date) ?? Date())
        _includesDecisionDate = State(initialValue:!initial.decision_date.isEmpty)
        _decisionDate = State(initialValue:projectNoteDate(initial.decision_date) ?? Date())
        _includesOccurredDate = State(initialValue:!initial.occurred_date.isEmpty)
        _occurredDate = State(initialValue:projectNoteDate(initial.occurred_date) ?? Date())
        _position = State(initialValue:0)
        _originalPosition = State(initialValue:0)
    }

    private var projectRecord:PlannerProject? { model.projectRecord(named:project) }
    private var authorizationReason:String? {
        guard let projectRecord else { return "Проект больше не найден." }
        if projectRecord.isArchived {
            return "Восстанови проект из архива, чтобы изменить заметку."
        }
        return model.authorizationReason(for:.editProjectContent,projectID:projectRecord.id)
    }
    private var assignmentAuthorizationReason:String? {
        guard let projectRecord else { return "Проект больше не найден." }
        return model.authorizationReason(for:.manageTaskAssignments,projectID:projectRecord.id)
    }
    private var isReadOnly:Bool { authorizationReason != nil }

    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            editorHeader
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:layout.scaled(16)) {
                    if isReadOnly { readOnlyNotice }
                    Group {
                        contentSection
                        workflowSection
                        kindSpecificSection
                        organizationSection
                    }
                    .disabled(saving || isReadOnly)
                    Label("Заметка хранится локально внутри проекта. Удаление выбранного этапа не удалит её — исчезнет только связь.",systemImage:"lock")
                        .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
                        .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                        .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                    if let error {
                        Label(error,systemImage:"exclamationmark.triangle.fill")
                            .plannerFont(size:10,weight:.medium).foregroundStyle(.red)
                            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.red.opacity(0.06),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
                            .textSelection(.enabled)
                            .accessibilityLabel("Ошибка: \(error)")
                    }
                    if !model.dataReady,model.startupError != nil {
                        Text("База перешла в режим восстановления. Текст заметки оставлен в редакторе: его можно скопировать перед закрытием.")
                            .plannerFont(size:10).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }.padding(layout.scaled(22))
            }
            Divider()
            editorFooter
        }
        .frame(
            width:min(layout.scaled(600),max(layout.scaled(540),layout.viewport.width-layout.scaled(80))),
            height:min(layout.scaled(620),max(layout.scaled(520),layout.viewport.height-layout.scaled(80)))
        )
        .onAppear {
            if !didLoad {
                let initial = item.note.flatMap(noteCohortIndex) ?? cohortNotes.count
                position = initial
                originalPosition = initial
                if let note = item.note {
                    teamOwnerID = model.noteTeamOwner(noteID:note.id)?.id
                    teamParticipantIDs = Set(model.meetingTeamParticipants(noteID:note.id).map(\.id))
                }
                didLoad = true
            }
            if !isReadOnly { focusedField = .title }
            model.updateProjectEditorDirty(hasUnsavedChanges,editorID:item.id)
        }
        .onChange(of:preparedInput) { _ in error = nil }
        .onChange(of:input.is_pinned) { _ in
            guard didLoad else { return }
            position = cohortNotes.count
        }
        .onChange(of:position) { _ in error = nil }
        .onChange(of:teamOwnerID) { _ in error = nil }
        .onChange(of:teamParticipantIDs) { _ in error = nil }
        .onChange(of:model.stages(in:project).map(\.id)) { ids in
            if let stageID = input.stage_id,!ids.contains(stageID) { input.stage_id = nil }
        }
        .onChange(of:hasUnsavedChanges) { dirty in
            model.updateProjectEditorDirty(dirty,editorID:item.id)
        }
        .onDisappear { model.projectEditorDidDisappear(editorID:item.id) }
        .interactiveDismissDisabled(!isReadOnly && (hasUnsavedChanges || saving))
        .onExitCommand(perform:requestDismiss)
        .confirmationDialog("Закрыть без сохранения?",isPresented:$confirmDiscard,titleVisibility:.visible) {
            Button("Сохранить") { save() }.disabled(!canSave)
            Button("Не сохранять",role:.destructive) { dismiss() }.disabled(saving)
            Button("Продолжить редактирование",role:.cancel) {}
        } message: { Text("Внесённые изменения заметки будут потеряны.") }
    }

    private var editorHeader:some View {
        HStack(spacing:layout.scaled(10)) {
            IconTile(symbol:isReadOnly ? "doc.text.magnifyingglass" : item.note == nil ? "note.text.badge.plus" : "square.and.pencil",
                     tint:noteKindTint(input.kind),size:38)
            VStack(alignment:.leading,spacing:layout.scaled(4)) {
                Text(isReadOnly ? "Просмотр заметки" : item.note == nil ? "Новая заметка" : "Изменить заметку")
                    .plannerFont(size:20,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(isReadOnly
                     ? "Содержание доступно в режиме просмотра без изменений."
                     : "Контекст проекта: требование, решение, риск или итог встречи.")
                    .plannerFont(size:10).foregroundStyle(.secondary)
            }
            Spacer()
            Button(action:requestDismiss) {
                Image(systemName:"xmark.circle.fill").plannerFont(size:19).foregroundStyle(.secondary)
            }.buttonStyle(.plain).disabled(saving).accessibilityLabel("Закрыть редактор")
        }.padding(layout.scaled(22))
    }

    private var readOnlyNotice:some View {
        Label("Режим просмотра: \(authorizationReason ?? "изменение заметки недоступно")",systemImage:"lock.fill")
            .plannerFont(size:10,weight:.medium).foregroundStyle(.orange)
            .padding(layout.scaled(11)).frame(maxWidth:.infinity,alignment:.leading)
            .background(Color.orange.opacity(0.07),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            .accessibilityLabel("Заметка доступна только для просмотра. \(authorizationReason ?? "Изменение недоступно")")
    }

    private var contentSection:some View {
        editorSection(symbol:"text.alignleft",title:"Содержание",tint:noteKindTint(input.kind)) {
            noteTextArea(
                title:"Заголовок",placeholder:"Например, Решение по авторизации",
                text:$input.title,limit:160,height:layout.scaled(52),field:.title,
                validation:visibleTitleValidation
            )
            noteTextArea(
                title:"Текст",placeholder:"Зафиксируй контекст, принятое решение и важные детали…",
                text:$input.body,limit:20_000,height:layout.scaled(150),field:.body,
                validation:visibleBodyValidation
            )
        }
    }

    private var projectTeamMembers:[TeamMember] { model.teamMembers(in:project) }
    private var accountableTeamMembers:[TeamMember] {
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
    private var inactiveTeamParticipants:[TeamMember] {
        teamParticipantIDs.compactMap { model.teamMember(id:$0) }.filter { !$0.isActive }.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }
    private var hasStructuredTeamContext:Bool {
        !projectTeamMembers.isEmpty || originalTeamOwnerID != nil || !originalTeamParticipantIDs.isEmpty
    }
    @ViewBuilder private var noteOwnerField:some View {
        if !hasStructuredTeamContext {
            TextField("Человек или команда",text:$input.owner)
                .textFieldStyle(.roundedBorder).focused($focusedField,equals:.owner)
        } else {
            VStack(alignment:.leading,spacing:layout.scaled(7)) {
                Picker("Владелец заметки",selection:$teamOwnerID) {
                    Text("Не назначен").tag(TeamEntityID?.none)
                    ForEach(accountableTeamMembers) { member in
                        Text(noteTeamMemberTitle(member)).tag(Optional(member.id))
                    }
                    if let inactiveTeamOwner {
                        Divider()
                        Text(noteTeamMemberTitle(inactiveTeamOwner))
                            .tag(Optional(inactiveTeamOwner.id))
                            .disabled(true)
                    }
                }
                .pickerStyle(.menu).labelsHidden().frame(maxWidth:.infinity,alignment:.leading)
                .disabled(assignmentAuthorizationReason != nil)
                .help(assignmentAuthorizationReason ?? "Назначить ответственного за заметку")
                .accessibilityHint(assignmentAuthorizationReason ?? "Выбирает ответственного из команды проекта")
                .accessibilityValue(teamOwnerID.flatMap { model.teamMember(id:$0) }
                    .map(noteTeamMemberTitle) ?? "Не назначен")
                .accessibilityIdentifier("planner.noteEditor.owner")
                if let inactiveTeamOwner {
                    InactiveTeamAssignmentNotice(
                        member:inactiveTeamOwner,role:"Ответственный за заметку",
                        identifier:"planner.noteEditor.owner.inactive.\(inactiveTeamOwner.id.storageValue)"
                    )
                }
            }
        }
    }
    private var noteParticipantsMenu:some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Menu {
                ForEach(projectTeamMembers) { member in
                    Button {
                        if teamParticipantIDs.contains(member.id) {
                            teamParticipantIDs.remove(member.id)
                        } else {
                            teamParticipantIDs.insert(member.id)
                        }
                    } label: {
                        Label(
                            noteTeamMemberTitle(member),
                            systemImage:teamParticipantIDs.contains(member.id)
                                ? "checkmark.circle.fill" : "circle"
                        )
                    }
                    .accessibilityValue(teamParticipantIDs.contains(member.id) ? "Выбрано" : "Не выбрано")
                    .accessibilityIdentifier("planner.noteEditor.participants.member.\(member.id.storageValue)")
                }
                if !inactiveTeamParticipants.isEmpty {
                    Divider()
                    ForEach(inactiveTeamParticipants) { member in
                        Label(noteTeamMemberTitle(member),systemImage:"archivebox")
                            .accessibilityLabel("\(member.displayName), деактивирован, только просмотр")
                    }
                }
            } label: {
                HStack {
                    Text(teamParticipantIDs.isEmpty
                         ? "Не выбраны" : "Выбрано: \(teamParticipantIDs.count)")
                        .plannerFont(size:11)
                    Spacer()
                    Image(systemName:"chevron.up.chevron.down")
                        .plannerFont(size:8,weight:.semibold).foregroundStyle(.secondary)
                }
                .padding(.horizontal,layout.scaled(10)).frame(minHeight:layout.scaled(32))
                .background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:layout.scaled(7)))
                .overlay(RoundedRectangle(cornerRadius:layout.scaled(7)).strokeBorder(Color.primary.opacity(0.1)))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .disabled(assignmentAuthorizationReason != nil)
            .help(assignmentAuthorizationReason ?? "Выбрать участников встречи")
            .accessibilityHint(assignmentAuthorizationReason ?? "Изменяет список участников встречи")
            .accessibilityLabel("Участники встречи")
            .accessibilityValue(noteParticipantAccessibilityValue)
            .accessibilityIdentifier("planner.noteEditor.participants")
            ForEach(inactiveTeamParticipants) { member in
                InactiveTeamAssignmentNotice(
                    member:member,role:"Участник встречи",
                    identifier:"planner.noteEditor.participants.inactive.\(member.id.storageValue)"
                )
            }
        }
    }
    private var noteParticipantAccessibilityValue:String {
        guard !teamParticipantIDs.isEmpty else { return "Не выбраны" }
        let names = teamParticipantIDs.compactMap { model.teamMember(id:$0) }
            .map(noteTeamMemberTitle).sorted()
        return names.isEmpty ? "Выбрано: \(teamParticipantIDs.count)" : names.joined(separator:", ")
    }
    private func noteTeamMemberTitle(_ member:TeamMember) -> String {
        var parts = [member.displayName]
        if !member.jobTitle.isEmpty { parts.append(member.jobTitle) }
        if !member.isActive { parts.append("деактивирован") }
        return parts.joined(separator:" · ")
    }

    private var workflowSection:some View {
        editorSection(symbol:"point.3.connected.trianglepath.dotted",title:"Рабочее состояние",tint:.blue) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(14)) {
                    FieldCaption("Состояние") {
                        Picker("Состояние заметки",selection:$input.status) {
                            ForEach(ProjectNoteStatus.allCases) { status in
                                Label(noteStatusTitle(status),systemImage:noteStatusSymbol(status)).tag(status)
                            }
                        }.labelsHidden().frame(maxWidth:.infinity)
                    }
                    FieldCaption("Ответственный") {
                        noteOwnerField
                    }
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    FieldCaption("Состояние") {
                        Picker("Состояние заметки",selection:$input.status) {
                            ForEach(ProjectNoteStatus.allCases) { status in
                                Label(noteStatusTitle(status),systemImage:noteStatusSymbol(status)).tag(status)
                            }
                        }.labelsHidden().frame(maxWidth:.infinity)
                    }
                    FieldCaption("Ответственный") {
                        noteOwnerField
                    }
                }
            }
            Text(noteStatusExplanation(input.status))
                .plannerFont(size:9).foregroundStyle(.secondary).lineSpacing(layout.scaled(2))
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(14)) {
                    dateField(title:"Целевая дата",enabled:$includesTargetDate,date:$targetDate)
                    FieldCaption("Метки") {
                        TextField("backend, release, auth",text:$tagsText)
                            .textFieldStyle(.roundedBorder).focused($focusedField,equals:.tags)
                    }
                }
                VStack(alignment:.leading,spacing:layout.scaled(12)) {
                    dateField(title:"Целевая дата",enabled:$includesTargetDate,date:$targetDate)
                    FieldCaption("Метки") {
                        TextField("backend, release, auth",text:$tagsText)
                            .textFieldStyle(.roundedBorder).focused($focusedField,equals:.tags)
                    }
                }
            }
            Text("До 12 меток через запятую. По ответственному и меткам работает поиск.")
                .plannerFont(size:9).foregroundStyle(.secondary)
            if let extendedValidationMessage {
                Label(extendedValidationMessage,systemImage:"exclamationmark.triangle.fill")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var kindSpecificSection:some View {
        switch input.kind {
        case .risk:
            editorSection(symbol:"exclamationmark.triangle",title:"Оценка риска",tint:.orange) {
                ViewThatFits(in:.horizontal) {
                    HStack(alignment:.top,spacing:layout.scaled(14)) {
                        riskPicker(title:"Влияние",selection:$input.risk_impact)
                        riskPicker(title:"Вероятность",selection:$input.risk_probability)
                    }
                    VStack(alignment:.leading,spacing:layout.scaled(12)) {
                        riskPicker(title:"Влияние",selection:$input.risk_impact)
                        riskPicker(title:"Вероятность",selection:$input.risk_probability)
                    }
                }
                noteTextArea(
                    title:"План снижения риска",placeholder:"Что уменьшит вероятность или влияние риска",
                    text:$input.mitigation,limit:4000,height:layout.scaled(105),field:.mitigation,validation:nil
                )
            }
        case .decision:
            editorSection(symbol:"checkmark.seal",title:"Карточка решения",tint:.green) {
                dateField(title:"Дата решения",enabled:$includesDecisionDate,date:$decisionDate)
                noteTextArea(
                    title:"Обоснование",placeholder:"Почему выбран этот вариант, какие альтернативы отклонены",
                    text:$input.decision_rationale,limit:4000,height:layout.scaled(110),field:.rationale,validation:nil
                )
            }
        case .meeting:
            editorSection(symbol:"person.2",title:"Итоги встречи",tint:.teal) {
                dateField(title:"Дата встречи",enabled:$includesOccurredDate,date:$occurredDate)
                FieldCaption("Участники") {
                    if !hasStructuredTeamContext {
                        TextField("Имена через запятую",text:$participantsText)
                            .textFieldStyle(.roundedBorder).focused($focusedField,equals:.participants)
                    } else {
                        noteParticipantsMenu
                    }
                }
                noteTextArea(
                    title:"Действия после встречи",placeholder:"Один пункт на строку",
                    text:$actionItemsText,limit:9000,height:layout.scaled(120),field:.actions,validation:nil
                )
            }
        case .requirement:
            editorSection(symbol:"list.clipboard",title:"Контроль требования",tint:.purple) {
                Text("Зафиксируй проверяемое условие в тексте, назначь ответственного и целевую дату. После согласования переведи требование в «Закрыто».")
                    .plannerFont(size:10).foregroundStyle(.secondary).lineSpacing(layout.scaled(3))
            }
        case .general:
            EmptyView()
        }
    }

    private func dateField(title:String,enabled:Binding<Bool>,date:Binding<Date>) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(7)) {
            Toggle(title,isOn:enabled).toggleStyle(.switch)
            DatePicker(title,selection:date,displayedComponents:.date)
                .labelsHidden().disabled(!enabled.wrappedValue)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private func riskPicker(title:String,selection:Binding<ProjectRiskLevel>) -> some View {
        FieldCaption(title) {
            Picker(title,selection:selection) {
                ForEach(ProjectRiskLevel.allCases) { level in
                    Text(riskLevelTitle(level)).tag(level)
                }
            }.labelsHidden().frame(maxWidth:.infinity)
        }
    }

    private var organizationSection:some View {
        editorSection(symbol:"slider.horizontal.3",title:"Организация",tint:.purple) {
            ViewThatFits(in:.horizontal) {
                HStack(alignment:.top,spacing:layout.scaled(14)) { kindField; stageField }
                VStack(alignment:.leading,spacing:layout.scaled(12)) { kindField; stageField }
            }
            FieldCaption("Положение в списке") {
                Picker("Положение заметки",selection:$position) {
                    ForEach(positionChoices,id:\.self) { value in
                        Text(positionTitle(value)).tag(value)
                    }
                }.labelsHidden().frame(maxWidth:.infinity)
                Text(input.is_pinned
                     ? "Порядок меняется только среди закреплённых заметок."
                     : "Порядок меняется только среди обычных заметок.")
                    .plannerFont(size:9).foregroundStyle(.secondary)
            }
            Toggle(isOn:$input.is_pinned) {
                VStack(alignment:.leading,spacing:layout.scaled(3)) {
                    Text("Закрепить заметку").plannerFont(size:12,weight:.medium)
                    Text("Она будет показана первой независимо от типа.")
                        .plannerFont(size:9).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .accessibilityLabel("Закрепить заметку")
            .accessibilityHint("Показывает заметку первой независимо от типа")
        }
    }

    private var kindField:some View {
        FieldCaption("Тип") {
            Picker("Тип заметки",selection:$input.kind) {
                ForEach(ProjectNoteKind.allCases) { kind in
                    Label(noteKindTitle(kind),systemImage:noteKindSymbol(kind)).tag(kind)
                }
            }.labelsHidden().frame(maxWidth:.infinity)
        }
    }

    private var stageField:some View {
        FieldCaption("Связанный этап") {
            Picker("Связанный этап",selection:$input.stage_id) {
                Text("Весь проект").tag(Optional<Int64>.none)
                ForEach(model.stages(in:project)) { stage in
                    Text(stage.name).tag(Optional(stage.id))
                }
            }.labelsHidden().frame(maxWidth:.infinity)
        }
    }

    private func editorSection<Content:View>(symbol:String,title:String,tint:Color,
                                              @ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:layout.scaled(13)) {
            HStack(spacing:layout.scaled(8)) {
                IconTile(symbol:symbol,tint:tint,size:29)
                Text(title).plannerFont(size:13,weight:.semibold)
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
        .padding(layout.scaled(14)).frame(maxWidth:.infinity,alignment:.leading)
        .background(Color.primary.opacity(0.025),in:RoundedRectangle(cornerRadius:layout.scaled(13)))
        .overlay(RoundedRectangle(cornerRadius:layout.scaled(13)).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func noteTextArea(title:String,placeholder:String,text:Binding<String>,limit:Int,
                              height:CGFloat,field:Field,validation:String?) -> some View {
        let count = text.wrappedValue.trimmingCharacters(in:.whitespacesAndNewlines).unicodeScalars.count
        return VStack(alignment:.leading,spacing:layout.scaled(6)) {
            HStack {
                Text(title).plannerFont(size:11).foregroundStyle(.secondary)
                Spacer()
                Text("\(count)/\(limit)").plannerFont(size:9,weight:.medium).monospacedDigit()
                    .foregroundStyle(count > limit ? Color.orange : Color.secondary)
            }
            ZStack(alignment:.topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(placeholder).plannerFont(size:12).foregroundStyle(.tertiary)
                        .padding(.horizontal,layout.scaled(8)).padding(.vertical,layout.scaled(8))
                        .allowsHitTesting(false)
                }
                TextEditor(text:text).plannerFont(size:12).scrollContentBackground(.hidden)
                    .padding(layout.scaled(4)).focused($focusedField,equals:field)
                    .accessibilityLabel(title)
            }
            .frame(
                maxWidth:.infinity,
                minHeight:height*textAreaHeightScale,
                maxHeight:height*textAreaHeightScale,
                alignment:.topLeading
            )
            .background(Color.primary.opacity(0.018),in:RoundedRectangle(cornerRadius:layout.scaled(9)))
            .overlay(RoundedRectangle(cornerRadius:layout.scaled(9)).strokeBorder(
                textAreaBorderColor(field:field,validation:validation),
                lineWidth:focusedField == field ? layout.scaled(2) : layout.scaled(1)
            ))
            if let validation {
                Label(validation,systemImage:"exclamationmark.circle")
                    .plannerFont(size:9,weight:.medium).foregroundStyle(.orange)
            }
        }
    }

    private func textAreaBorderColor(field:Field,validation:String?) -> Color {
        if validation != nil { return .orange.opacity(0.75) }
        if focusedField == field { return PlannerTheme.blue.opacity(0.65) }
        return Color.primary.opacity(0.11)
    }

    @ViewBuilder private var editorFooter:some View {
        if isReadOnly {
            HStack(spacing:layout.scaled(10)) {
                Label(authorizationReason ?? "Изменения отключены",systemImage:"lock.fill")
                    .plannerFont(size:10).foregroundStyle(.secondary)
                Spacer()
                Button("Закрыть",action:requestDismiss)
                    .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(layout.scaled(19))
        } else {
            ViewThatFits(in:.horizontal) {
                HStack(spacing:layout.scaled(10)) {
                    Text("Сохраняется только на этом Mac").plannerFont(size:10).foregroundStyle(.secondary)
                    Spacer()
                    actionButtons
                }
                VStack(alignment:.leading,spacing:layout.scaled(11)) {
                    Text("Сохраняется только на этом Mac").plannerFont(size:10).foregroundStyle(.secondary)
                    HStack { Spacer(); actionButtons }
                }
            }.padding(layout.scaled(19))
        }
    }

    private var actionButtons:some View {
        HStack(spacing:layout.scaled(8)) {
            Button(action:requestDismiss) {
                ZStack {
                    actionButtonSizingContent
                    Text("Отмена")
                }
                .lineLimit(1).fixedSize()
            }.buttonStyle(PlannerSecondaryStyle()).keyboardShortcut(.cancelAction).disabled(saving)
            Button(action:save) {
                ZStack {
                    actionButtonSizingContent
                    if saving {
                        savingLabel
                    } else { Text(saveTitle) }
                }.lineLimit(1).fixedSize()
            }
            .buttonStyle(PlannerPrimaryStyle()).keyboardShortcut("s",modifiers:.command)
            .disabled(!canSave)
            .help(saveAuthorizationReason ?? saveTitle)
            .accessibilityHint(saveAuthorizationReason ?? "Сохраняет заметку в проекте")
            .accessibilityLabel(saving ? "Сохраняю заметку" : saveTitle)
        }
    }

    private var actionButtonSizingContent:some View {
        ZStack { Text(saveTitle); savingLabel }.hidden()
    }
    private var savingLabel:some View {
        HStack(spacing:layout.scaled(6)) {
            ProgressView().controlSize(.small)
            Text("Сохраняю…")
        }
    }

    private var saveTitle:String { item.note == nil ? "Создать заметку" : "Сохранить заметку" }
    private var baseline:ProjectNoteInput {
        item.note?.input ?? ProjectNoteInput()
    }
    private var preparedInput:ProjectNoteInput {
        var value = input
        value.tags = commaSeparatedValues(tagsText)
        value.participants = commaSeparatedValues(participantsText)
        value.action_items = lineSeparatedValues(actionItemsText)
        value.target_date = includesTargetDate ? PlannerClock.day(targetDate) : ""
        value.decision_date = includesDecisionDate ? PlannerClock.day(decisionDate) : ""
        value.occurred_date = includesOccurredDate ? PlannerClock.day(occurredDate) : ""
        return value
    }
    private var hasUnsavedChanges:Bool {
        didLoad && (preparedInput != baseline || position != originalPosition ||
                    teamOwnerID != originalTeamOwnerID ||
                    teamParticipantIDs != originalTeamParticipantIDs)
    }
    private var teamAssignmentsChanged:Bool {
        teamOwnerID != originalTeamOwnerID || teamParticipantIDs != originalTeamParticipantIDs
    }
    private var requiresStructuredTeamSave:Bool {
        teamOwnerID != nil || !teamParticipantIDs.isEmpty || originalTeamOwnerID != nil ||
            !originalTeamParticipantIDs.isEmpty
    }
    private var saveAuthorizationReason:String? {
        authorizationReason ?? (teamAssignmentsChanged ? assignmentAuthorizationReason : nil)
    }
    private var originalTeamOwnerID:TeamEntityID? {
        item.note.flatMap { model.noteTeamOwner(noteID:$0.id)?.id }
    }
    private var originalTeamParticipantIDs:Set<TeamEntityID> {
        guard let note = item.note else { return [] }
        return Set(model.meetingTeamParticipants(noteID:note.id).map(\.id))
    }
    private var cohortNotes:[ProjectNote] {
        model.notes(in:project).filter {
            $0.id != item.note?.id && $0.is_pinned == input.is_pinned
        }
    }
    private var positionChoices:[Int] {
        Array(0...cohortNotes.count)
    }
    private func positionTitle(_ value:Int) -> String {
        if value == 0 { return "1. В начале списка" }
        if value == positionChoices.last { return "\(value+1). В конце списка" }
        return "\(value+1). Позиция в списке"
    }
    private func noteCohortIndex(_ note:ProjectNote) -> Int? {
        model.notes(in:project)
            .filter { $0.is_pinned == note.is_pinned }
            .firstIndex { $0.id == note.id }
    }
    private var storagePosition:Int {
        let all = model.notes(in:project).filter { $0.id != item.note?.id }
        let insertion = min(max(0,position),cohortNotes.count)
        if insertion < cohortNotes.count,
           let targetIndex = all.firstIndex(where:{ $0.id == cohortNotes[insertion].id }) {
            return targetIndex
        }
        if let last = cohortNotes.last,
           let lastIndex = all.firstIndex(where:{ $0.id == last.id }) {
            return lastIndex+1
        }
        return input.is_pinned ? 0 : all.count
    }
    private var titleValidation:String? {
        let value = input.title.trimmingCharacters(in:.whitespacesAndNewlines)
        if value.isEmpty { return "Укажи короткий заголовок." }
        if input.title.contains("\0") { return "Нулевой символ использовать нельзя." }
        if value.unicodeScalars.count > 160 { return "Заголовок слишком длинный." }
        return nil
    }
    private var bodyValidation:String? {
        let value = input.body.trimmingCharacters(in:.whitespacesAndNewlines)
        if value.isEmpty && input.status != .draft { return "Добавь текст заметки или сохрани её как черновик." }
        if input.body.contains("\0") { return "Нулевой символ использовать нельзя." }
        if value.unicodeScalars.count > 20_000 { return "Текст заметки слишком длинный." }
        return nil
    }
    private var visibleTitleValidation:String? {
        hasAttemptedSave || !input.title.isEmpty ? titleValidation : nil
    }
    private var visibleBodyValidation:String? {
        guard !(input.status == .draft && input.body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty) else {
            return nil
        }
        return hasAttemptedSave || !input.body.isEmpty ? bodyValidation : nil
    }
    private var extendedValidationMessage:String? {
        guard hasAttemptedSave || preparedInput != baseline else { return nil }
        do {
            _ = try preparedInput.validated()
            return nil
        } catch {
            if titleValidation != nil || bodyValidation != nil { return nil }
            return error.localizedDescription
        }
    }
    private var canSave:Bool {
        didLoad && !saving && saveAuthorizationReason == nil && model.canEditProjectContent(project:project) &&
            titleValidation == nil && bodyValidation == nil &&
            (try? preparedInput.validated()) != nil &&
            (item.note == nil || hasUnsavedChanges)
    }

    private func requestDismiss() {
        guard !saving else { return }
        if hasUnsavedChanges { confirmDiscard = true } else { dismiss() }
    }
    private func save() {
        guard !saving else { return }
        hasAttemptedSave = true
        do {
            if let saveAuthorizationReason {
                error = saveAuthorizationReason
                return
            }
            if let validation = titleValidation ?? bodyValidation {
                error = validation
                if titleValidation != nil { focusedField = .title }
                else { focusedField = .body }
                return
            }
            guard model.canEditProjectContent(project:project) else { return }
            let validated = try preparedInput.validated()
            let requestedPosition = storagePosition
            saving = true
            error = nil
            Task { @MainActor in
                defer { saving = false }
                do {
                    if requiresStructuredTeamSave {
                        _ = try await model.saveProjectNoteWithTeam(
                            in:project,note:item.note,input:validated,at:requestedPosition,
                            ownerID:teamOwnerID,
                            meetingParticipantIDs:teamParticipantIDs.sorted()
                        )
                    } else {
                        _ = try await model.saveProjectNote(
                            in:project,note:item.note,input:validated,at:requestedPosition
                        )
                    }
                    model.updateProjectEditorDirty(false,editorID:item.id)
                    dismiss()
                } catch is CancellationError {
                    self.error = "Сохранение отменено из-за изменения хранилища. Введённый текст оставлен в редакторе."
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func commaSeparatedValues(_ text:String) -> [String] {
        text.components(separatedBy:CharacterSet(charactersIn:",;\n"))
            .map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
    private func lineSeparatedValues(_ text:String) -> [String] {
        text.components(separatedBy:.newlines)
            .map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

private func noteKindTitle(_ kind:ProjectNoteKind) -> String {
    switch kind {
    case .general:return "Заметка"
    case .requirement:return "Требование"
    case .decision:return "Решение"
    case .risk:return "Риск"
    case .meeting:return "Встреча"
    }
}

private func noteKindSymbol(_ kind:ProjectNoteKind) -> String {
    switch kind {
    case .general:return "note.text"
    case .requirement:return "list.clipboard"
    case .decision:return "checkmark.seal"
    case .risk:return "exclamationmark.triangle"
    case .meeting:return "person.2"
    }
}

private func noteKindTint(_ kind:ProjectNoteKind) -> Color {
    switch kind {
    case .general:return .blue
    case .requirement:return .purple
    case .decision:return .green
    case .risk:return .orange
    case .meeting:return .teal
    }
}

private func noteStatusTitle(_ status:ProjectNoteStatus) -> String {
    switch status {
    case .draft:return "Черновик"
    case .active:return "В работе"
    case .resolved:return "Закрыто"
    case .archived:return "В архиве"
    }
}

private func noteStatusSymbol(_ status:ProjectNoteStatus) -> String {
    switch status {
    case .draft:return "doc.badge.ellipsis"
    case .active:return "circle.dotted"
    case .resolved:return "checkmark.circle.fill"
    case .archived:return "archivebox.fill"
    }
}

private func noteStatusTint(_ status:ProjectNoteStatus) -> Color {
    switch status {
    case .draft:return .purple
    case .active:return .blue
    case .resolved:return .green
    case .archived:return .gray
    }
}

private func noteStatusExplanation(_ status:ProjectNoteStatus) -> String {
    switch status {
    case .draft:return "Черновик можно сохранить без основного текста и дописать позже."
    case .active:return "Актуальный материал, который используется в текущей работе над проектом."
    case .resolved:return "Вопрос закрыт или решение принято; запись остаётся в рабочих заметках."
    case .archived:return "Запись скрыта из актуального списка, но её можно восстановить без потери данных."
    }
}

private func riskLevelTitle(_ level:ProjectRiskLevel) -> String {
    switch level {
    case .unspecified:return "Не указано"
    case .low:return "Низкий"
    case .medium:return "Средний"
    case .high:return "Высокий"
    case .critical:return "Критический"
    }
}

private func projectNoteDate(_ value:String) -> Date? {
    PlannerClock.date(value)
}

private func projectNoteDateLabel(_ value:String) -> String {
    guard let date = projectNoteDate(value) else { return value.isEmpty ? "Не указана" : value }
    return PlannerTheme.dateLabel(date,format:"d MMM yyyy")
}

private func projectNoteCountForm(_ count:Int) -> String {
    let value = abs(count) % 100
    if (11...14).contains(value) { return "заметок" }
    switch value % 10 {
    case 1:return "заметка"
    case 2...4:return "заметки"
    default:return "заметок"
    }
}

private func projectNoteUpdatedLabel(_ timestamp:String) -> String {
    guard let date = PlannerClock.timestampDate(timestamp) else { return "Дата не указана" }
    if Calendar.current.isDateInToday(date) {
        return "Сегодня, \(PlannerTheme.dateLabel(date,format:"HH:mm"))"
    }
    return PlannerTheme.dateLabel(date,format:"d MMM yyyy")
}
