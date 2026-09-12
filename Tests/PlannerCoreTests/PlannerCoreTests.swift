import XCTest
import Foundation
import CSQLite
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PlannerCore

private func input(_ minutes:Int = 30,project:String = "MindFlow",priority:Int = 2,due:String = "") -> TaskInput {
    TaskInput(title:"Проверить звук",project:project,result:"Список ошибок",minutes:minutes,priority:priority,due_date:due)
}
private func task(_ id:Int64 = 1,minutes:Int = 30,project:String = "MindFlow",priority:Int = 2,due:String = "",status:String = "todo") -> PlannerTask {
    PlannerTask(id:id,input:input(minutes,project:project,priority:priority,due:due),status:status)
}
private func settings() -> PlanSettings { PlanSettings(day:"2026-09-12",start:"10:00",end:"12:00") }

final class ValidationTests:XCTestCase {
    func testTaskDefaultsAndTrim() throws {
        var t = input(); t.title = "  Тест \n"; t.project = " "
        let checked = try t.validated()
        XCTAssertEqual(checked.title,"Тест"); XCTAssertEqual(checked.project,"Личное"); XCTAssertEqual(checked.due_date,"")
    }
    func testInvalidRangesAndEmptyTitle() {
        for n in [0,4,481,10000] { XCTAssertThrowsError(try input(n).validated()) }
        for p in [0,4] { XCTAssertThrowsError(try input(priority:p).validated()) }
        var t = input(); t.title = " \n"; XCTAssertThrowsError(try t.validated())
    }
    func testStrictDates() throws {
        XCTAssertEqual(try Validation.day("2024-02-29"),"2024-02-29")
        XCTAssertEqual(try Validation.day("",optional:true),"")
        for d in ["2026-02-30","2026-02-29","1900-02-29","2026-9-12","0000-01-01","2026-13-01","２０２６-09-12",""] {
            XCTAssertThrowsError(try Validation.day(d),d)
        }
        XCTAssertEqual(try Validation.day("2000-02-29"),"2000-02-29")
    }
    func testClock() throws {
        XCTAssertEqual(try Validation.clock("23:59"),1439)
        XCTAssertEqual(Validation.hhmm(605),"10:05")
        for s in ["24:00","1:00","10:60","-1:00","nope"] { XCTAssertThrowsError(try Validation.clock(s)) }
    }
    func testNullAndUnicodeLimit() {
        var t = input(); t.title = "abc\0def"; XCTAssertThrowsError(try t.validated())
        t.title = String(repeating:"é",count:181); XCTAssertThrowsError(try t.validated())
    }
    func testBooleanNotAcceptedAsMinutes() {
        let json = #"{"title":"x","project":"p","result":"","minutes":true,"priority":2,"due_date":""}"#
        XCTAssertThrowsError(try JSONDecoder().decode(TaskInput.self,from:Data(json.utf8)))
    }
    func testPythonTimestamps() {
        XCTAssertNotNil(PlannerClock.timestampDate("2026-09-12T10:30:00+00:00"))
        XCTAssertNotNil(PlannerClock.timestampDate("2026-09-12T10:30:00.123456+00:00"))
    }
}

final class SchedulerTests:XCTestCase {
    func testBusyMergeClipAndDashes() throws {
        XCTAssertEqual(try Scheduler.busy("09:00–10:30\n10:20 — 11:00\n13:00-14:00",start:600,end:720),[BusyInterval(600,660)])
    }
    func testInvalidBusy() {
        for raw in ["hello","11:00-10:00","10:00-11:00-12:00","25:00-26:00"] {
            XCTAssertThrowsError(try Scheduler.busy(raw,start:600,end:720))
        }
    }
    func testTwoHours() throws {
        let p = try Scheduler.make(tasks:[task(minutes:60),task(2,minutes:60)],settings:settings())
        XCTAssertEqual(p.work_minutes,100); XCTAssertEqual(p.remaining_minutes,20); XCTAssertEqual(p.blocks.last?.end,"12:00")
    }
    func testCompletedExcluded() throws {
        let p = try Scheduler.make(tasks:[task(status:"done")],settings:settings())
        XCTAssertTrue(p.blocks.isEmpty); XCTAssertEqual(p.work_minutes,0)
    }
    func testProjectFilter() throws {
        var s = settings(); s.project = "Учёба"
        let p = try Scheduler.make(tasks:[task(),task(2,project:"Учёба")],settings:s)
        XCTAssertEqual(p.blocks.filter{$0.kind == "work"}.map(\.task_id),[2])
    }
    func testDeadlineBeforePriority() throws {
        let p = try Scheduler.make(tasks:[task(priority:1),task(2,priority:3,due:"2026-09-11")],settings:settings())
        XCTAssertEqual(p.blocks.first?.task_id,2)
    }
    func testFullyBusy() throws {
        var s = settings(); s.busy = "08:00-18:00"
        let p = try Scheduler.make(tasks:[task()],settings:s)
        XCTAssertEqual(p.work_minutes,0); XCTAssertEqual(p.remaining_minutes,30)
    }
    func testNoTrailingBreakAfterLastTask() throws {
        let p = try Scheduler.make(tasks:[task(minutes:30)],settings:settings())
        XCTAssertEqual(p.blocks.count,1)
    }
    func testInvalidWindowAndFocus() {
        var s = settings(); s.end = "09:00"
        XCTAssertThrowsError(try Scheduler.make(tasks:[],settings:s))
        s = settings(); s.focus = 14; XCTAssertThrowsError(try Scheduler.make(tasks:[],settings:s))
        s = settings(); s.pause = -1; XCTAssertThrowsError(try Scheduler.make(tasks:[],settings:s))
    }
    func testDuplicateIDsRejected() {
        XCTAssertThrowsError(try Scheduler.make(tasks:[task(),task()],settings:settings()))
    }
    func testRandomizedConservationAndNonOverlap() throws {
        var seed:UInt64 = 18
        func next(_ upper:Int) -> Int { seed = seed &* 6364136223846793005 &+ 1; return Int((seed >> 32) % UInt64(upper)) }
        for _ in 0..<500 {
            let tasks = (0..<next(13)).map { task(Int64($0+1),minutes:5+next(196),priority:1+next(3)) }
            var s = settings(); s.start = "09:00"; s.end = "18:00"; s.focus = 15+next(106); s.pause = next(31)
            s.busy = "10:10-10:45\n12:00-13:05\n15:30-16:20"
            let p = try Scheduler.make(tasks:tasks,settings:s)
            var last = 540; var scheduled:[Int64:Int] = [:]
            for b in p.blocks {
                let start = try Validation.clock(b.start), end = try Validation.clock(b.end)
                XCTAssertGreaterThanOrEqual(start,last); XCTAssertGreaterThan(end,start); XCTAssertLessThanOrEqual(end,1080)
                XCTAssertEqual(b.minutes,end-start)
                if b.kind == "work",let id = b.task_id { scheduled[id,default:0] += b.minutes; XCTAssertLessThanOrEqual(b.minutes,s.focus) }
                last = end
            }
            let left = Dictionary(uniqueKeysWithValues:p.remaining.map{($0.task_id,$0.minutes)})
            for t in tasks { XCTAssertEqual(scheduled[t.id,default:0]+left[t.id,default:0],t.minutes) }
            XCTAssertEqual(p.work_minutes+p.remaining_minutes,tasks.reduce(0){$0+$1.minutes})
        }
    }
}

final class StoreTests:XCTestCase {
    var directory:URL!
    var url:URL { directory.appendingPathComponent("planner.sqlite3") }
    var store:PlannerStore!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try PlannerStore(url:url,backupBeforeNative:false)
    }
    override func tearDownWithError() throws { store = nil; try FileManager.default.removeItem(at:directory) }
    func export() throws -> [String:Any] { try XCTUnwrap(JSONSerialization.jsonObject(with:store.exportJSON()) as? [String:Any]) }
    func testPersistAndStatus() throws {
        let id = try store.addTask(input())
        let second = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertEqual(try second.tasks().first?.title,input().title)
        try second.setStatus(id:id,status:"done"); XCTAssertNotNil(try store.tasks().first?.completed_at)
        try second.setStatus(id:id,status:"todo"); XCTAssertNil(try store.tasks().first?.completed_at)
    }
    func testDraftConfirmationIdempotent() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let draft = try XCTUnwrap(store.messages().first?.drafts.first)
        XCTAssertTrue(try store.tasks().isEmpty)
        let a = try store.addTask(input(),draftID:draft.id)
        let b = try store.addTask(input(),draftID:draft.id)
        XCTAssertEqual(a,b); XCTAssertEqual(try store.tasks().count,1)
        XCTAssertEqual(try store.messages().first?.drafts.first?.status,"saved")
    }
    func testDiscardCannotBeSaved() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let id = try XCTUnwrap(store.messages().first?.drafts.first?.id)
        try store.discardDraft(id:id)
        XCTAssertThrowsError(try store.addTask(input(),draftID:id))
        XCTAssertTrue(try store.tasks().isEmpty)
    }
    func testEditedDraftIsPersisted() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let id = try XCTUnwrap(store.messages().first?.drafts.first?.id)
        var edited = input(45); edited.title = "Редакция пользователя"
        try store.addTask(edited,draftID:id)
        XCTAssertEqual(try store.messages().first?.drafts.first?.task,edited)
    }
    func testEditInvalidatesOnlyReferencedPlans() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        var other = settings(); other.day = "2026-09-13"; other.project = "Другое"
        try store.savePlan(other)
        try store.updateTask(id:id,input:input(45))
        XCTAssertNil(try store.plan(day:"2026-09-12")); XCTAssertNotNil(try store.plan(day:"2026-09-13"))
    }
    func testPlanInvalidationUsesRowKeyInsteadOfEmbeddedDay() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        try executeSQL(at:url,sql:"""
        UPDATE plans SET plan_json=replace(plan_json,'\"day\":\"2026-09-12\"','\"day\":\"2026-09-13\"')
        WHERE day='2026-09-12';
        """)

        try store.updateTask(id:id,input:input(45))
        XCTAssertNil(try store.plan(day:"2026-09-12"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),0)
    }
    func testCorruptPlanCacheIsRemovedWhileTaskEditSucceedsAtomically() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        var corrupt = settings(); corrupt.day = "2026-09-13"; corrupt.project = "Другое"
        try store.savePlan(corrupt)
        var unaffected = settings(); unaffected.day = "2026-09-14"; unaffected.project = "Другое"
        try store.savePlan(unaffected)
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='{' WHERE day='2026-09-13'")

        try store.updateTask(id:id,input:input(45))
        XCTAssertEqual(try store.tasks().first?.minutes,45)
        XCTAssertNil(try store.plan(day:"2026-09-12"))
        XCTAssertNil(try store.plan(day:"2026-09-13"))
        XCTAssertNotNil(try store.plan(day:"2026-09-14"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM events"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),1)
    }
    func testCorruptPlanCacheIsRemovedWhileArchiveSucceedsAtomically() throws {
        let id = try store.addTask(input())
        try store.savePlan(settings())
        var corrupt = settings(); corrupt.day = "2026-09-13"; corrupt.project = "Другое"
        try store.savePlan(corrupt)
        var unaffected = settings(); unaffected.day = "2026-09-14"; unaffected.project = "Другое"
        try store.savePlan(unaffected)
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='not-json' WHERE day='2026-09-13'")

        try store.setStatus(id:id,status:"archived")
        XCTAssertEqual(try store.tasks(includeArchived:true).first?.status,"archived")
        XCTAssertNil(try store.plan(day:"2026-09-12"))
        XCTAssertNil(try store.plan(day:"2026-09-13"))
        XCTAssertNotNil(try store.plan(day:"2026-09-14"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM events"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM plans"),1)
    }
    func testCompletionRetainsPlan() throws {
        let id = try store.addTask(input()); try store.savePlan(settings())
        try store.setStatus(id:id,status:"done")
        XCTAssertNotNil(try store.plan(day:"2026-09-12"))
    }
    func testNewTaskDoesNotSilentlyReplan() throws {
        try store.addTask(input()); let plan = try store.savePlan(settings())
        try store.addTask(input())
        XCTAssertEqual(try store.plan(day:plan.day),plan)
    }
    func testArchiveRetainsExport() throws {
        let id = try store.addTask(input()); try store.savePlan(settings())
        try store.setStatus(id:id,status:"archived")
        XCTAssertTrue(try store.tasks().isEmpty); XCTAssertNil(try store.plan(day:"2026-09-12"))
        let data = try export(); XCTAssertEqual((data["tasks"] as? [[String:Any]])?.count,1)
        XCTAssertEqual((data["events"] as? [[String:Any]])?.count,2)
    }
    func testArchivedTaskCanBeRestoredWithSetStatus() throws {
        let id = try store.addTask(input())
        try store.setStatus(id:id,status:"archived")
        XCTAssertEqual(try store.tasks(includeArchived:true).first?.status,"archived")
        try store.setStatus(id:id,status:"todo")
        XCTAssertEqual(try store.tasks().first?.id,id)
        XCTAssertEqual(try store.tasks().first?.status,"todo")
    }
    func testMessageOrderAndLimits() throws {
        for n in 0..<90 { try store.addMessage(role:"user",content:"\(n)") }
        let messages = try store.messages()
        XCTAssertEqual(messages.count,80); XCTAssertEqual(messages.first?.content,"10"); XCTAssertEqual(messages.last?.content,"89")
        XCTAssertEqual((try export()["messages"] as? [[String:Any]])?.count,90)
    }
    func testInvalidDraftsAtomic() throws {
        XCTAssertThrowsError(try store.addMessage(role:"assistant",content:"Шаг",drafts:[input(),input(0)]))
        XCTAssertTrue(try store.messages().isEmpty)
        XCTAssertThrowsError(try store.addTask(input(),draftID:999))
        XCTAssertTrue(try store.tasks().isEmpty)
    }
    func testUnknownStatusAndTask() {
        XCTAssertThrowsError(try store.setStatus(id:1,status:"oops"))
        XCTAssertThrowsError(try store.updateTask(id:999,input:input()))
        XCTAssertThrowsError(try store.setStatus(id:999,status:"done"))
    }
    func testBackupAndNoOverwrite() throws {
        try store.addTask(input()); try store.addMessage(role:"user",content:"Личная запись")
        let backup = directory.appendingPathComponent("copy.sqlite3")
        try store.backup(to:backup)
        XCTAssertEqual(try permissions(backup),0o600)
        let copy = try PlannerStore(url:backup,backupBeforeNative:false)
        XCTAssertEqual(try store.tasks(),try copy.tasks()); XCTAssertEqual(try store.messages(),try copy.messages())
        XCTAssertThrowsError(try store.backup(to:backup))
    }
    func testSecureExportAndNoOverwrite() throws {
        try store.addTask(input())
        let destination = directory.appendingPathComponent("export.json")
        try store.exportJSON(to:destination)
        XCTAssertEqual(try permissions(destination),0o600)
        let original = try Data(contentsOf:destination)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with:original) as? [String:Any])
        XCTAssertThrowsError(try store.exportJSON(to:destination))
        XCTAssertEqual(try Data(contentsOf:destination),original)
    }
    func testCorruptPlanStillAllowsRecoveryExportAndBackup() throws {
        try store.addTask(input())
        try store.savePlan(settings())
        store = nil
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='{'")

        let recoveryStore = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertThrowsError(try recoveryStore.plan(day:"2026-09-12"))
        let exported = try XCTUnwrap(JSONSerialization.jsonObject(with:recoveryStore.exportJSON()) as? [String:Any])
        XCTAssertEqual((exported["tasks"] as? [[String:Any]])?.count,1)
        XCTAssertEqual((exported["plans"] as? [[String:Any]])?.first?["plan_json"] as? String,"{")

        let copyURL = directory.appendingPathComponent("recovery-copy.sqlite3")
        try recoveryStore.backup(to:copyURL)
        XCTAssertEqual(try permissions(copyURL),0o600)
        let copy = try PlannerStore(url:copyURL,backupBeforeNative:false)
        XCTAssertEqual(try copy.tasks().count,1)
        XCTAssertThrowsError(try copy.plan(day:"2026-09-12"))
    }
    func testFirstNativeLaunchBacksUpOnce() throws {
        try store.addTask(input())
        let native = try PlannerStore(url:url)
        XCTAssertNotNil(native.initialBackupURL)
        let second = try PlannerStore(url:url)
        XCTAssertNil(second.initialBackupURL)
        let backup = try PlannerStore(url:XCTUnwrap(native.initialBackupURL),backupBeforeNative:false)
        XCTAssertEqual(try backup.tasks(),try native.tasks())
    }
    func testReplacingDatabaseInvalidatesNativeBackupMarker() throws {
        try store.addTask(input())
        var firstNative:PlannerStore? = try PlannerStore(url:url)
        XCTAssertNotNil(firstNative?.initialBackupURL)
        store = nil
        firstNative = nil

        let replacementURL = directory.appendingPathComponent("replacement.sqlite3")
        var replacement:PlannerStore? = try PlannerStore(url:replacementURL,backupBeforeNative:false)
        var replacementInput = input(); replacementInput.title = "Задача из замены"
        _ = try replacement?.addTask(replacementInput)
        replacement = nil
        try FileManager.default.removeItem(at:url)
        try FileManager.default.moveItem(at:replacementURL,to:url)

        let reopened = try PlannerStore(url:url)
        let backupURL = try XCTUnwrap(reopened.initialBackupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.tasks().first?.title,"Задача из замены")
        XCTAssertNil(try PlannerStore(url:url).initialBackupURL)
    }
    func testLegacyNativeMarkerTriggersOneReplacementBackup() throws {
        let marker = directory.appendingPathComponent(".native-v03-initialized")
        try Data("Native 0.3 initialized. Backup, when required, completed before writes.\n".utf8).write(to:marker)
        let migrated = try PlannerStore(url:url)
        XCTAssertNotNil(migrated.initialBackupURL)
        XCTAssertTrue(String(decoding:try Data(contentsOf:marker),as:UTF8.self).hasPrefix("AndreyPlanner native marker v3\n"))
        XCTAssertNil(try PlannerStore(url:url).initialBackupURL)
    }
    func testReplacingDatabaseContentsOnSameInodeInvalidatesMarker() throws {
        try store.addTask(input())
        var firstNative:PlannerStore? = try PlannerStore(url:url)
        XCTAssertNotNil(firstNative?.initialBackupURL)
        store = nil
        firstNative = nil

        let originalInode = try fileNumber(url)
        let replacementURL = directory.appendingPathComponent("same-inode-replacement.sqlite3")
        var replacement:PlannerStore? = try PlannerStore(url:replacementURL,backupBeforeNative:false)
        var replacementInput = input(); replacementInput.title = "Задача после перезаписи"
        _ = try replacement?.addTask(replacementInput)
        replacement = nil
        try Data(contentsOf:replacementURL).write(to:url)
        XCTAssertEqual(try fileNumber(url),originalInode)

        let reopened = try PlannerStore(url:url)
        let backupURL = try XCTUnwrap(reopened.initialBackupURL)
        let backup = try PlannerStore(url:backupURL,backupBeforeNative:false)
        XCTAssertEqual(try backup.tasks().first?.title,"Задача после перезаписи")
    }
    func testFutureSchemaRejectedWithoutDowngrade() throws {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        sqlite3_exec(handle,"PRAGMA user_version=99",nil,nil,nil); sqlite3_close(handle)
        XCTAssertThrowsError(try PlannerStore(url:url))
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        var statement:OpaquePointer?
        sqlite3_prepare_v2(handle,"PRAGMA user_version",-1,&statement,nil); sqlite3_step(statement)
        XCTAssertEqual(sqlite3_column_int(statement,0),99)
        sqlite3_finalize(statement); sqlite3_close(handle)
    }
    func testV1MigrationBacksUpBeforeWritesEvenWhenNativeBackupIsDisabled() throws {
        _ = try store.addTask(input())
        let originalDatabaseID = try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))
        store = nil
        try executeSQL(at:url,sql:"PRAGMA user_version=1")

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),2)
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try migrated.tasks().count,1)
        XCTAssertEqual(try textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"),originalDatabaseID)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
    }
    func testPythonV0SchemaMigratesToV2WithoutLosingData() throws {
        _ = try store.addTask(input())
        try store.addMessage(role:"user",content:"Из Python")
        store = nil
        try executeSQL(at:url,sql:"""
        DROP INDEX idx_drafts_message_id;
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        PRAGMA user_version=0;
        """)

        let migrated = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try migrated.tasks().count,1)
        XCTAssertEqual(try migrated.messages().first?.content,"Из Python")
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),2)
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA application_id"),0x41504C4E)
        XCTAssertTrue(isHexDatabaseID(try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))))
        XCTAssertEqual(try intScalar(at:backupURL,sql:"PRAGMA user_version"),0)
        XCTAssertFalse(try tableNames(at:backupURL).contains("app_metadata"))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
    }
    func testMigrationStopsBeforeWritesWhenMandatoryBackupFails() throws {
        store = nil
        try executeSQL(at:url,sql:"PRAGMA user_version=1")
        let blockedPath = directory.appendingPathComponent("Backups")
        XCTAssertTrue(FileManager.default.createFile(atPath:blockedPath.path,contents:Data("blocked".utf8)))

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),1)
    }
    func testMarkerFailureRollsBackMigrationBeforeCommit() throws {
        store = nil
        try executeSQL(at:url,sql:"PRAGMA user_version=1")
        let marker = directory.appendingPathComponent(".native-v03-initialized",isDirectory:true)
        try FileManager.default.createDirectory(at:marker,withIntermediateDirectories:false)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:true))
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),1)
        let backups = try FileManager.default.contentsOfDirectory(
            at:directory.appendingPathComponent("Backups"),includingPropertiesForKeys:nil
        )
        XCTAssertEqual(backups.count,1)
        XCTAssertEqual(try intScalar(at:backups[0],sql:"PRAGMA user_version"),1)
    }
    func testOrphanDraftIsRejectedBeforeMigrationWithoutWrites() throws {
        store = nil
        try executeSQL(at:url,sql:"""
        PRAGMA user_version=1;
        INSERT INTO drafts(message_id,task_json,status) VALUES(999,'{}','pending');
        """)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("нарушенные связи"))
        }
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM drafts WHERE message_id=999"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testInvalidOrMissingDatabaseIDsAreBackedUpAndRepaired() throws {
        store = nil
        let corruptValues:[String?] = [nil,"",String(repeating:"a",count:31),String(repeating:"a",count:33),
                                        String(repeating:"g",count:32),String(repeating:"é",count:16)]
        for (index,value) in corruptValues.enumerated() {
            let candidate = directory.appendingPathComponent("invalid-id-\(index).sqlite3")
            var candidateStore:PlannerStore? = try PlannerStore(url:candidate,backupBeforeNative:false)
            candidateStore = nil
            if let value {
                try executeSQL(at:candidate,sql:"UPDATE app_metadata SET value='\(value)' WHERE key='database_id'")
            } else {
                try executeSQL(at:candidate,sql:"DELETE FROM app_metadata WHERE key='database_id'")
            }

            candidateStore = try PlannerStore(url:candidate,backupBeforeNative:false)
            let backupURL = try XCTUnwrap(candidateStore?.initialBackupURL)
            let repaired = try XCTUnwrap(textScalar(at:candidate,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))
            XCTAssertTrue(isHexDatabaseID(repaired),"case \(index)")
            XCTAssertNotEqual(repaired,value,"case \(index)")
            XCTAssertEqual(try textScalar(at:backupURL,sql:"SELECT value FROM app_metadata WHERE key='database_id'"),value)
            candidateStore = nil
        }
    }
    func testDatabaseIDRepairUpdatesMarkerAndDoesNotRepeatBackup() throws {
        store = nil
        try executeSQL(at:url,sql:"UPDATE app_metadata SET value='' WHERE key='database_id'")

        let repaired = try PlannerStore(url:url)
        XCTAssertNotNil(repaired.initialBackupURL)
        let identifier = try XCTUnwrap(textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"))
        XCTAssertTrue(isHexDatabaseID(identifier))
        let marker = directory.appendingPathComponent(".native-v03-initialized")
        XCTAssertEqual(try Data(contentsOf:marker),Data("AndreyPlanner native marker v3\ndatabase_id=\(identifier)\n".utf8))
        XCTAssertNil(try PlannerStore(url:url).initialBackupURL)
    }
    func testMalformedDraftIndexIsBackedUpThenRepaired() throws {
        store = nil
        try executeSQL(at:url,sql:"""
        DROP INDEX idx_drafts_message_id;
        CREATE UNIQUE INDEX idx_drafts_message_id ON drafts(message_id);
        """)

        let repaired = try PlannerStore(url:url,backupBeforeNative:false)
        let backupURL = try XCTUnwrap(repaired.initialBackupURL)
        let query = "SELECT \"unique\" FROM pragma_index_list('drafts') WHERE name='idx_drafts_message_id'"
        XCTAssertEqual(try intScalar(at:backupURL,sql:query),1)
        XCTAssertEqual(try intScalar(at:url,sql:query),0)
    }
    func testUppercase32HexDatabaseIDIsAcceptedWithoutRepair() throws {
        store = nil
        let uppercase = String(repeating:"A1",count:16)
        try executeSQL(at:url,sql:"UPDATE app_metadata SET value='\(uppercase)' WHERE key='database_id'")
        let reopened = try PlannerStore(url:url,backupBeforeNative:false)
        XCTAssertNil(reopened.initialBackupURL)
        XCTAssertEqual(try textScalar(at:url,sql:"SELECT value FROM app_metadata WHERE key='database_id'"),uppercase)
    }
    func testExistingEmptySQLiteIsInitialized() throws {
        let empty = directory.appendingPathComponent("empty.sqlite3")
        XCTAssertTrue(FileManager.default.createFile(atPath:empty.path,contents:Data()))
        let recovered = try PlannerStore(url:empty,backupBeforeNative:false)
        let backup = try XCTUnwrap(recovered.initialBackupURL)
        XCTAssertEqual(try permissions(backup),0o600)
        XCTAssertEqual(try intScalar(at:backup,sql:"PRAGMA user_version"),0)
        XCTAssertEqual(try recovered.addTask(input()),1)
        XCTAssertEqual(try recovered.tasks().count,1)
    }
    func testDatabasePopulatedAfterAtomicReservationIsBackedUpBeforeMigration() throws {
        let fixture = directory.appendingPathComponent("race-fixture.sqlite3")
        var fixtureStore:PlannerStore? = try PlannerStore(url:fixture,backupBeforeNative:false)
        var sentinel = input(); sentinel.title = "Данные конкурирующего процесса"
        _ = try fixtureStore?.addTask(sentinel)
        fixtureStore = nil
        try executeSQL(at:fixture,sql:"""
        DROP INDEX idx_drafts_message_id;
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        PRAGMA user_version=1;
        """)
        let fixtureData = try Data(contentsOf:fixture)
        let candidate = directory.appendingPathComponent("race-target/planner.sqlite3")

        let migrated = try PlannerStore(
            url:candidate,backupBeforeNative:false,
            afterFileReservationForTesting:{ try fixtureData.write(to:candidate) }
        )
        let backup = try XCTUnwrap(migrated.initialBackupURL)
        XCTAssertEqual(try intScalar(at:backup,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try textScalar(at:backup,sql:"SELECT title FROM tasks LIMIT 1"),sentinel.title)
        XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),2)
        XCTAssertEqual(try migrated.tasks().first?.title,sentinel.title)
    }
    func testDatabasePathReplacementBeforeSQLiteOpenIsRejectedWithoutWrites() throws {
        let replacement = directory.appendingPathComponent("replacement.sqlite3")
        try executeSQL(at:replacement,sql:"CREATE TABLE sentinel(value TEXT); INSERT INTO sentinel VALUES('safe'); PRAGMA user_version=1;")
        let replacementData = try Data(contentsOf:replacement)
        let candidate = directory.appendingPathComponent("replacement-race/planner.sqlite3")

        XCTAssertThrowsError(try PlannerStore(
            url:candidate,backupBeforeNative:false,
            afterFileReservationForTesting:{
                try FileManager.default.removeItem(at:candidate)
                try replacementData.write(to:candidate)
            }
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("заменён"))
        }
        XCTAssertEqual(try tableNames(at:candidate),["sentinel"])
        XCTAssertEqual(try textScalar(at:candidate,sql:"SELECT value FROM sentinel"),"safe")
        XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
    }
    func testPlannerStoreRejectsDatabaseSymlink() throws {
        let link = directory.appendingPathComponent("linked.sqlite3")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:url)

        XCTAssertThrowsError(try PlannerStore(url:link,backupBeforeNative:false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("обычный файл"))
        }
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),2)
    }
    func testExactPartialPlannerSchemaIsCompleted() throws {
        let partial = directory.appendingPathComponent("partial.sqlite3")
        try executeSQL(at:partial,sql:"""
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT NOT NULL,
          content TEXT NOT NULL, created_at TEXT NOT NULL
        );
        """)
        let recovered = try PlannerStore(url:partial,backupBeforeNative:false)
        try recovered.addMessage(role:"user",content:"После восстановления")
        _ = try recovered.addTask(input())
        XCTAssertEqual(try recovered.messages().count,1)
        XCTAssertEqual(try recovered.tasks().count,1)
    }
    func testForeignAndMalformedPartialSQLiteAreRejectedWithoutWrites() throws {
        let foreign = directory.appendingPathComponent("foreign.sqlite3")
        try executeSQL(at:foreign,sql:"CREATE TABLE contacts(id INTEGER PRIMARY KEY, name TEXT);")
        XCTAssertThrowsError(try PlannerStore(url:foreign,backupBeforeNative:false))
        XCTAssertEqual(try tableNames(at:foreign),["contacts"])

        let malformed = directory.appendingPathComponent("malformed.sqlite3")
        try executeSQL(at:malformed,sql:"CREATE TABLE tasks(id INTEGER PRIMARY KEY, title TEXT);")
        XCTAssertThrowsError(try PlannerStore(url:malformed,backupBeforeNative:false))
        XCTAssertEqual(try tableNames(at:malformed),["tasks"])
    }
    func testUnexpectedUniqueConstraintIsRejectedWithoutWritesOrBackup() throws {
        store = nil
        try executeSQL(at:url,sql:"""
        DROP TABLE tasks;
        CREATE TABLE tasks (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          title TEXT NOT NULL UNIQUE ON CONFLICT REPLACE,
          project TEXT NOT NULL, result TEXT NOT NULL,
          minutes INTEGER NOT NULL CHECK(minutes BETWEEN 5 AND 480),
          priority INTEGER NOT NULL CHECK(priority BETWEEN 1 AND 3),
          due_date TEXT NOT NULL DEFAULT '',
          status TEXT NOT NULL DEFAULT 'todo' CHECK(status IN ('todo','done','archived')),
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT
        );
        INSERT INTO tasks(title,project,result,minutes,priority,due_date,status,created_at,updated_at)
        VALUES('sentinel','p','r',30,2,'','todo','now','now');
        """)

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM tasks WHERE title='sentinel'"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_index_list('tasks')"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testUnexpectedExplicitIndexIsRejectedWithoutWritesOrBackup() throws {
        store = nil
        try executeSQL(at:url,sql:"CREATE INDEX extra_tasks_title ON tasks(title)")

        XCTAssertThrowsError(try PlannerStore(url:url,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:url,sql:"SELECT count(*) FROM pragma_index_list('tasks')"),1)
        XCTAssertEqual(try intScalar(at:url,sql:"PRAGMA user_version"),2)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("Backups").path))
    }
    func testMissingDraftForeignKeyIsRejectedForEverySupportedVersion() throws {
        for version in [Int64(0),1,2] {
            let candidate = try foreignKeyCase(name:"missing-v\(version)",version:version,foreignKey:nil)
            XCTAssertThrowsError(try PlannerStore(url:candidate,backupBeforeNative:false)) { error in
                XCTAssertTrue(error.localizedDescription.contains("drafts.message_id"))
            }
            XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),version)
            XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM pragma_foreign_key_list('drafts')"),0)
            XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
        }
    }
    func testWrongDraftForeignKeyTargetsAreRejectedForEverySupportedVersion() throws {
        let wrongTargets = [
            "FOREIGN KEY(message_id) REFERENCES messages(created_at)",
            "FOREIGN KEY(message_id) REFERENCES tasks(id)"
        ]
        for version in [Int64(0),1,2] {
            for (target,definition) in wrongTargets.enumerated() {
                let candidate = try foreignKeyCase(name:"wrong-v\(version)-\(target)",version:version,foreignKey:definition)
                XCTAssertThrowsError(try PlannerStore(url:candidate,backupBeforeNative:false)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("drafts.message_id"))
                }
                XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),version)
                XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
            }
        }
    }
    func testOrphanWithoutDeclaredForeignKeyIsRejectedWithoutWritesOrBackup() throws {
        let candidate = try foreignKeyCase(name:"orphan-no-fk",version:1,foreignKey:nil,orphan:true)
        XCTAssertThrowsError(try PlannerStore(url:candidate,backupBeforeNative:false))
        XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),1)
        XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM drafts WHERE message_id=999"),1)
        XCTAssertFalse(FileManager.default.fileExists(atPath:candidate.deletingLastPathComponent().appendingPathComponent("Backups").path))
    }
    func testCorrectFiveTableLegacyForeignKeyMigratesFromV0AndV1() throws {
        let expected = "FOREIGN KEY(message_id) REFERENCES messages(id)"
        for version in [Int64(0),1] {
            let candidate = try foreignKeyCase(name:"valid-legacy-v\(version)",version:version,foreignKey:expected)
            let migrated = try PlannerStore(url:candidate,backupBeforeNative:false)
            XCTAssertNotNil(migrated.initialBackupURL)
            XCTAssertEqual(try intScalar(at:candidate,sql:"PRAGMA user_version"),2)
            XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM pragma_foreign_key_list('drafts')"),1)
            XCTAssertEqual(try intScalar(at:candidate,sql:"SELECT count(*) FROM pragma_foreign_key_check"),0)
        }
    }
    func testNewDatabaseUsesSchemaVersionTwoAndDraftIndex() throws {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle,"PRAGMA index_info(idx_drafts_message_id)",-1,&statement,nil),SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement),SQLITE_ROW)
        XCTAssertEqual(String(cString:sqlite3_column_text(statement,2)),"message_id")
        var version:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle,"PRAGMA user_version",-1,&version,nil),SQLITE_OK)
        defer { sqlite3_finalize(version) }
        XCTAssertEqual(sqlite3_step(version),SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(version,0),2)
    }
    func testSQLInjectionTextRemainsData() throws {
        var t = input(); t.title = "'); DROP TABLE tasks; --"; t.result = "<script>alert(1)</script>"
        try store.addTask(t)
        XCTAssertEqual(try store.tasks().first?.input,t)
    }
    func testSimultaneousDraftConfirmation() throws {
        try store.addMessage(role:"assistant",content:"Шаг",drafts:[input()])
        let id = try XCTUnwrap(store.messages().first?.drafts.first?.id)
        let second = try PlannerStore(url:url,backupBeforeNative:false)
        let group = DispatchGroup()
        let errors = LockedErrors()
        for i in 0..<8 {
            let target = i%2 == 0 ? store! : second
            group.enter(); DispatchQueue.global().async {
                defer { group.leave() }
                do { _ = try target.addTask(input(),draftID:id) } catch { errors.add(error) }
            }
        }
        XCTAssertEqual(group.wait(timeout:.now()+20),.success)
        XCTAssertEqual(errors.count,0); XCTAssertEqual(try store.tasks().count,1)
    }
    private func permissions(_ url:URL) throws -> Int {
        let value = try XCTUnwrap(FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? NSNumber)
        return value.intValue & 0o777
    }
    private func fileNumber(_ url:URL) throws -> UInt64 {
        let value = try XCTUnwrap(FileManager.default.attributesOfItem(atPath:url.path)[.systemFileNumber] as? NSNumber)
        return value.uint64Value
    }
    private func executeSQL(at url:URL, sql:String) throws {
        var handle:OpaquePointer?
        guard sqlite3_open(url.path,&handle) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось создать тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
    }
    private func foreignKeyCase(name:String,version:Int64,foreignKey:String?,orphan:Bool = false) throws -> URL {
        let caseDirectory = directory.appendingPathComponent(name,isDirectory:true)
        let candidate = caseDirectory.appendingPathComponent("planner.sqlite3")
        do { _ = try PlannerStore(url:candidate,backupBeforeNative:false) }
        let constraint = foreignKey.map { ", \($0)" } ?? ""
        let orphanSQL = orphan ? "INSERT INTO drafts(message_id,task_json,status) VALUES(999,'{}','pending');" : ""
        let legacySQL = version < 2 ? """
        DROP TABLE app_metadata;
        PRAGMA application_id=0;
        """ : "CREATE INDEX idx_drafts_message_id ON drafts(message_id);"
        try executeSQL(at:candidate,sql:"""
        DROP INDEX IF EXISTS idx_drafts_message_id;
        ALTER TABLE drafts RENAME TO original_drafts;
        CREATE TABLE drafts (
          id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL,
          task_json TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', task_id INTEGER\(constraint)
        );
        INSERT INTO drafts(id,message_id,task_json,status,task_id)
          SELECT id,message_id,task_json,status,task_id FROM original_drafts;
        DROP TABLE original_drafts;
        \(orphanSQL)
        \(legacySQL)
        PRAGMA user_version=\(version);
        """)
        return candidate
    }
    private func tableNames(at url:URL) throws -> [String] {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",-1,&statement,nil) == SQLITE_OK,
              let statement else { throw PlannerError.storage(String(cString:sqlite3_errmsg(handle))) }
        defer { sqlite3_finalize(statement) }
        var names:[String] = []
        while sqlite3_step(statement) == SQLITE_ROW { names.append(String(cString:sqlite3_column_text(statement,0))) }
        return names
    }
    private func intScalar(at url:URL,sql:String) throws -> Int64 {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK, let statement else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw PlannerError.storage("Тестовый запрос не вернул строку.") }
        return sqlite3_column_int64(statement,0)
    }
    private func textScalar(at url:URL,sql:String) throws -> String? {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK, let statement else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement,0) else { return nil }
        return String(cString:text)
    }
    private func isHexDatabaseID(_ value:String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 32 && bytes.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}
private final class LockedErrors:@unchecked Sendable {
    private let lock = NSLock(); private var values:[Error] = []
    func add(_ error:Error) { lock.lock(); values.append(error); lock.unlock() }
    var count:Int { lock.lock(); defer { lock.unlock() }; return values.count }
}

final class ModelTests:XCTestCase {
    func wrapped(_ inner:String,reason:String = "stop") throws -> Data {
        try JSONSerialization.data(withJSONObject:["message":["content":inner],"done_reason":reason])
    }
    func testStructuredReplyValidation() throws {
        let inner = String(decoding:try JSONEncoder().encode(ModelReply(reply:"Проверь шаг.",tasks:[input()])),as:UTF8.self)
        let answer = try OllamaClient.parseReply(wrapped(inner))
        XCTAssertEqual(answer.tasks.count,1); XCTAssertEqual(answer.reply,"Проверь шаг.")
    }
    func testBadResponsesRejected() throws {
        for raw in ["nonsense","{}",#"{"reply":"ok","tasks":[{"minutes":0}]}"#,#"{"reply":"","tasks":[]}"#] {
            XCTAssertThrowsError(try OllamaClient.parseReply(wrapped(raw)))
        }
    }
    func testLengthAndTooManyDraftsRejected() throws {
        XCTAssertThrowsError(try OllamaClient.parseReply(wrapped(#"{"reply":"ok","tasks":[]}"#,reason:"length")))
        let data = try JSONEncoder().encode(ModelReply(reply:"ok",tasks:Array(repeating:input(),count:9)))
        XCTAssertThrowsError(try OllamaClient.parseReply(wrapped(String(decoding:data,as:UTF8.self))))
    }
    func testPayloadHasNoToolsAndCorrectSettings() throws {
        let data = try OllamaClient.payload(message:"Проверить звук",history:[],tasks:[],day:"2026-09-12",time:"10:00")
        let p = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(p["model"] as? String,"qwen3:4b")
        XCTAssertEqual(p["stream"] as? Bool,false); XCTAssertEqual(p["think"] as? Bool,false); XCTAssertNil(p["tools"])
        XCTAssertEqual((p["options"] as? [String:Any])?["num_ctx"] as? Int,8192)
        XCTAssertNotNil(p["format"])
    }
    func testContextIsBoundedAndExcludesNotices() throws {
        let history = (0..<10).map{ChatMessage(id:Int64($0),role:$0 == 8 ? "notice" : "user",content:String(repeating:"x",count:2500))}
        let tasks = (1...40).map{task(Int64($0))}
        let p = try XCTUnwrap(JSONSerialization.jsonObject(with:OllamaClient.payload(message:"z",history:history,tasks:tasks,day:"2026-09-12",time:"10:00")) as? [String:Any])
        let m = try XCTUnwrap(p["messages"] as? [[String:String]])
        XCTAssertEqual(m.count,7); XCTAssertEqual(m[1]["content"]?.count,2200)
        XCTAssertFalse(m.contains{$0["role"] == "notice"})
        let system = try XCTUnwrap(m.first?["content"])
        XCTAssertFalse(system.contains("\"id\":31"))
    }
    func testAsyncMockTransport() async throws {
        let response = try wrapped(#"{"reply":"Проверь шаг.","tasks":[]}"#)
        let client = OllamaClient { request in
            XCTAssertEqual(request.url?.absoluteString,"http://127.0.0.1:11434/api/chat")
            XCTAssertEqual(request.timeoutInterval,240)
            return response
        }
        let answer = try await client.chat(message:"x",history:[],tasks:[],day:"2026-09-12",time:"10:00")
        XCTAssertTrue(answer.tasks.isEmpty)
    }
    func testHealthWithModelMissing() async {
        let client = OllamaClient { _ in Data(#"{"models":[]}"#.utf8) }
        let result = await client.health()
        XCTAssertTrue(result.connected); XCTAssertFalse(result.ready)
    }
    func testHealthWithModelPresent() async {
        let client = OllamaClient { _ in Data(#"{"models":[{"name":"qwen3:4b"}]}"#.utf8) }
        let result = await client.health(); XCTAssertTrue(result.ready)
    }
    func testInvalidModelNeverAutomaticallyCreatesTask() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let store = try PlannerStore(url:directory.appendingPathComponent("db.sqlite3"),backupBeforeNative:false)
        try store.addMessage(role:"user",content:"Проверить звук")
        let client = OllamaClient { _ in throw PlannerError.model("Нет связи") }
        do { _ = try await client.chat(message:"Проверить звук",history:[],tasks:[],day:"2026-09-12",time:"10:00"); XCTFail("Expected error") }
        catch { try store.addMessage(role:"notice",content:error.localizedDescription) }
        XCTAssertEqual(try store.messages().first?.role,"user"); XCTAssertTrue(try store.tasks().isEmpty)
    }
}
