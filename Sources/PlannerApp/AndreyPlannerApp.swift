import SwiftUI
import AppKit
import Darwin
#if canImport(PlannerCore)
import PlannerCore
#endif

private struct PlannerFileIdentity:Equatable {
    let device:UInt64
    let inode:UInt64
}

private enum PlannerPathInspection {
    case missing
    case regular(PlannerFileIdentity)
    case rejected
}

private func inspectPathWithoutFollowingLinks(_ url:URL) -> PlannerPathInspection {
    var information = stat()
    let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
        guard let path else { return -1 }
        return lstat(path,&information)
    }
    let inspectionError = errno
    guard result == 0 else { return inspectionError == ENOENT ? .missing : .rejected }
    guard (information.st_mode & S_IFMT) == S_IFREG else { return .rejected }
    return .regular(PlannerFileIdentity(
        device:UInt64(bitPattern:Int64(information.st_dev)),
        inode:UInt64(information.st_ino)
    ))
}

private func existingDirectoryWithoutFollowingLinks(_ url:URL) -> Bool {
    var information = stat()
    let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
        guard let path else { return -1 }
        return lstat(path,&information)
    }
    return result == 0 && (information.st_mode & S_IFMT) == S_IFDIR
}

private func identityFollowingLinks(_ url:URL) -> PlannerFileIdentity? {
    var information = stat()
    let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
        guard let path else { return -1 }
        return stat(path,&information)
    }
    guard result == 0, (information.st_mode & S_IFMT) == S_IFREG else { return nil }
    return PlannerFileIdentity(
        device:UInt64(bitPattern:Int64(information.st_dev)),
        inode:UInt64(information.st_ino)
    )
}

enum PlannerLaunchConfiguration:Equatable,Sendable {
    case standard
    case qaDatabase(URL)
    case invalidQA(String)

    private static let qaFlag = "--qa-database"
    private static let qaDirectoryPrefix = "andreyplanner-qa-"
    private static let failClosedURL = URL(fileURLWithPath:"/dev/null")

    static func parse(arguments:[String]) -> PlannerLaunchConfiguration {
        if arguments.contains(where:{ $0.hasPrefix(qaFlag) && $0 != qaFlag }) {
            return .invalidQA(invalidMessage)
        }
        let indices = arguments.indices.filter { arguments[$0] == qaFlag }
        guard indices.count <= 1 else { return .invalidQA(invalidMessage) }
        guard let index = indices.first else { return .standard }
        guard arguments.indices.contains(index+1), let url = validatedQADatabaseURL(arguments[index+1]) else {
            return .invalidQA(invalidMessage)
        }
        return .qaDatabase(url)
    }

    static func validatedQADatabaseURL(_ rawPath:String) -> URL? {
        guard rawPath.hasPrefix("/") else { return nil }
        let components = rawPath.split(separator:"/",omittingEmptySubsequences:true)
        guard !components.contains(where:{ $0 == "." || $0 == ".." }),
              rawPath == "/" + components.joined(separator:"/") else { return nil }
        let directoryName:Substring
        if components.count == 3, components[0] == "tmp", components[2] == "planner.sqlite3" {
            directoryName = components[1]
        } else if components.count == 4, components[0] == "private", components[1] == "tmp",
                  components[3] == "planner.sqlite3" {
            directoryName = components[2]
        } else {
            return nil
        }
        guard directoryName.hasPrefix(qaDirectoryPrefix) else { return nil }
        let suffix = directoryName.dropFirst(qaDirectoryPrefix.count)
        guard !suffix.isEmpty, suffix.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }) else { return nil }
        // Keep one stable spelling regardless of Foundation's existing-file alias normalization.
        return URL(fileURLWithPath:"/tmp/\(directoryName)/planner.sqlite3")
    }

    /// Resolving links is a read-only launch check; parsing itself stays deterministic for tests.
    func securedForLaunch(productionDatabaseURL:URL = PlannerStore.defaultURL) -> PlannerLaunchConfiguration {
        guard case .qaDatabase(let url) = self else { return self }
        // Resolve the existing parent explicitly. Foundation may leave an absent
        // final `planner.sqlite3` component unresolved and otherwise miss a
        // user-created symlink in the QA directory itself.
        let resolvedCandidate = url.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .appendingPathComponent("planner.sqlite3")
        guard let resolvedURL = Self.validatedQADatabaseURL(resolvedCandidate.path),
              resolvedURL.path == url.path,
              existingDirectoryWithoutFollowingLinks(url.deletingLastPathComponent()) else {
            return .invalidQA(Self.unsafePathMessage)
        }
        switch inspectPathWithoutFollowingLinks(url) {
        case .missing:
            break
        case .regular(let qaIdentity):
            guard qaIdentity != identityFollowingLinks(productionDatabaseURL) else {
                return .invalidQA(Self.unsafePathMessage)
            }
        case .rejected:
            return .invalidQA(Self.unsafePathMessage)
        }
        return .qaDatabase(resolvedURL)
    }

    var databaseURL:URL {
        switch self {
        case .standard:return PlannerStore.defaultURL
        case .qaDatabase(let url):return url
        case .invalidQA:return Self.failClosedURL
        }
    }
    var isQADatabase:Bool { if case .qaDatabase = self { return true }; return false }
    var isStandardLaunch:Bool { if case .standard = self { return true }; return false }
    var errorMessage:String? { if case .invalidQA(let message) = self { return message }; return nil }
    private static var invalidMessage:String {
        "Аргумент --qa-database отклонён. Укажи абсолютный нормализованный путь /private/tmp/andreyplanner-qa-…/planner.sqlite3. Рабочая база не открывалась."
    }
    private static var unsafePathMessage:String {
        "Путь QA-базы должен находиться в существующей отдельной папке, не быть ссылкой на другой файл и не совпадать с рабочей базой. Рабочая база не открывалась."
    }
}

@MainActor final class PlannerAppDelegate:NSObject,NSApplicationDelegate {
    private weak var model:AppModel?
    private var pendingDocumentURLs:[URL] = []
    private var terminationApproved = false

    func applicationDidFinishLaunching(_ notification:Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps:true)
        NSWindow.allowsAutomaticWindowTabbing = false
    }
    func application(_ application:NSApplication,open urls:[URL]) {
        handleExternalDocumentURLs(urls)
        application.activate(ignoringOtherApps:true)
    }
    func attach(model:AppModel) {
        self.model = model
        guard !pendingDocumentURLs.isEmpty else { return }
        let urls = pendingDocumentURLs
        pendingDocumentURLs.removeAll()
        model.enqueueExternalProjectArchives(urls)
    }
    /// The system can deliver a document before SwiftUI has mounted the main
    /// window. Keep those URLs in memory and hand them to AppModel only after
    /// its startup/recovery state is available.
    func handleExternalDocumentURLs(_ urls:[URL]) {
        guard !urls.isEmpty else { return }
        if let model {
            model.enqueueExternalProjectArchives(urls)
            return
        }
        for url in urls where !pendingDocumentURLs.contains(where:{
            $0.standardizedFileURL == url.standardizedFileURL
        }) {
            pendingDocumentURLs.append(url)
        }
    }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        if terminationApproved { return .terminateNow }
        let state = model?.terminationState ?? PlannerTerminationState()
        guard state.decision == .requestConfirmation else { return .terminateNow }
        guard confirmTermination(for:state) else { return .terminateCancel }
        terminationApproved = true
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { true }

    /// Window closing happens before macOS asks whether the app should terminate.
    /// Keep the window and its editor alive until the user has made the same choice
    /// that is offered for Command-Q, then enter the normal termination path.
    func requestMainWindowClose() -> Bool {
        if terminationApproved { return true }
        let state = model?.terminationState ?? PlannerTerminationState()
        guard state.decision == .requestConfirmation else { return true }
        guard confirmTermination(for:state) else { return false }
        terminationApproved = true
        DispatchQueue.main.async { NSApp.terminate(nil) }
        return false
    }
    private func confirmTermination(for state:PlannerTerminationState) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Выйти из Планировщика?"
        alert.informativeText = state.warningText
        let stay = alert.addButton(withTitle:"Остаться")
        stay.keyEquivalent = "\r"
        let leave = alert.addButton(withTitle:"Выйти сейчас")
        leave.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private final class PlannerWindowDelegateProxy:NSObject,NSWindowDelegate {
    weak var originalDelegate:NSWindowDelegate?
    func windowShouldClose(_ sender:NSWindow) -> Bool {
        if let originalDelegate, originalDelegate.windowShouldClose?(sender) == false { return false }
        return (NSApp.delegate as? PlannerAppDelegate)?.requestMainWindowClose() ?? true
    }
    override func responds(to selector:Selector!) -> Bool {
        if selector == #selector(NSWindowDelegate.windowShouldClose(_:)) { return true }
        return super.responds(to:selector) || originalDelegate?.responds(to:selector) == true
    }
    override func forwardingTarget(for selector:Selector!) -> Any? {
        if originalDelegate?.responds(to:selector) == true { return originalDelegate }
        return super.forwardingTarget(for:selector)
    }
}

@MainActor struct PlannerWindowCloseGuard:NSViewRepresentable {
    final class GuardView:NSView {
        var windowChanged:((NSWindow?)->Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowChanged?(window)
        }
    }
    @MainActor final class Coordinator {
        private weak var guardedWindow:NSWindow?
        private let proxy = PlannerWindowDelegateProxy()
        func install(on window:NSWindow?) {
            guard let window else { return }
            if guardedWindow === window, window.delegate === proxy { return }
            detach()
            proxy.originalDelegate = window.delegate
            window.delegate = proxy
            guardedWindow = window
        }
        func detach() {
            if let guardedWindow, guardedWindow.delegate === proxy {
                guardedWindow.delegate = proxy.originalDelegate
            }
            guardedWindow = nil
            proxy.originalDelegate = nil
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context:Context) -> GuardView {
        let view = GuardView(frame:.zero)
        let coordinator = context.coordinator
        view.windowChanged = { [weak coordinator] in coordinator?.install(on:$0) }
        return view
    }
    func updateNSView(_ view:GuardView,context:Context) { context.coordinator.install(on:view.window) }
    static func dismantleNSView(_ view:GuardView,coordinator:Coordinator) { coordinator.detach() }
}

@main @MainActor struct AndreyPlannerApp:App {
    @NSApplicationDelegateAdaptor(PlannerAppDelegate.self) private var delegate
    private let launchConfiguration:PlannerLaunchConfiguration
    @StateObject private var model:AppModel
    @State private var didReportQASmokeReady = false
    @State private var qaSmokeReadyTask:Task<Void,Never>?
    @AppStorage("appearance") private var appearance = "system"
    private var colorScheme:ColorScheme? { appearance == "light" ? .light : appearance == "dark" ? .dark : nil }
    init() {
        let configuration = PlannerLaunchConfiguration.parse(arguments:ProcessInfo.processInfo.arguments).securedForLaunch()
        PlannerOnboardingPolicy.prepareForLaunch(
            defaults:.standard,
            databaseExistedBeforeLaunch:FileManager.default.fileExists(atPath:configuration.databaseURL.path),
            isStandardLaunch:configuration.isStandardLaunch
        )
        launchConfiguration = configuration
        _model = StateObject(wrappedValue:AppModel(storeURL:configuration.databaseURL,
                                                   storeFactory:Self.storeFactory(for:configuration),
                                                   automaticallyOpen:configuration.errorMessage == nil))
    }
    private static func storeFactory(for configuration:PlannerLaunchConfiguration) -> AppStoreFactory {
        guard configuration.isQADatabase else { return { try PlannerStore(url:$0) } }
        return { requestedURL in
            let rechecked = PlannerLaunchConfiguration.qaDatabase(requestedURL).securedForLaunch()
            guard case .qaDatabase(let verifiedURL) = rechecked,
                  verifiedURL.standardizedFileURL == requestedURL.standardizedFileURL else {
                throw PlannerError.storage(rechecked.errorMessage ?? "Небезопасный путь QA-базы. Рабочая база не открывалась.")
            }
            return try PlannerStore(url:verifiedURL)
        }
    }
    var body:some Scene {
        Window("Планировщик",id:"planner-main") {
            RootView(launchConfiguration:launchConfiguration).environmentObject(model).preferredColorScheme(colorScheme)
                .environment(\.locale,Locale(identifier:"ru_RU"))
                .frame(minWidth:900,minHeight:660)
                .background(PlannerWindowCloseGuard().frame(width:0,height:0))
                .onAppear {
                    delegate.attach(model:model)
                    scheduleQASmokeReadyReport()
                }
                .onChange(of:model.dataReady) { _ in scheduleQASmokeReadyReport() }
                .onChange(of:model.terminationState) { _ in scheduleQASmokeReadyReport() }
                .onDisappear {
                    qaSmokeReadyTask?.cancel()
                    qaSmokeReadyTask = nil
                }
        }
        .defaultSize(width:1280,height:850)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing:.newItem) {
                Button("Новая задача") { model.newTask() }.keyboardShortcut("n",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding || model.isSavingTask)
            }
            CommandGroup(replacing:.appSettings) {
                Button("Настройки…") { model.showSettings = true }.keyboardShortcut(",",modifiers:.command)
                    .disabled(model.editor != nil || model.showSettings || model.showOnboarding)
            }
            CommandMenu("Планировщик") {
                Button("Сегодня") { model.page = .today }.keyboardShortcut("1",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding)
                Button("Задачи") { model.showTasks() }.keyboardShortcut("2",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding)
                Button("Проекты") { model.showProjects() }.keyboardShortcut("3",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding)
                Button("Помощник") { model.page = .assistant }.keyboardShortcut("4",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding)
                Divider()
                Button("Глобальный поиск") { model.presentGlobalSearch() }
                    .keyboardShortcut("f",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding || model.showGlobalSearch)
                Button("Обновить данные") { model.perform { try model.reload() } }.keyboardShortcut("r",modifiers:.command)
                    .disabled(!model.dataReady || model.editor != nil || model.showSettings || model.showOnboarding)
                Divider()
                Button("Экспортировать данные…") { model.exportData() }
                    .disabled(model.store == nil || model.isOpeningStore || model.editor != nil || model.showSettings || model.showOnboarding)
                Button("Резервная копия…") { model.backupData() }
                    .disabled(model.store == nil || model.isOpeningStore || model.editor != nil || model.showSettings || model.showOnboarding)
            }
        }
    }

    /// CI launches the installed bundle through Launch Services.  Emit a
    /// deterministic handshake only after the isolated store is readable and
    /// no startup write/backup can trigger the unsaved-work quit confirmation.
    private func scheduleQASmokeReadyReport() {
        qaSmokeReadyTask?.cancel()
        qaSmokeReadyTask = nil
        guard !didReportQASmokeReady,
              launchConfiguration.isQADatabase,
              ProcessInfo.processInfo.environment["ANDREYPLANNER_QA_SMOKE"] == "1" else { return }
        qaSmokeReadyTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds:750_000_000)
            guard !Task.isCancelled,!didReportQASmokeReady,
                  model.dataReady,
                  model.terminationState.decision == .terminateImmediately else { return }
            didReportQASmokeReady = true
            qaSmokeReadyTask = nil
            print("ANDREYPLANNER_QA_READY \(model.databaseURL.path)")
            fflush(stdout)
        }
    }
}
extension Notification.Name { static let focusTaskSearch = Notification.Name("andrey-planner-focus-search") }
