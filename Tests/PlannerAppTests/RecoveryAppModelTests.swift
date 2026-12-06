import Foundation
import XCTest
@testable import PlannerApp
@testable import PlannerCore

private final class RecoveryInvocationRecorder:@unchecked Sendable {
    private let lock = NSLock()
    private var automaticBackupCallsStorage = 0
    private var restoredWithoutOpenStoreStorage = false
    private var restoredSourceContentsStorage:Data?
    private var restoreCallsStorage = 0
    private var jsonReplacementCallsStorage = 0

    var automaticBackupCalls:Int {
        lock.lock(); defer { lock.unlock() }
        return automaticBackupCallsStorage
    }
    var restoredWithoutOpenStore:Bool {
        lock.lock(); defer { lock.unlock() }
        return restoredWithoutOpenStoreStorage
    }
    var jsonReplacementCalls:Int {
        lock.lock(); defer { lock.unlock() }
        return jsonReplacementCallsStorage
    }
    var restoredSourceContents:Data? {
        lock.lock(); defer { lock.unlock() }
        return restoredSourceContentsStorage
    }
    var restoreCalls:Int {
        lock.lock(); defer { lock.unlock() }
        return restoreCallsStorage
    }

    func recordAutomaticBackup() {
        lock.lock(); automaticBackupCallsStorage += 1; lock.unlock()
    }
    func recordRestore(store:PlannerStore?,source:URL) {
        let contents = try? Data(contentsOf:source)
        lock.lock()
        restoreCallsStorage += 1
        restoredWithoutOpenStoreStorage = store == nil
        restoredSourceContentsStorage = contents
        lock.unlock()
    }
    func recordJSONReplacement() {
        lock.lock(); jsonReplacementCallsStorage += 1; lock.unlock()
    }
}

@MainActor final class RecoveryAppModelTests:XCTestCase {
    func testRecoveryBlockersExplainDraftsOpenEditorsAndUnavailableJSONStore() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let model = AppModel(
            storeURL:directory.appendingPathComponent("planner.sqlite3"),
            automaticallyOpen:false
        )

        XCTAssertNil(model.recoveryBlockerMessage(for:.sqliteRestore))
        XCTAssertEqual(
            model.recoveryBlockerMessage(for:.jsonImport),
            "JSON можно импортировать после открытия базы. Для аварийного восстановления выбери копию SQLite."
        )

        model.composer = "Неотправленный текст"
        XCTAssertEqual(
            model.recoveryBlockerMessage(for:.sqliteRestore),
            "Сначала отправь или очисти текст сообщения помощнику."
        )
        model.composer = ""

        let taskEditorID = UUID()
        model.updateTaskEditorDirty(true,editorID:taskEditorID)
        XCTAssertEqual(
            model.recoveryBlockerMessage(for:.sqliteRestore),
            "Сначала сохрани или закрой несохранённые изменения задачи."
        )
        model.taskEditorDidDisappear(editorID:taskEditorID)

        let projectEditorID = UUID()
        model.updateProjectEditorDirty(false,editorID:projectEditorID)
        XCTAssertEqual(
            model.recoveryBlockerMessage(for:.sqliteRestore),
            "Сначала закрой редактор проекта, этапа или заметки."
        )
        model.updateProjectEditorDirty(true,editorID:projectEditorID)
        XCTAssertEqual(
            model.recoveryBlockerMessage(for:.sqliteRestore),
            "Сначала сохрани или закрой несохранённые изменения проекта."
        )
        model.projectEditorDidDisappear(editorID:projectEditorID)
    }

    func testStartupFailurePathCanPreviewRestoreWithoutAnOpenStoreThenReopen() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        _ = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        let sourceURL = directory.appendingPathComponent("chosen.sqlite3")
        XCTAssertTrue(FileManager.default.createFile(atPath:sourceURL.path,contents:Data("fixture".utf8)))
        let emergencyURL = directory.appendingPathComponent("emergency.sqlite3")
        let summary = databaseSummary()
        let recorder = RecoveryInvocationRecorder()
        let model = AppModel(
            storeURL:databaseURL,
            recoveryClient:recoveryClient(summary:summary,recorder:recorder,emergencyURL:emergencyURL),
            automaticallyOpen:false
        )

        model.inspectSQLiteRestore(at:sourceURL)
        let inspected = await waitUntil {
            model.recoveryPreview?.kind == .sqliteRestore && model.recoveryActivity == .idle
        }
        XCTAssertTrue(inspected)
        XCTAssertEqual(model.recoveryPreview?.summary,summary)

        model.confirmRecoveryPreview()
        let restored = await waitUntil {
            model.store != nil && !model.isOpeningStore && model.recoveryReport?.kind == .sqliteRestore
        }
        XCTAssertTrue(restored)
        XCTAssertTrue(recorder.restoredWithoutOpenStore)
        XCTAssertEqual(model.recoveryReport?.emergencyBackupURL,emergencyURL)
        XCTAssertEqual(model.pendingFileOperations,0)
        XCTAssertEqual(model.recoveryActivity,.idle)
    }

    func testOpenStoreCreatesAutomaticBackupAndJSONRequiresPreviewBeforeReplacement() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        let jsonURL = directory.appendingPathComponent("import.json")
        try Data("{}".utf8).write(to:jsonURL)
        let automaticURL = directory.appendingPathComponent("automatic.sqlite3")
        let emergencyURL = directory.appendingPathComponent("emergency.sqlite3")
        let summary = databaseSummary()
        let recorder = RecoveryInvocationRecorder()
        let client = recoveryClient(
            summary:summary,recorder:recorder,emergencyURL:emergencyURL,
            automaticResult:.created(url:automaticURL,removed:[])
        )
        let model = AppModel(storeURL:databaseURL,recoveryClient:client)

        let backedUp = await waitUntil {
            model.dataReady && !model.automaticBackupStatus.isRunning &&
                model.automaticBackupStatus.lastURL == automaticURL
        }
        XCTAssertTrue(backedUp)
        XCTAssertEqual(recorder.automaticBackupCalls,1)
        XCTAssertNotNil(model.automaticBackupStatus.lastSuccess)

        model.applicationDidBecomeActive()
        let retriedOnActivation = await waitUntil {
            recorder.automaticBackupCalls >= 2 && !model.automaticBackupStatus.isRunning &&
                model.recoveryActivity == .idle && model.pendingFileOperations == 0
        }
        XCTAssertTrue(retriedOnActivation)

        model.inspectJSONImport(at:jsonURL)
        let inspected = await waitUntil {
            model.recoveryPreview?.kind == .jsonImport && model.recoveryActivity == .idle
        }
        XCTAssertTrue(inspected)
        XCTAssertEqual(recorder.jsonReplacementCalls,0)
        XCTAssertEqual(model.recoveryPreview?.summary,summary)

        model.confirmRecoveryPreview()
        let imported = await waitUntil {
            model.recoveryReport?.kind == .jsonImport && model.recoveryActivity == .idle
        }
        XCTAssertTrue(imported)
        XCTAssertEqual(recorder.jsonReplacementCalls,1)
        XCTAssertEqual(model.recoveryReport?.emergencyBackupURL,emergencyURL)
        XCTAssertEqual(model.pendingFileOperations,0)
        XCTAssertTrue(model.dataReady)
    }

    func testSQLitePreviewRestoresPinnedBytesEvenWhenOriginalFileChanges() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        let sourceURL = directory.appendingPathComponent("chosen.sqlite3")
        let approved = Data("approved-copy".utf8)
        try approved.write(to:sourceURL)
        let recorder = RecoveryInvocationRecorder()
        let model = AppModel(
            storeURL:databaseURL,
            recoveryClient:recoveryClient(
                summary:databaseSummary(),recorder:recorder,
                emergencyURL:directory.appendingPathComponent("emergency.sqlite3")
            )
        )
        let ready = await waitUntil {
            model.dataReady && model.recoveryActivity == .idle && model.pendingFileOperations == 0
        }
        XCTAssertTrue(ready)

        model.inspectSQLiteRestore(at:sourceURL)
        let previewed = await waitUntil {
            model.recoveryPreview?.kind == .sqliteRestore && model.recoveryActivity == .idle
        }
        XCTAssertTrue(previewed)
        try Data("replacement-copy".utf8).write(to:sourceURL)

        model.confirmRecoveryPreview()
        let restored = await waitUntil { model.recoveryReport?.kind == .sqliteRestore }
        XCTAssertTrue(restored)
        XCTAssertEqual(recorder.restoredSourceContents,approved)
    }

    func testSQLitePreviewRejectsSameUIDReplacementOfStagedCandidate() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        let sourceURL = directory.appendingPathComponent("chosen.sqlite3")
        let approved = Data("approved-copy".utf8)
        try approved.write(to:sourceURL)
        let recorder = RecoveryInvocationRecorder()
        let model = AppModel(
            storeURL:databaseURL,
            recoveryClient:recoveryClient(
                summary:databaseSummary(),recorder:recorder,
                emergencyURL:directory.appendingPathComponent("emergency.sqlite3")
            )
        )
        let ready = await waitUntil {
            model.dataReady && model.recoveryActivity == .idle && model.pendingFileOperations == 0
        }
        XCTAssertTrue(ready)

        model.inspectSQLiteRestore(at:sourceURL)
        let previewed = await waitUntil {
            model.recoveryPreview?.kind == .sqliteRestore && model.recoveryActivity == .idle
        }
        XCTAssertTrue(previewed)

        let candidates = try FileManager.default.contentsOfDirectory(
            at:model.recoveryCandidateDirectory,includingPropertiesForKeys:nil
        ).filter { $0.lastPathComponent.hasPrefix("candidate-") && $0.pathExtension == "sqlite3" }
        let candidate = try XCTUnwrap(candidates.only)
        try FileManager.default.removeItem(at:candidate)
        try Data(repeating:0x58,count:approved.count).write(to:candidate)

        model.confirmRecoveryPreview()
        let rejected = await waitUntil {
            model.alert != nil && model.recoveryActivity == .idle && model.pendingFileOperations == 0
        }
        XCTAssertTrue(rejected)
        XCTAssertEqual(recorder.restoreCalls,0)
        XCTAssertNil(model.recoveryReport)
        XCTAssertTrue(model.alert?.message.contains("была изменена после предварительной проверки") == true)
    }

    private func recoveryClient(
        summary:DatabaseSummary,
        recorder:RecoveryInvocationRecorder,
        emergencyURL:URL,
        automaticResult:AutomaticBackupResult = .skipped(latest:nil)
    ) -> AppRecoveryClient {
        AppRecoveryClient(
            automaticBackup:{ _,_,_,_ in
                recorder.recordAutomaticBackup()
                return automaticResult
            },
            inspectSQLite:{ _ in
                SQLiteRestorePreview(sourceVersion:10,finalVersion:10,
                                     requiresMigration:false,summary:summary)
            },
            restoreSQLite:{ store,_,source,_ in
                recorder.recordRestore(store:store,source:source.url)
                return SQLiteRestoreResult(emergencyBackupURL:emergencyURL,restored:summary)
            },
            inspectJSON:{ _,_ in
                JSONImportPreview(formatVersion:9,summary:summary,
                                  omittedMaterialLinks:1,warnings:["Тестовое предупреждение"])
            },
            replaceJSON:{ _,_,_ in
                recorder.recordJSONReplacement()
                return JSONImportResult(emergencyBackupURL:emergencyURL,imported:summary,
                                        omittedMaterialLinks:1,warnings:["Тестовое предупреждение"])
            }
        )
    }

    private func databaseSummary() -> DatabaseSummary {
        DatabaseSummary(sqliteVersion:10,databaseID:"test-database",projects:2,tasks:7,
                        notes:3,materials:4,messages:5)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("andrey-planner-recovery-tests-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        return url
    }

    private func waitUntil(timeout:TimeInterval = 5,
                           _ condition:@escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        return condition()
    }
}

private extension Collection {
    var only:Element? { count == 1 ? first : nil }
}
