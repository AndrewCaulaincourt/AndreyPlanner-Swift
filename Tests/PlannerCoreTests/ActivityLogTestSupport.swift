import Foundation
import XCTest
import CSQLite
@testable import PlannerCore

/// Isolated store fixture shared by the activity-log regression files.  It
/// never touches the user's application-support database.
final class ActivityLogTestContext {
    let directory: URL
    let databaseURL: URL
    let store: PlannerStore

    init(name:String = #function) throws {
        let safeName = name.replacingOccurrences(
            of:"[^A-Za-z0-9_-]",with:"-",options:.regularExpression
        )
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "andreyplanner-activity-\(safeName)-\(UUID().uuidString)",isDirectory:true
        )
        try FileManager.default.createDirectory(
            at:directory,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700]
        )
        databaseURL = directory.appendingPathComponent("planner.sqlite3")
        store = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        store.setAuthorizationPrincipal(.localAdministrator)
    }

    deinit { try? FileManager.default.removeItem(at:directory) }

    func project(_ name:String = "Activity project") throws -> PlannerProject {
        try store.createProject(input:ProjectInput(name:name)).project
    }

    func task(in project:PlannerProject,title:String = "Activity task") throws -> Int64 {
        try store.addTask(TaskInput(title:title,project:project.name))
    }
}

func activityLogJSONRoot(_ data:Data,file:StaticString = #filePath,line:UInt = #line) throws -> [String:Any] {
    try XCTUnwrap(
        JSONSerialization.jsonObject(with:data) as? [String:Any],file:file,line:line
    )
}

func activityLogExecuteSQL(at url:URL,sql:String) throws {
    var handle:OpaquePointer?
    guard sqlite3_open_v2(
        url.path,&handle,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil
    ) == SQLITE_OK,let handle else {
        defer { if let handle { sqlite3_close(handle) } }
        throw PlannerError.storage("Не удалось открыть тестовую SQLite-базу журнала активности.")
    }
    defer { sqlite3_close(handle) }
    guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
}

func activityLogScalar(at url:URL,sql:String) throws -> String? {
    var handle:OpaquePointer?
    guard sqlite3_open_v2(
        url.path,&handle,SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,nil
    ) == SQLITE_OK,let handle else {
        defer { if let handle { sqlite3_close(handle) } }
        throw PlannerError.storage("Не удалось прочитать тестовую SQLite-базу журнала активности.")
    }
    defer { sqlite3_close(handle) }
    var statement:OpaquePointer?
    guard sqlite3_prepare_v2(handle,sql,-1,&statement,nil) == SQLITE_OK,let statement else {
        throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    guard let text = sqlite3_column_text(statement,0) else { return nil }
    return String(cString:text)
}

final class ActivityLogLockedErrors:@unchecked Sendable {
    private let lock = NSLock()
    private var storage:[Error] = []

    func append(_ error:Error) {
        lock.lock(); defer { lock.unlock() }
        storage.append(error)
    }

    var values:[Error] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

