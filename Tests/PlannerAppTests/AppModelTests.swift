import Foundation
import XCTest
import CSQLite
@testable import PlannerApp
@testable import PlannerCore

private final class SnapshotGate:@unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var waiting = false

    var secondLoadIsWaiting:Bool {
        lock.lock(); defer { lock.unlock() }
        return waiting
    }

    func load(store:PlannerStore,day:String) throws -> StoreSnapshot {
        lock.lock()
        calls += 1
        let call = calls
        if call == 2 { waiting = true }
        lock.unlock()

        if call == 2 {
            let deadline = Date().addingTimeInterval(5)
            while !Task.isCancelled && Date() < deadline {
                Thread.sleep(forTimeInterval:0.01)
            }
            if Task.isCancelled { throw CancellationError() }
            throw PlannerError.storage("Тестовая загрузка не была отменена.")
        }
        return try AppModel.loadSnapshot(from:store,day:day)
    }
}

private actor ChatGate {
    private var continuation:CheckedContinuation<ModelReply,Error>?
    private var started = false

    func reply() async throws -> ModelReply {
        started = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func hasStarted() -> Bool { started }
    func succeed() {
        continuation?.resume(returning:ModelReply(reply:"Поздний тестовый ответ",tasks:[]))
        continuation = nil
    }
    func fail() {
        continuation?.resume(throwing:PlannerError.model("Тестовая ошибка модели"))
        continuation = nil
    }
}

private func waitForChatStart(_ gate:ChatGate,timeout:TimeInterval = 5) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await gate.hasStarted() { return true }
        try? await Task.sleep(nanoseconds:10_000_000)
    }
    return await gate.hasStarted()
}

final class PlannerLayoutMetricsTests:XCTestCase {
    func testScaleIsCompactAtMinimumInterpolatedOnDesktopAndCappedOnLargeScreens() {
        let compact = PlannerLayoutMetrics(viewport:CGSize(width:900,height:660))
        XCTAssertEqual(compact.expansion,0,accuracy:0.0001)
        XCTAssertEqual(compact.scale,1,accuracy:0.0001)

        let desktop = PlannerLayoutMetrics(viewport:CGSize(width:1440,height:900))
        XCTAssertEqual(desktop.expansion,2.0 / 3.0,accuracy:0.0001)
        XCTAssertEqual(desktop.scale,1.16,accuracy:0.0001)

        let large = PlannerLayoutMetrics(viewport:CGSize(width:2560,height:1440))
        XCTAssertEqual(large.expansion,1,accuracy:0.0001)
        XCTAssertEqual(large.scale,PlannerLayoutMetrics.maximumScale,accuracy:0.0001)
    }

    func testSidebarAndElementMetricsGrowWithoutChangingCompactBaseline() {
        let compact = PlannerLayoutMetrics(viewport:CGSize(width:900,height:660))
        XCTAssertEqual(compact.sidebarMinimum,205,accuracy:0.0001)
        XCTAssertEqual(compact.sidebarIdeal,225,accuracy:0.0001)
        XCTAssertEqual(compact.sidebarMaximum,280,accuracy:0.0001)
        XCTAssertEqual(compact.scaled(22),22,accuracy:0.0001)

        let large = PlannerLayoutMetrics(viewport:CGSize(width:2560,height:1440))
        XCTAssertEqual(large.sidebarMinimum,240,accuracy:0.0001)
        XCTAssertEqual(large.sidebarIdeal,300,accuracy:0.0001)
        XCTAssertEqual(large.sidebarMaximum,360,accuracy:0.0001)
        XCTAssertEqual(large.scaled(22),27.5,accuracy:0.0001)
    }
}

final class AppModelTests:XCTestCase {
    func testTerminationDecisionRequiresConfirmationOnlyForActiveRisk() {
        XCTAssertEqual(PlannerTerminationState().decision,.terminateImmediately)
        let risks:[PlannerTerminationState] = [
            PlannerTerminationState(hasUnsavedTaskEditorChanges:true),
            PlannerTerminationState(hasUnsentChatText:true),
            PlannerTerminationState(isOpeningStore:true),
            PlannerTerminationState(isSavingTask:true),
            PlannerTerminationState(isSavingPlan:true),
            PlannerTerminationState(isChatBusy:true),
            PlannerTerminationState(hasPendingStoreMutation:true),
            PlannerTerminationState(hasPendingFileOperation:true)
        ]
        for state in risks {
            XCTAssertEqual(state.decision,.requestConfirmation)
            XCTAssertTrue(state.warningText.contains("Если выйти сейчас"))
        }
    }

    @MainActor func testAppModelTerminationStateTracksEditorAndComposerWithoutStaleClear() {
        let model = AppModel(client:client,automaticallyOpen:false)
        XCTAssertEqual(model.terminationState.decision,.terminateImmediately)

        model.composer = "  Несохранённый текст  "
        XCTAssertTrue(model.terminationState.hasUnsentChatText)
        XCTAssertEqual(model.terminationState.decision,.requestConfirmation)
        model.composer = " \n "
        XCTAssertFalse(model.terminationState.hasUnsentChatText)

        model.editor = TaskEditorItem()
        XCTAssertTrue(model.terminationState.hasUnsavedTaskEditorChanges)
        XCTAssertEqual(model.terminationState.decision,.requestConfirmation)
        model.editor = nil

        let first = UUID(), second = UUID()
        model.updateTaskEditorDirty(true,editorID:first)
        model.updateTaskEditorDirty(true,editorID:second)
        model.taskEditorDidDisappear(editorID:first)
        XCTAssertTrue(model.hasUnsavedTaskEditorChanges,"A stale editor must not clear the current editor's dirty state.")
        model.taskEditorDidDisappear(editorID:second)
        XCTAssertFalse(model.hasUnsavedTaskEditorChanges)
        XCTAssertEqual(model.terminationState.decision,.terminateImmediately)
    }

    func testLaunchConfigurationDefaultsToProductionDatabase() {
        let configuration = PlannerLaunchConfiguration.parse(arguments:["/Applications/AndreyPlanner.app/Contents/MacOS/AndreyPlannerApp"])
        XCTAssertEqual(configuration,.standard)
        XCTAssertEqual(configuration.databaseURL.standardizedFileURL,PlannerStore.defaultURL.standardizedFileURL)
        XCTAssertNil(configuration.errorMessage)
        XCTAssertFalse(configuration.isQADatabase)
    }

    func testLaunchConfigurationAcceptsOnlyIsolatedTemporaryDatabase() throws {
        let qaDirectory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-parser-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:qaDirectory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:qaDirectory) }
        let validPath = qaDirectory.appendingPathComponent("planner.sqlite3").path
        XCTAssertTrue(FileManager.default.createFile(atPath:validPath,contents:Data()))
        let configuration = PlannerLaunchConfiguration.parse(arguments:["AndreyPlannerApp","--qa-database",validPath])
        XCTAssertEqual(configuration.databaseURL.path,URL(fileURLWithPath:validPath).standardizedFileURL.path)
        XCTAssertTrue(configuration.isQADatabase)

        for invalidPath in [
            "private/tmp/andreyplanner-qa-x/planner.sqlite3",
            "/private/tmp/andreyplanner-qa-x/../planner.sqlite3",
            "/private/tmp/andreyplanner-qa-x/not-planner.sqlite3",
            "/private/tmp/not-andreyplanner/planner.sqlite3",
            PlannerStore.defaultURL.path
        ] {
            let rejected = PlannerLaunchConfiguration.parse(arguments:["AndreyPlannerApp","--qa-database",invalidPath])
            XCTAssertNotNil(rejected.errorMessage,invalidPath)
            XCTAssertEqual(rejected.databaseURL.path,"/dev/null",invalidPath)
            XCTAssertFalse(rejected.isQADatabase,invalidPath)
        }
    }

    func testMalformedQALaunchFailsClosedInsteadOfFallingBackToProduction() {
        let malformedArguments = [
            ["AndreyPlannerApp","--qa-database"],
            ["AndreyPlannerApp","--qa-database=/private/tmp/andreyplanner-qa-x/planner.sqlite3"],
            ["AndreyPlannerApp","--qa-database","/private/tmp/andreyplanner-qa-a/planner.sqlite3",
             "--qa-database","/private/tmp/andreyplanner-qa-b/planner.sqlite3"]
        ]
        for arguments in malformedArguments {
            let rejected = PlannerLaunchConfiguration.parse(arguments:arguments)
            XCTAssertNotNil(rejected.errorMessage)
            XCTAssertNotEqual(rejected.databaseURL.standardizedFileURL,PlannerStore.defaultURL.standardizedFileURL)
            XCTAssertEqual(rejected.databaseURL.path,"/dev/null")
        }
    }

    func testQALaunchRejectsUserSymlinkEscape() throws {
        let identifier = UUID().uuidString
        let target = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-outside-\(identifier)",isDirectory:true)
        let link = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-link-\(identifier)",isDirectory:true)
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
        defer {
            try? FileManager.default.removeItem(at:link)
            try? FileManager.default.removeItem(at:target)
        }
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:target)

        let parsed = PlannerLaunchConfiguration.parse(arguments:[
            "AndreyPlannerApp","--qa-database",link.appendingPathComponent("planner.sqlite3").path
        ])
        XCTAssertTrue(parsed.isQADatabase)
        let secured = parsed.securedForLaunch()
        XCTAssertNotNil(secured.errorMessage)
        XCTAssertEqual(secured.databaseURL.path,"/dev/null")
    }

    func testQALaunchRejectsDatabaseFileSymlinkEscape() throws {
        let identifier = UUID().uuidString
        let target = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-outside-file-\(identifier).sqlite3")
        let directory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-file-link-\(identifier)",isDirectory:true)
        XCTAssertTrue(FileManager.default.createFile(atPath:target.path,contents:Data("not a database".utf8)))
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer {
            try? FileManager.default.removeItem(at:directory)
            try? FileManager.default.removeItem(at:target)
        }
        try FileManager.default.createSymbolicLink(
            at:directory.appendingPathComponent("planner.sqlite3"),
            withDestinationURL:target
        )

        let parsed = PlannerLaunchConfiguration.parse(arguments:[
            "AndreyPlannerApp","--qa-database",directory.appendingPathComponent("planner.sqlite3").path
        ])
        XCTAssertTrue(parsed.isQADatabase)
        let secured = parsed.securedForLaunch()
        XCTAssertNotNil(secured.errorMessage)
        XCTAssertEqual(secured.databaseURL.path,"/dev/null")
    }

    func testQALaunchRejectsHardLinkToProductionDatabaseIdentity() throws {
        let identifier = UUID().uuidString
        let productionLike = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-production-like-\(identifier).sqlite3")
        let directory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-hard-link-\(identifier)",isDirectory:true)
        let qaURL = directory.appendingPathComponent("planner.sqlite3")
        XCTAssertTrue(FileManager.default.createFile(atPath:productionLike.path,contents:Data("production-like".utf8)))
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer {
            try? FileManager.default.removeItem(at:directory)
            try? FileManager.default.removeItem(at:productionLike)
        }
        try FileManager.default.linkItem(at:productionLike,to:qaURL)

        let parsed = PlannerLaunchConfiguration.parse(arguments:["AndreyPlannerApp","--qa-database",qaURL.path])
        XCTAssertTrue(parsed.isQADatabase)
        let secured = parsed.securedForLaunch(productionDatabaseURL:productionLike)
        XCTAssertNotNil(secured.errorMessage)
        XCTAssertEqual(secured.databaseURL.path,"/dev/null")
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("andrey-planner-appmodel-tests-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        return url
    }

    private func factory(for expectedURL:URL) -> AppStoreFactory {
        { receivedURL in
            guard receivedURL.standardizedFileURL == expectedURL.standardizedFileURL else {
                throw PlannerError.storage("AppModel attempted to open an unexpected database URL.")
            }
            return try PlannerStore(url:receivedURL,backupBeforeNative:false)
        }
    }

    private var client:AppModelClient {
        AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in ModelReply(reply:"Тестовый ответ",tasks:[]) }
        )
    }

    @MainActor private func waitUntil(timeout:TimeInterval = 5,
                                      _ condition:@escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        return condition()
    }

    private func executeSQL(at url:URL,sql:String) throws {
        var handle:OpaquePointer?
        guard sqlite3_open(url.path,&handle) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть временную тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
    }

    private func replacePlanJSON(at url:URL,day:String,json:String) throws {
        var handle:OpaquePointer?
        guard sqlite3_open(url.path,&handle) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть временную тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,"UPDATE plans SET plan_json=? WHERE day=?",-1,&statement,nil) == SQLITE_OK,
              let statement else { throw PlannerError.storage(String(cString:sqlite3_errmsg(handle))) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        guard json.withCString({ sqlite3_bind_text(statement,1,$0,-1,transient) }) == SQLITE_OK,
              day.withCString({ sqlite3_bind_text(statement,2,$0,-1,transient) }) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
    }

    @MainActor func testInjectedStoreURLLoadsNormalState() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("injected.sqlite3")
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Только временная база",project:"Тест",minutes:25))
        }

        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let loaded = await waitUntil { !model.isOpeningStore && !model.isReloading }

        XCTAssertTrue(loaded)
        XCTAssertTrue(model.dataReady)
        XCTAssertNil(model.startupError)
        XCTAssertEqual(model.store?.url.standardizedFileURL,url.standardizedFileURL)
        XCTAssertEqual(model.databaseURL.standardizedFileURL,url.standardizedFileURL)
        XCTAssertEqual(model.dataDirectory.standardizedFileURL,directory.standardizedFileURL)
        XCTAssertEqual(model.tasks.map(\.title),["Только временная база"])
    }

    @MainActor func testValidationFailureDoesNotEnterRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("validation.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        var validationFailed = false
        do {
            try await model.save(TaskInput(title:"",minutes:30),editor:TaskEditorItem())
        } catch {
            validationFailed = true
        }

        XCTAssertTrue(validationFailed)
        XCTAssertTrue(model.dataReady)
        XCTAssertNil(model.startupError)
        XCTAssertTrue(try XCTUnwrap(model.store).tasks().isEmpty)
    }

    @MainActor func testStartupSnapshotFailureEntersRecoveryAndBlocksWrites() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("startup-recovery.sqlite3")
        let day = PlannerClock.day()
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Сохранённая задача",minutes:30))
            _ = try seed.savePlan(PlanSettings(day:day,start:"10:00",end:"12:00"))
        }
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='{' WHERE day='\(day)'")

        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let recovered = await waitUntil { !model.isOpeningStore && model.startupError != nil }

        XCTAssertTrue(recovered)
        XCTAssertNotNil(model.store)
        XCTAssertFalse(model.dataReady)
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.plan)

        var writeWasRejected = false
        do {
            try await model.save(TaskInput(title:"Не должна сохраниться",minutes:30),editor:TaskEditorItem())
        } catch {
            writeWasRejected = true
        }
        XCTAssertTrue(writeWasRejected)
        XCTAssertEqual(try model.store?.tasks(includeArchived:true).count,1)
    }

    @MainActor func testRuntimeSnapshotFailureEntersRecoveryAndCanReopenAfterRepair() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("runtime-recovery.sqlite3")
        let day = PlannerClock.day()
        let savedPlan:DayPlan
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача до ошибки",minutes:30))
            savedPlan = try seed.savePlan(PlanSettings(day:day,start:"10:00",end:"12:00"))
        }
        let validJSON = String(decoding:try JSONEncoder().encode(savedPlan),as:UTF8.self)
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try replacePlanJSON(at:url,day:day,json:"{")
        try model.reload(resetForm:true)
        let enteredRecovery = await waitUntil { !model.isReloading && model.startupError != nil }
        XCTAssertTrue(enteredRecovery)
        XCTAssertFalse(model.dataReady)
        XCTAssertNotNil(model.store)
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertNil(model.plan)

        var writeWasRejected = false
        do {
            try await model.save(TaskInput(title:"Запись в recovery",minutes:30),editor:TaskEditorItem())
        } catch {
            writeWasRejected = true
        }
        XCTAssertTrue(writeWasRejected)

        try replacePlanJSON(at:url,day:day,json:validJSON)
        model.openStore()
        let recovered = await waitUntil { model.dataReady }
        XCTAssertTrue(recovered)
        XCTAssertNil(model.startupError)
        XCTAssertEqual(model.tasks.map(\.title),["Задача до ошибки"])
        XCTAssertEqual(model.plan,savedPlan)
    }

    @MainActor func testCancelledStaleReloadDoesNotEnterRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("cancelled-reload.sqlite3")
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Состояние после отмены",minutes:30))
        }
        let gate = SnapshotGate()
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url),
                             snapshotLoader:{ try gate.load(store:$0,day:$1) })
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try model.reload()
        let firstReloadStarted = await waitUntil { gate.secondLoadIsWaiting }
        XCTAssertTrue(firstReloadStarted)
        try model.reload()

        let reloadFinished = await waitUntil { !model.isReloading }
        XCTAssertTrue(reloadFinished)
        XCTAssertNil(model.startupError)
        XCTAssertTrue(model.dataReady)
        XCTAssertEqual(model.tasks.map(\.title),["Состояние после отмены"])
    }

    @MainActor func testRuntimeWriteStorageFailureEntersRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("write-recovery.sqlite3")
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Исходная задача",minutes:30))
        }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try executeSQL(at:url,sql:"DROP TABLE events")
        let editor = TaskEditorItem(input:TaskInput(title:"Новая задача",minutes:30))
        model.editor = editor
        var writeWasRejected = false
        do {
            try await model.save(editor.input,editor:editor)
        } catch {
            writeWasRejected = true
        }

        XCTAssertTrue(writeWasRejected)
        XCTAssertNotNil(model.startupError)
        XCTAssertFalse(model.dataReady)
        XCTAssertEqual(model.editor?.id,editor.id,"Recovery must not dismiss an editor containing unsaved input.")
        XCTAssertEqual(try model.store?.tasks(includeArchived:true).map(\.title),["Исходная задача"])
        XCTAssertThrowsError(try model.reload(),"A partial snapshot reload must not release the recovery write latch.")
        XCTAssertNotNil(model.startupError)
        XCTAssertFalse(model.dataReady)
    }

    @MainActor func testInitialChatStorageFailureRestoresComposer() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("chat-input-recovery.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try executeSQL(at:url,sql:"DROP TABLE messages")
        let original = "Текст, который нельзя потерять при сбое записи"
        model.composer = original
        model.sendMessage()
        let enteredRecovery = await waitUntil { model.startupError != nil && !model.isChatBusy }

        XCTAssertTrue(enteredRecovery)
        XCTAssertEqual(model.composer,original)
        XCTAssertFalse(model.dataReady)
    }

    @MainActor func testNoticeWriteStorageFailureEntersRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("notice-recovery.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let gate = ChatGate()
        let gatedClient = AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in try await gate.reply() }
        )
        let model = AppModel(storeURL:url,client:gatedClient,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        model.composer = "Сообщение перед ошибкой"
        model.sendMessage()
        let chatStarted = await waitForChatStart(gate)
        XCTAssertTrue(chatStarted)
        try executeSQL(at:url,sql:"DROP TABLE messages")
        await gate.fail()

        let enteredRecovery = await waitUntil { model.startupError != nil && !model.isChatBusy }
        XCTAssertTrue(enteredRecovery)
        XCTAssertFalse(model.dataReady)
        XCTAssertNotNil(model.store)
    }

    @MainActor func testLateChatResultCannotWriteAfterStoreSessionChanges() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("late-chat.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let gate = ChatGate()
        let gatedClient = AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in try await gate.reply() }
        )
        let model = AppModel(storeURL:url,client:gatedClient,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        model.composer = "Сообщение старой сессии"
        model.sendMessage()
        let chatStarted = await waitForChatStart(gate)
        XCTAssertTrue(chatStarted)
        model.openStore()
        await gate.succeed()

        let reopened = await waitUntil { !model.isOpeningStore && !model.isChatBusy && model.dataReady }
        XCTAssertTrue(reopened)
        XCTAssertEqual(try model.store?.messages().map(\.role),["user"])
        XCTAssertEqual(try model.store?.messages().map(\.content),["Сообщение старой сессии"])
    }
}
