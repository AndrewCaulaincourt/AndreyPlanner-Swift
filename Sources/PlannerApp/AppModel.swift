import SwiftUI
import AppKit
import UniformTypeIdentifiers
#if canImport(PlannerCore)
import PlannerCore
#endif

enum PlannerPage:String,CaseIterable,Identifiable {
    case today, tasks, assistant
    var id:String { rawValue }
    var title:String { switch self { case .today:return "Сегодня"; case .tasks:return "Задачи"; case .assistant:return "Помощник" } }
    var symbol:String { switch self { case .today:return "calendar"; case .tasks:return "checklist"; case .assistant:return "sparkles" } }
    var tint:Color { switch self { case .today:return .blue; case .tasks:return .orange; case .assistant:return .purple } }
}
struct TaskEditorItem:Identifiable {
    let id = UUID()
    var taskID:Int64? = nil
    var draftID:Int64? = nil
    var input = TaskInput()
    var title:String { draftID != nil ? "Проверить черновик" : taskID != nil ? "Изменить задачу" : "Новая задача" }
}
struct AppAlert:Identifiable { let id = UUID(); var message:String }

struct StoreSnapshot:Sendable {
    let tasks:[PlannerTask]
    let messages:[ChatMessage]
    let plan:DayPlan?
}
private struct OpenedStore:Sendable {
    let store:PlannerStore
    let backupURL:URL?
    let snapshot:StoreSnapshot?
    let snapshotError:String?
}
private struct ChatStart:Sendable {
    let history:[ChatMessage]
    let tasks:[PlannerTask]
}

enum PlannerTerminationDecision:Equatable,Sendable {
    case terminateImmediately
    case requestConfirmation
}

struct PlannerTerminationState:Equatable,Sendable {
    var hasUnsavedTaskEditorChanges = false
    var hasUnsentChatText = false
    var isOpeningStore = false
    var isSavingTask = false
    var isSavingPlan = false
    var isChatBusy = false
    var hasPendingStoreMutation = false
    var hasPendingFileOperation = false

    var decision:PlannerTerminationDecision {
        hasUnsavedTaskEditorChanges || hasUnsentChatText || isOpeningStore || isSavingTask ||
            isSavingPlan || isChatBusy || hasPendingStoreMutation || hasPendingFileOperation
            ? .requestConfirmation : .terminateImmediately
    }
    var warningText:String {
        var reasons:[String] = []
        if hasUnsavedTaskEditorChanges { reasons.append("В редакторе задачи есть несохранённые изменения.") }
        if hasUnsentChatText { reasons.append("В поле сообщения остался неотправленный текст.") }
        if isOpeningStore { reasons.append("Проверка локальных данных ещё не завершена.") }
        if isSavingTask || isSavingPlan || hasPendingStoreMutation {
            reasons.append("Изменение локальных данных ещё сохраняется.")
        }
        if isChatBusy { reasons.append("Локальный помощник ещё готовит ответ.") }
        if hasPendingFileOperation { reasons.append("Экспорт или резервная копия ещё создаётся.") }
        reasons.append("Если выйти сейчас, незавершённый ввод или результат операции может не сохраниться.")
        return reasons.joined(separator:"\n")
    }
}

struct AppModelClient:Sendable {
    typealias Health = @Sendable () async -> ModelHealth
    typealias Chat = @Sendable (_ message:String,_ history:[ChatMessage],_ tasks:[PlannerTask],_ day:String,_ time:String) async throws -> ModelReply
    let health:Health
    let chat:Chat
    static func live(_ client:OllamaClient = OllamaClient()) -> AppModelClient {
        AppModelClient(
            health:{ await client.health() },
            chat:{ message,history,tasks,day,time in
                try await client.chat(message:message,history:history,tasks:tasks,day:day,time:time)
            }
        )
    }
}

typealias AppStoreFactory = @Sendable (URL) throws -> PlannerStore
typealias AppSnapshotLoader = @Sendable (PlannerStore,String) throws -> StoreSnapshot

private func isPersistentStoreFailure(_ error:Error) -> Bool {
    if error is CancellationError { return false }
    guard let plannerError = error as? PlannerError else { return true }
    if case .storage = plannerError { return true }
    return false
}

private actor StoreWorker {
    private var activeSession = 0
    private var writesAllowed = false

    func beginSession(_ session:Int) {
        guard session > activeSession else { return }
        activeSession = session
        writesAllowed = false
    }
    private func requireSession(_ session:Int) throws {
        guard session == activeSession else { throw CancellationError() }
    }
    func open(session:Int,url:URL,day:String,factory:AppStoreFactory,loader:AppSnapshotLoader) throws -> OpenedStore {
        try requireSession(session)
        try Task.checkCancellation()
        do {
            let candidate = try factory(url)
            do {
                let snapshot = try loader(candidate,day)
                try Task.checkCancellation()
                try requireSession(session)
                writesAllowed = true
                return OpenedStore(store:candidate,backupURL:candidate.initialBackupURL,snapshot:snapshot,snapshotError:nil)
            } catch is CancellationError {
                if session == activeSession { writesAllowed = false }
                throw CancellationError()
            } catch {
                try requireSession(session)
                writesAllowed = false
                return OpenedStore(store:candidate,backupURL:candidate.initialBackupURL,
                                   snapshot:nil,snapshotError:error.localizedDescription)
            }
        } catch {
            if session == activeSession { writesAllowed = false }
            throw error
        }
    }
    func reload(session:Int,_ operation:@Sendable () throws -> StoreSnapshot) throws -> StoreSnapshot {
        try requireSession(session)
        guard writesAllowed else {
            throw PlannerError.storage("Для выхода из режима восстановления нужно полностью переоткрыть базу.")
        }
        do {
            try Task.checkCancellation()
            let snapshot = try operation()
            try Task.checkCancellation()
            try requireSession(session)
            return snapshot
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if session == activeSession { writesAllowed = false }
            throw error
        }
    }
    func read<T:Sendable>(session:Int,_ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        try Task.checkCancellation()
        return try operation()
    }
    func write<T:Sendable>(session:Int,_ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        guard writesAllowed else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        try Task.checkCancellation()
        do { return try operation() }
        catch {
            if session == activeSession, isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
    func writeEvenIfCancelled<T:Sendable>(session:Int,_ operation:@Sendable () throws -> T) throws -> T {
        try requireSession(session)
        guard writesAllowed else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        do { return try operation() }
        catch {
            if session == activeSession, isPersistentStoreFailure(error) { writesAllowed = false }
            throw error
        }
    }
}

@MainActor final class AppModel:ObservableObject {
    @Published var page:PlannerPage = .today
    @Published var tasks:[PlannerTask] = []
    @Published var messages:[ChatMessage] = []
    @Published var plan:DayPlan?
    @Published var selectedDate = Date()
    @Published var planSettings:PlanSettings
    @Published var taskStatus = "todo"
    @Published var projectFilter = ""
    @Published var search = ""
    @Published var editor:TaskEditorItem?
    @Published var showSettings = false
    @Published var alert:AppAlert?
    @Published var startupError:String?
    @Published var toast:String?
    @Published var health = ModelHealth()
    @Published var checkingHealth = false
    @Published var isChatBusy = false
    @Published var composer = ""
    @Published var backupPath:String?
    @Published private(set) var store:PlannerStore?
    @Published private(set) var isOpeningStore = true
    @Published private(set) var isReloading = false
    @Published private(set) var isSavingTask = false
    @Published private(set) var isSavingPlan = false
    @Published private(set) var hasUnsavedTaskEditorChanges = false
    @Published private(set) var pendingStoreMutations = 0
    @Published private(set) var pendingFileOperations = 0
    private let storeURL:URL
    private let storeFactory:AppStoreFactory
    private let snapshotLoader:AppSnapshotLoader
    private let client:AppModelClient
    private let storeWorker = StoreWorker()
    private var generation:Task<Void,Never>?
    private var toastTask:Task<Void,Never>?
    private var openTask:Task<Void,Never>?
    private var reloadTask:Task<Void,Never>?
    private var openRequest = 0
    private var reloadRequest = 0
    private var storeSession = 0
    private var dirtyTaskEditorID:UUID?
    init(storeURL:URL = PlannerStore.defaultURL,
         client:AppModelClient = .live(),
         storeFactory:@escaping AppStoreFactory = { try PlannerStore(url:$0) },
         snapshotLoader:@escaping AppSnapshotLoader = { try AppModel.loadSnapshot(from:$0,day:$1) },
         automaticallyOpen:Bool = true) {
        self.storeURL = storeURL
        self.client = client
        self.storeFactory = storeFactory
        self.snapshotLoader = snapshotLoader
        let now = Date()
        let start = min(((Calendar.current.component(.hour,from:now)*60+Calendar.current.component(.minute,from:now)+14)/15)*15,1320)
        planSettings = PlanSettings(day:PlannerClock.day(now),start:Validation.hhmm(start),end:Validation.hhmm(min(start+120,1439)))
        isOpeningStore = automaticallyOpen
        if automaticallyOpen { openStore() }
    }
    var selectedDay:String { PlannerClock.day(selectedDate) }
    var activeTasks:[PlannerTask] { tasks.filter{$0.status == "todo"} }
    var projects:[String] { Array(Set(tasks.map(\.project))).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    var activeProjects:[String] { Array(Set(activeTasks.map(\.project))).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    var filteredTasks:[PlannerTask] {
        tasks.filter { t in
            t.status == taskStatus && (projectFilter.isEmpty || t.project == projectFilter) &&
            (search.isEmpty || [t.title,t.project,t.result].contains{$0.localizedCaseInsensitiveContains(search)})
        }
    }
    var completedForSelectedDay:Int {
        tasks.filter { t in
            guard t.status == "done", let s = t.completed_at, let d = PlannerClock.timestampDate(s) else { return false }
            return Calendar.current.isDate(d,inSameDayAs:selectedDate)
        }.count
    }
    var overdue:[PlannerTask] { activeTasks.filter{ !$0.due_date.isEmpty && $0.due_date < selectedDay } }
    var dueSelectedDay:[PlannerTask] { activeTasks.filter{$0.due_date == selectedDay} }
    var remaining:[RemainingWork] { (plan?.remaining ?? []).filter { r in activeTasks.contains{$0.id == r.task_id} } }
    var databaseURL:URL { storeURL }
    var dataDirectory:URL { storeURL.deletingLastPathComponent() }
    var dataReady:Bool { store != nil && startupError == nil && !isOpeningStore && !isReloading }
    var terminationState:PlannerTerminationState {
        PlannerTerminationState(
            // Keep termination fail-safe even if SwiftUI has not delivered the
            // editor's latest dirty-state callback yet. An open editor is cheap
            // to confirm; losing its local state is not.
            hasUnsavedTaskEditorChanges:hasUnsavedTaskEditorChanges || editor != nil,
            hasUnsentChatText:!composer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
            isOpeningStore:isOpeningStore,
            isSavingTask:isSavingTask,
            isSavingPlan:isSavingPlan,
            isChatBusy:isChatBusy,
            hasPendingStoreMutation:pendingStoreMutations > 0,
            hasPendingFileOperation:pendingFileOperations > 0
        )
    }
    func updateTaskEditorDirty(_ dirty:Bool,editorID:UUID) {
        if dirty {
            dirtyTaskEditorID = editorID
            hasUnsavedTaskEditorChanges = true
        } else if dirtyTaskEditorID == editorID {
            dirtyTaskEditorID = nil
            hasUnsavedTaskEditorChanges = false
        }
    }
    func taskEditorDidDisappear(editorID:UUID) {
        guard dirtyTaskEditorID == editorID else { return }
        dirtyTaskEditorID = nil
        hasUnsavedTaskEditorChanges = false
    }
    func showTasks() {
        projectFilter = ""
        search = ""
        taskStatus = "todo"
        page = .tasks
    }
    func showTaskSearch() {
        showTasks()
        Task { @MainActor in
            await Task.yield()
            NotificationCenter.default.post(name:.focusTaskSearch,object:nil)
        }
    }
    func openStore() {
        openRequest += 1
        storeSession += 1
        let request = openRequest, session = storeSession, day = selectedDay, url = storeURL
        let factory = storeFactory, loader = snapshotLoader
        openTask?.cancel(); reloadTask?.cancel(); generation?.cancel(); reloadRequest += 1
        isOpeningStore = true; isReloading = false; startupError = nil
        openTask = Task { [weak self] in
            do {
                guard let worker = self?.storeWorker else { return }
                await worker.beginSession(session)
                let opened = try await worker.open(session:session,url:url,day:day,factory:factory,loader:loader)
                try Task.checkCancellation()
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.isOpeningStore = false
                self.store = opened.store
                self.backupPath = opened.backupURL?.path
                if let snapshot = opened.snapshot {
                    self.startupError = nil
                    if self.selectedDay == day { self.apply(snapshot,day:day,resetForm:true) }
                    else { try self.reload(resetForm:true) }
                    await self.checkHealth()
                } else {
                    self.enterRecovery(opened.snapshotError ?? "Не удалось прочитать содержимое базы.",store:opened.store)
                }
            } catch is CancellationError {
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.isOpeningStore = false; self.store = nil
                self.startupError = "Открытие локальных данных отменено."
            } catch {
                guard let self, self.openRequest == request, self.storeSession == session else { return }
                self.isOpeningStore = false; self.store = nil; self.backupPath = nil
                self.tasks = []; self.messages = []; self.plan = nil
                self.startupError = error.localizedDescription
            }
        }
    }
    func reload(resetForm:Bool = false) throws {
        guard let store else { throw PlannerError.storage("База не открыта. Проверь сообщение при запуске.") }
        guard startupError == nil else {
            throw PlannerError.storage("Для выхода из режима восстановления нажми «Повторить»: база будет полностью проверена и переоткрыта.")
        }
        reloadRequest += 1
        let request = reloadRequest, session = storeSession, day = selectedDay, loader = snapshotLoader
        reloadTask?.cancel()
        isReloading = true
        reloadTask = Task { [weak self] in
            do {
                guard let worker = self?.storeWorker else { return }
                let snapshot = try await worker.reload(session:session) {
                    try loader(store,day)
                }
                try Task.checkCancellation()
                guard let self, self.reloadRequest == request,
                      self.storeSession == session, self.store === store, self.selectedDay == day else { return }
                self.apply(snapshot,day:day,resetForm:resetForm)
                self.startupError = nil; self.isReloading = false; self.reloadTask = nil
            } catch is CancellationError {
                guard let self, self.reloadRequest == request,
                      self.storeSession == session, self.store === store else { return }
                self.isReloading = false; self.reloadTask = nil
            } catch {
                guard let self, self.reloadRequest == request,
                      self.storeSession == session, self.store === store else { return }
                self.enterRecovery(error.localizedDescription,store:store)
            }
        }
    }
    nonisolated static func loadSnapshot(from store:PlannerStore,day:String) throws -> StoreSnapshot {
        let tasks = try store.tasks(includeArchived:true)
        try Task.checkCancellation()
        let messages = try store.messages()
        try Task.checkCancellation()
        return StoreSnapshot(tasks:tasks,messages:messages,plan:try store.plan(day:day))
    }
    private func enterRecovery(_ message:String,store:PlannerStore) {
        generation?.cancel()
        reloadTask?.cancel()
        reloadRequest += 1
        self.store = store
        tasks = []; messages = []; plan = nil
        startupError = message
        isOpeningStore = false; isReloading = false
        reloadTask = nil
    }
    @discardableResult private func enterRecoveryIfNeeded(_ error:Error,store:PlannerStore,session:Int) -> Bool {
        guard storeSession == session, self.store === store, isPersistentStoreFailure(error) else { return false }
        enterRecovery(error.localizedDescription,store:store)
        return true
    }
    private func apply(_ snapshot:StoreSnapshot,day:String,resetForm:Bool) {
        tasks = snapshot.tasks; messages = snapshot.messages; plan = snapshot.plan
        if resetForm, let plan = snapshot.plan { planSettings = plan.settings }
        planSettings.day = day
        if !projectFilter.isEmpty && !projects.contains(projectFilter) { projectFilter = "" }
    }
    func selectDate(_ date:Date) {
        selectedDate = date
        plan = nil
        planSettings.day = selectedDay
        perform { try reload(resetForm:true) }
    }
    func shiftDate(_ days:Int) {
        if let date = Calendar.current.date(byAdding:.day,value:days,to:selectedDate) { selectDate(date) }
    }
    func perform(_ body:() throws -> Void) {
        do { try body() } catch { alert = AppAlert(message:error.localizedDescription) }
    }
    func notify(_ message:String) {
        toastTask?.cancel(); toast = message
        NSAccessibility.post(element:NSApp as Any,notification:.announcementRequested,
                             userInfo:[.announcement:message,.priority:NSAccessibilityPriorityLevel.medium.rawValue])
        toastTask = Task {
            do { try await Task.sleep(nanoseconds:4_500_000_000) } catch { return }
            toast = nil
        }
    }
    func newTask() {
        guard dataReady else { return }
        editor = TaskEditorItem(input:TaskInput(project:projectFilter.isEmpty ? "Личное" : projectFilter))
    }
    func edit(_ task:PlannerTask) {
        guard dataReady else { return }
        editor = TaskEditorItem(taskID:task.id,input:task.input)
    }
    func review(_ draft:Draft) {
        guard dataReady else { return }
        editor = TaskEditorItem(draftID:draft.id,input:draft.task)
    }
    func save(_ input:TaskInput,editor item:TaskEditorItem) async throws {
        guard dataReady, let store else { throw PlannerError.storage("Данные сейчас доступны только для восстановления.") }
        let session = storeSession
        guard !isSavingTask else { return }
        isSavingTask = true
        defer { isSavingTask = false }
        do {
            try await storeWorker.write(session:session) {
                if let id = item.taskID { try store.updateTask(id:id,input:input) }
                else { try store.addTask(input,draftID:item.draftID) }
            }
        } catch {
            _ = enterRecoveryIfNeeded(error,store:store,session:session)
            throw error
        }
        guard self.storeSession == session, self.store === store else {
            throw PlannerError.storage("Хранилище было переоткрыто. Обнови данные и проверь задачу.")
        }
        if item.taskID == nil {
            taskStatus = "todo"
            projectFilter = ""
            search = ""
        }
        editor = nil
        do { try reload() } catch { alert = AppAlert(message:"Задача сохранена, но обновить экран не удалось: \(error.localizedDescription)") }
        notify("Задача сохранена на этом Mac")
    }
    private func mutate(_ operation:@escaping @Sendable (PlannerStore) throws -> Void,successMessage:String? = nil) {
        guard dataReady, let store else { alert = AppAlert(message:"Данные сейчас доступны только для восстановления."); return }
        let session = storeSession
        pendingStoreMutations += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.pendingStoreMutations -= 1 }
            do {
                try await self.storeWorker.write(session:session) { try operation(store) }
                guard self.storeSession == session, self.store === store else { return }
                try self.reload()
                if let successMessage { self.notify(successMessage) }
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session, self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    func toggle(_ task:PlannerTask) {
        mutate({ store in
            try store.setStatus(id:task.id,status:task.status == "done" ? "todo" : "done")
        },successMessage:task.status == "done" ? "Задача снова в работе" : "Готово. Результат отмечен")
    }
    func archive(_ task:PlannerTask) {
        mutate({ try $0.setStatus(id:task.id,status:"archived") },
               successMessage:"Задача убрана. Запись сохранена в базе и экспорте")
    }
    func restore(_ task:PlannerTask) {
        mutate({ try $0.setStatus(id:task.id,status:"todo") },successMessage:"Задача возвращена в работу")
    }
    func discard(_ draft:Draft) {
        mutate { try $0.discardDraft(id:draft.id) }
    }
    func savePlan() {
        guard dataReady, !isSavingPlan, let store else { return }
        var proposedSettings = planSettings; proposedSettings.day = selectedDay
        let settings = proposedSettings
        let day = settings.day
        let session = storeSession
        isSavingPlan = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPlan = false }
            do {
                let saved = try await self.storeWorker.write(session:session) { try store.savePlan(settings) }
                guard self.storeSession == session, self.store === store else { return }
                if self.selectedDay == day {
                    self.plan = saved; self.planSettings = saved.settings
                }
                self.notify("План дня сохранён")
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session, self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    func clearPlan() {
        guard dataReady, !isSavingPlan, let store else { return }
        let day = selectedDay, session = storeSession
        isSavingPlan = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPlan = false }
            do {
                try await self.storeWorker.write(session:session) { try store.deletePlan(day:day) }
                guard self.storeSession == session, self.store === store else { return }
                if self.selectedDay == day { self.plan = nil }
                self.notify("План очищен. Задачи остались")
            } catch is CancellationError {
                return
            } catch {
                guard self.storeSession == session, self.store === store else { return }
                if !self.enterRecoveryIfNeeded(error,store:store,session:session) {
                    self.alert = AppAlert(message:error.localizedDescription)
                }
            }
        }
    }
    func checkHealth() async {
        guard !checkingHealth else { return }
        checkingHealth = true; health = await client.health(); checkingHealth = false
    }
    func openOllama() {
        let paths = ["/Applications/Ollama.app",FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ollama.app").path]
        guard let path = paths.first(where:{FileManager.default.fileExists(atPath:$0)}) else {
            alert = AppAlert(message:"Ollama не найдена в папке приложений. Открой установленную Ollama вручную. Программа не устанавливает и не скачивает модели автоматически.")
            return
        }
        NSWorkspace.shared.openApplication(at:URL(fileURLWithPath:path),configuration:NSWorkspace.OpenConfiguration()) { _,error in
            if let error { Task { @MainActor in self.alert = AppAlert(message:error.localizedDescription) } }
        }
    }
    func sendMessage() {
        guard dataReady, !isChatBusy, let store else { return }
        let session = storeSession
        let message = composer.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        do {
            _ = try Validation.text(message,name:"Сообщение",limit:4000,required:true)
            composer = ""; isChatBusy = true
            generation = Task { [weak self] in
                guard let self else { return }
                var userMessageStored = false
                var databaseOperation = true
                defer { self.isChatBusy = false; self.generation = nil }
                do {
                    let start = try await self.storeWorker.write(session:session) {
                        let history = try store.messages(limit:8)
                        let currentTasks = try store.tasks()
                        try store.addMessage(role:"user",content:message)
                        return ChatStart(history:history,tasks:currentTasks)
                    }
                    userMessageStored = true
                    databaseOperation = false
                    try Task.checkCancellation()
                    try self.reload()
                    let answer = try await self.client.chat(message,start.history,start.tasks,
                                                            PlannerClock.day(),PlannerClock.time())
                    try Task.checkCancellation()
                    databaseOperation = true
                    _ = try await self.storeWorker.write(session:session) {
                        try store.addMessage(role:"assistant",content:answer.reply,drafts:answer.tasks)
                    }
                    databaseOperation = false
                } catch {
                    if !userMessageStored { self.restoreComposer(message) }
                    guard self.storeSession == session, self.store === store else { return }
                    if databaseOperation, self.enterRecoveryIfNeeded(error,store:store,session:session) { return }
                    if userMessageStored {
                        let text = error is CancellationError ? "Запрос отменён. Сообщение сохранено; новых черновиков не добавлено." : error.localizedDescription
                        do {
                            _ = try await self.storeWorker.writeEvenIfCancelled(session:session) {
                                try store.addMessage(role:"notice",content:text)
                            }
                        } catch {
                            if self.enterRecoveryIfNeeded(error,store:store,session:session) { return }
                            self.alert = AppAlert(message:"Не удалось сохранить сообщение об ошибке: \(error.localizedDescription)")
                        }
                        if !(error is CancellationError) { self.alert = AppAlert(message:text) }
                    } else {
                        if !(error is CancellationError) { self.alert = AppAlert(message:error.localizedDescription) }
                    }
                }
                if self.storeSession == session, self.store === store {
                    self.perform { try self.reload() }
                }
            }
        } catch { isChatBusy = false; alert = AppAlert(message:error.localizedDescription) }
    }
    private func restoreComposer(_ message:String) {
        let current = composer.trimmingCharacters(in:.whitespacesAndNewlines)
        if current.isEmpty {
            composer = message
        } else if current != message {
            composer = message + "\n\n" + composer
        }
    }
    func cancelGeneration() { generation?.cancel() }
    func revealData() { NSWorkspace.shared.selectFile(storeURL.path,inFileViewerRootedAtPath:dataDirectory.path) }
    func exportData() {
        guard store != nil else { return }
        let panel = NSSavePanel(); panel.title = "Экспорт задач и переписки"
        panel.nameFieldStringValue = "andrey-planner-\(PlannerClock.day())-\(Int(Date().timeIntervalSince1970)).json"
        panel.allowedContentTypes = [.json]; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url, let store else { return }
        let session = storeSession
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.pendingFileOperations -= 1 }
            do {
                let worker = self.storeWorker
                try await worker.read(session:session) {
                    try store.exportJSON(to:url)
                }
                self.notify("Экспорт сохранён. В нём есть личная переписка")
            } catch {
                self.alert = AppAlert(message:error.localizedDescription)
            }
        }
    }
    func backupData() {
        guard store != nil else { return }
        let panel = NSSavePanel(); panel.title = "Резервная копия базы"
        panel.nameFieldStringValue = "planner-backup-\(PlannerClock.day())-\(Int(Date().timeIntervalSince1970)).sqlite3"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url, let store else { return }
        let session = storeSession
        pendingFileOperations += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.pendingFileOperations -= 1 }
            do {
                let worker = self.storeWorker
                try await worker.read(session:session) { try store.backup(to:url) }
                self.notify("Резервная копия сохранена")
            } catch {
                self.alert = AppAlert(message:error.localizedDescription)
            }
        }
    }
}
