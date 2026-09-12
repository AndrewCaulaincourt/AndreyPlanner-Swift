import Foundation
import CSQLite
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private enum SQLValue {
    case text(String), int(Int64), null
}

private struct SQLiteFileIdentity:Equatable {
    let device:UInt64
    let inode:UInt64
}

private func regularFileIdentity(of descriptor:Int32) throws -> SQLiteFileIdentity {
    var information = stat()
    #if canImport(Darwin)
    let result = Darwin.fstat(descriptor,&information)
    #elseif canImport(Glibc)
    let result = Glibc.fstat(descriptor,&information)
    #endif
    guard result == 0 else {
        throw PlannerError.storage("Не удалось проверить открытый файл: \(String(cString:strerror(errno))).")
    }
    let kind = mode_t(information.st_mode) & mode_t(S_IFMT)
    guard kind == mode_t(S_IFREG) else {
        throw PlannerError.storage("Открытый путь не является обычным файлом.")
    }
    return SQLiteFileIdentity(device:UInt64(information.st_dev),inode:UInt64(information.st_ino))
}

private func sqliteFileIdentity(at url:URL) throws -> SQLiteFileIdentity {
    var information = stat()
    var result:Int32 = -1
    var callError:Int32 = 0
    url.withUnsafeFileSystemRepresentation { path in
        guard let path else { callError = EINVAL; return }
        #if canImport(Darwin)
        result = Darwin.lstat(path,&information)
        #elseif canImport(Glibc)
        result = Glibc.lstat(path,&information)
        #endif
        if result != 0 { callError = errno }
    }
    guard result == 0 else {
        throw PlannerError.storage(
            "Не удалось проверить файл базы: \(String(cString:strerror(callError)))."
        )
    }
    let kind = mode_t(information.st_mode) & mode_t(S_IFMT)
    guard kind == mode_t(S_IFREG) else {
        throw PlannerError.storage("Путь базы должен указывать на обычный файл, а не ссылку или специальный объект.")
    }
    return SQLiteFileIdentity(device:UInt64(information.st_dev),inode:UInt64(information.st_ino))
}

private func validateSQLiteFileIdentity(_ expected:SQLiteFileIdentity, at url:URL) throws {
    guard try sqliteFileIdentity(at:url) == expected else {
        throw PlannerError.storage("Файл базы был заменён другим процессом. Операция безопасно остановлена.")
    }
}

private enum SecureDestination {
    private static func fileError(_ prefix:String, code:Int32) -> PlannerError {
        PlannerError.storage("\(prefix): \(String(cString:strerror(code))).")
    }
    static func syncDirectory(at url:URL) throws {
        var descriptor:Int32 = -1
        var openError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { openError = EINVAL; return }
            #if canImport(Darwin)
            descriptor = Darwin.open(path,O_RDONLY | O_CLOEXEC)
            #elseif canImport(Glibc)
            descriptor = Glibc.open(path,O_RDONLY | O_CLOEXEC | O_DIRECTORY)
            #endif
            if descriptor < 0 { openError = errno }
        }
        guard descriptor >= 0 else {
            throw fileError("Не удалось открыть каталог для надёжной записи",code:openError)
        }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(descriptor)
            #elseif canImport(Glibc)
            _ = Glibc.close(descriptor)
            #endif
        }
        #if canImport(Darwin)
        let result = Darwin.fsync(descriptor)
        #elseif canImport(Glibc)
        let result = Glibc.fsync(descriptor)
        #endif
        guard result == 0 else {
            throw fileError("Не удалось надёжно записать каталог",code:errno)
        }
    }
    static func reserveSQLiteFileIfMissing(at url:URL) throws -> Bool {
        var descriptor:Int32 = -1
        var openError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { openError = EINVAL; return }
            #if canImport(Darwin)
            descriptor = Darwin.open(path,O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC,mode_t(0o600))
            #elseif canImport(Glibc)
            descriptor = Glibc.open(path,O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC,mode_t(0o600))
            #endif
            if descriptor < 0 { openError = errno }
        }
        if descriptor < 0 {
            if openError == EEXIST { return false }
            throw fileError("Не удалось безопасно зарезервировать файл базы",code:openError)
        }
        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen {
                #if canImport(Darwin)
                _ = Darwin.close(descriptor)
                #elseif canImport(Glibc)
                _ = Glibc.close(descriptor)
                #endif
            }
            // Never unlink this published database path on failure: another
            // initializer may already have opened and populated it.
        }
        #if canImport(Darwin)
        guard Darwin.fchmod(descriptor,mode_t(0o600)) == 0 else {
            throw fileError("Не удалось ограничить доступ к файлу базы",code:errno)
        }
        guard Darwin.fsync(descriptor) == 0 else {
            throw fileError("Не удалось надёжно создать файл базы",code:errno)
        }
        let closeResult = Darwin.close(descriptor)
        #elseif canImport(Glibc)
        guard Glibc.fchmod(descriptor,mode_t(0o600)) == 0 else {
            throw fileError("Не удалось ограничить доступ к файлу базы",code:errno)
        }
        guard Glibc.fsync(descriptor) == 0 else {
            throw fileError("Не удалось надёжно создать файл базы",code:errno)
        }
        let closeResult = Glibc.close(descriptor)
        #endif
        descriptorIsOpen = false
        guard closeResult == 0 else {
            throw fileError("Не удалось закрыть файл базы",code:errno)
        }
        try syncDirectory(at:url.deletingLastPathComponent())
        return true
    }
    static func withExclusiveFile<T>(at url:URL, _ body:(Int32) throws -> T) throws -> T {
        var descriptor:Int32 = -1
        var openError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { openError = EINVAL; return }
            #if canImport(Darwin)
            descriptor = Darwin.open(path,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,mode_t(0o600))
            #elseif canImport(Glibc)
            descriptor = Glibc.open(path,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,mode_t(0o600))
            #endif
            if descriptor < 0 { openError = errno }
        }
        guard descriptor >= 0 else {
            if openError == EEXIST {
                throw PlannerError.storage("Файл уже существует. Выбери другое имя.")
            }
            throw fileError("Не удалось безопасно создать файл",code:openError)
        }
        var descriptorIsOpen = true
        var keepFile = false
        var createdIdentity:SQLiteFileIdentity?
        defer {
            if descriptorIsOpen {
                #if canImport(Darwin)
                _ = Darwin.close(descriptor)
                #elseif canImport(Glibc)
                _ = Glibc.close(descriptor)
                #endif
            }
            if !keepFile, let createdIdentity,
               (try? sqliteFileIdentity(at:url)) == createdIdentity {
                try? FileManager.default.removeItem(at:url)
            }
        }
        createdIdentity = try regularFileIdentity(of:descriptor)
        #if canImport(Darwin)
        guard Darwin.fchmod(descriptor,mode_t(0o600)) == 0 else {
            throw fileError("Не удалось ограничить доступ к файлу",code:errno)
        }
        #elseif canImport(Glibc)
        guard Glibc.fchmod(descriptor,mode_t(0o600)) == 0 else {
            throw fileError("Не удалось ограничить доступ к файлу",code:errno)
        }
        #endif
        let result = try body(descriptor)
        #if canImport(Darwin)
        guard Darwin.fsync(descriptor) == 0 else { throw fileError("Не удалось записать файл",code:errno) }
        let closeResult = Darwin.close(descriptor)
        #elseif canImport(Glibc)
        guard Glibc.fsync(descriptor) == 0 else { throw fileError("Не удалось записать файл",code:errno) }
        let closeResult = Glibc.close(descriptor)
        #endif
        descriptorIsOpen = false
        guard closeResult == 0 else { throw fileError("Не удалось закрыть файл",code:errno) }
        guard let createdIdentity else {
            throw PlannerError.storage("Не удалось проверить созданный файл.")
        }
        try validateSQLiteFileIdentity(createdIdentity,at:url)
        try syncDirectory(at:url.deletingLastPathComponent())
        keepFile = true
        return result
    }
    static func copyContents(of sourceURL:URL, to destination:Int32) throws {
        var source:Int32 = -1
        var openError:Int32 = 0
        sourceURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { openError = EINVAL; return }
            #if canImport(Darwin)
            source = Darwin.open(path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            #elseif canImport(Glibc)
            source = Glibc.open(path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            #endif
            if source < 0 { openError = errno }
        }
        guard source >= 0 else { throw fileError("Не удалось открыть временную копию",code:openError) }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(source)
            #elseif canImport(Glibc)
            _ = Glibc.close(source)
            #endif
        }
        _ = try regularFileIdentity(of:source)
        var buffer = [UInt8](repeating:0,count:64 * 1024)
        let capacity = buffer.count
        while true {
            let count:Int
            #if canImport(Darwin)
            count = buffer.withUnsafeMutableBytes { Darwin.read(source,$0.baseAddress,capacity) }
            #elseif canImport(Glibc)
            count = buffer.withUnsafeMutableBytes { Glibc.read(source,$0.baseAddress,capacity) }
            #endif
            if count < 0 {
                if errno == EINTR { continue }
                throw fileError("Не удалось прочитать временную копию",code:errno)
            }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written:Int
                #if canImport(Darwin)
                written = buffer.withUnsafeBytes {
                    Darwin.write(destination,$0.baseAddress!.advanced(by:offset),count-offset)
                }
                #elseif canImport(Glibc)
                written = buffer.withUnsafeBytes {
                    Glibc.write(destination,$0.baseAddress!.advanced(by:offset),count-offset)
                }
                #endif
                if written < 0 {
                    if errno == EINTR { continue }
                    throw fileError("Не удалось записать резервную копию",code:errno)
                }
                guard written > 0 else { throw PlannerError.storage("Не удалось записать резервную копию.") }
                offset += written
            }
        }
    }
    static func write(_ data:Data, to url:URL) throws {
        try withExclusiveFile(at:url) { descriptor in
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    #if canImport(Darwin)
                    let count = Darwin.write(descriptor,bytes.baseAddress!.advanced(by:offset),bytes.count-offset)
                    #elseif canImport(Glibc)
                    let count = Glibc.write(descriptor,bytes.baseAddress!.advanced(by:offset),bytes.count-offset)
                    #endif
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw fileError("Не удалось записать файл",code:errno)
                    }
                    guard count > 0 else { throw PlannerError.storage("Не удалось записать файл.") }
                    offset += count
                }
            }
        }
    }
}

private struct SQLiteColumnSignature:Equatable {
    let name:String, type:String
    let notNull:Bool
    let defaultSQL:String?
    let primaryKey:Int64
}
private struct SQLiteForeignKeySignature:Equatable {
    let id:Int64, sequence:Int64
    let parentTable:String, sourceColumn:String, targetColumn:String
    let onUpdate:String, onDelete:String, match:String
}

private let plannerTableDDLBody:[String:String] = [
    "tasks":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL, project TEXT NOT NULL, result TEXT NOT NULL,
      minutes INTEGER NOT NULL CHECK(minutes BETWEEN 5 AND 480),
      priority INTEGER NOT NULL CHECK(priority BETWEEN 1 AND 3),
      due_date TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'todo' CHECK(status IN ('todo','done','archived')),
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT
    )
    """,
    "messages":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT NOT NULL,
      content TEXT NOT NULL, created_at TEXT NOT NULL
    )
    """,
    "drafts":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL,
      task_json TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', task_id INTEGER,
      FOREIGN KEY(message_id) REFERENCES messages(id)
    )
    """,
    "plans":"""
    (day TEXT PRIMARY KEY, plan_json TEXT NOT NULL)
    """,
    "events":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER,
      kind TEXT NOT NULL, details TEXT NOT NULL, created_at TEXT NOT NULL
    )
    """,
    "app_metadata":"""
    (
      key TEXT PRIMARY KEY, value TEXT NOT NULL
    )
    """
]

private func canonicalSQLTokens(_ sql:String) throws -> [String] {
    let characters = Array(sql)
    var index = 0
    var result:[String] = []
    while index < characters.count {
        let character = characters[index]
        if character.isWhitespace { index += 1; continue }
        if character == "-", index + 1 < characters.count, characters[index + 1] == "-" {
            throw PlannerError.storage("Комментарии в определении таблицы не поддерживаются. Исходный файл не изменён.")
        }
        if character == "/", index + 1 < characters.count, characters[index + 1] == "*" {
            throw PlannerError.storage("Комментарии в определении таблицы не поддерживаются. Исходный файл не изменён.")
        }
        if character == "\"" || character == "`" || character == "[" || character == "]" {
            throw PlannerError.storage("Кавычки идентификаторов в определении таблицы не поддерживаются. Исходный файл не изменён.")
        }
        if character == "'" {
            index += 1
            var literal = ""
            var closed = false
            while index < characters.count {
                if characters[index] == "'" {
                    if index + 1 < characters.count, characters[index + 1] == "'" {
                        literal.append("'")
                        index += 2
                        continue
                    }
                    index += 1
                    closed = true
                    break
                }
                literal.append(characters[index])
                index += 1
            }
            guard closed else {
                throw PlannerError.storage("Повреждена строка в определении таблицы. Исходный файл не изменён.")
            }
            result.append("literal:\(literal)")
            continue
        }
        if character.isLetter || character.isNumber || character == "_" {
            let start = index
            repeat { index += 1 }
            while index < characters.count &&
                    (characters[index].isLetter || characters[index].isNumber || characters[index] == "_")
            result.append("word:" + String(characters[start..<index]).lowercased())
            continue
        }
        if index + 1 < characters.count {
            let pair = String([character,characters[index + 1]])
            if ["<=",">=","!=","<>","=="].contains(pair) {
                result.append(pair)
                index += 2
                continue
            }
        }
        result.append(String(character))
        index += 1
    }
    if result.last == ";" { result.removeLast() }
    return result
}

private let plannerApplicationID:Int64 = 0x41504C4E // "APLN"
private let plannerSchemaVersion:Int64 = 2
private let plannerMetadataTable = "app_metadata"
private func nativeMarkerData(databaseID:String) -> Data {
    Data("AndreyPlanner native marker v3\ndatabase_id=\(databaseID)\n".utf8)
}
private enum DatabaseIDState:Equatable {
    case missing, invalid
    case valid(String)
}
private func isValidDatabaseID(_ value:String) -> Bool {
    let bytes = Array(value.utf8)
    return bytes.count == 32 && bytes.allSatisfy {
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
    }
}
private let plannerSchema:[String:[SQLiteColumnSignature]] = [
    "tasks":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"title",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"project",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"result",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"minutes",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"priority",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"due_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"status",type:"TEXT",notNull:true,defaultSQL:"'todo'",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"completed_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "messages":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"role",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"content",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "drafts":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"message_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"task_json",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"status",type:"TEXT",notNull:true,defaultSQL:"'pending'",primaryKey:0),
        .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "plans":[
        .init(name:"day",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"plan_json",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "events":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"details",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "app_metadata":[
        .init(name:"key",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"value",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ]
]

private final class SQLiteConnection {
    var handle: OpaquePointer?
    init(url: URL, create: Bool = true, readOnly: Bool = false) throws {
        precondition(!(create && readOnly))
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        let flags = access | SQLITE_OPEN_FULLMUTEX | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Не удалось открыть SQLite."
            if let handle { sqlite3_close(handle) }; handle = nil
            throw PlannerError.storage(message)
        }
        sqlite3_busy_timeout(handle, 10_000)
        try exec("PRAGMA foreign_keys=ON")
    }
    deinit { if let handle { sqlite3_close(handle) } }
    var lastID: Int64 { sqlite3_last_insert_rowid(handle) }
    private func failure() -> PlannerError {
        .storage("Не удалось сохранить или прочитать базу: \(String(cString: sqlite3_errmsg(handle))).")
    }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func statement(_ sql: String, _ args: [SQLValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else { throw failure() }
        do {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (i, value) in args.enumerated() {
                let pos = Int32(i+1); let code: Int32
                switch value {
                case .text(let s): code = s.withCString { sqlite3_bind_text(stmt, pos, $0, -1, transient) }
                case .int(let n): code = sqlite3_bind_int64(stmt, pos, n)
                case .null: code = sqlite3_bind_null(stmt, pos)
                }
                guard code == SQLITE_OK else { throw failure() }
            }
            return stmt
        } catch { sqlite3_finalize(stmt); throw error }
    }
    func run(_ sql: String, _ args: [SQLValue] = []) throws {
        let stmt = try statement(sql,args); defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }
    func rows(_ sql: String, _ args: [SQLValue] = []) throws -> [[String:Any]] {
        let stmt = try statement(sql,args); defer { sqlite3_finalize(stmt) }
        var result: [[String:Any]] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw failure() }
            var row: [String:Any] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt,i))
                switch sqlite3_column_type(stmt,i) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(stmt,i)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt,i)
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(stmt,i))
                    if let p = sqlite3_column_text(stmt,i) { row[name] = String(decoding: UnsafeBufferPointer(start:p,count:count),as:UTF8.self) }
                    else { row[name] = "" }
                default: row[name] = NSNull()
                }
            }
            result.append(row)
        }
        return result
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do { let value = try body(); try exec("COMMIT"); return value }
        catch { try? exec("ROLLBACK"); throw error }
    }
    private func tableColumns(_ table:String) throws -> [SQLiteColumnSignature] {
        let sql:String
        switch table {
        case "tasks": sql = "PRAGMA table_xinfo(tasks)"
        case "messages": sql = "PRAGMA table_xinfo(messages)"
        case "drafts": sql = "PRAGMA table_xinfo(drafts)"
        case "plans": sql = "PRAGMA table_xinfo(plans)"
        case "events": sql = "PRAGMA table_xinfo(events)"
        case "app_metadata": sql = "PRAGMA table_xinfo(app_metadata)"
        default: throw PlannerError.storage("Файл SQLite не является базой AndreyPlanner: обнаружена посторонняя таблица.")
        }
        return try rows(sql).map { row in
            guard let name = row["name"] as? String, let type = row["type"] as? String,
                  let notNull = row["notnull"] as? Int64, let primaryKey = row["pk"] as? Int64,
                  let hidden = row["hidden"] as? Int64, hidden == 0 else {
                throw PlannerError.storage("Не удалось проверить структуру базы. Исходный файл не изменён.")
            }
            return SQLiteColumnSignature(name:name,type:type.uppercased(),notNull:notNull != 0,
                                         defaultSQL:row["dflt_value"] as? String,primaryKey:primaryKey)
        }
    }
    private func validateTableDDL(_ table:String) throws {
        guard let expected = plannerTableDDLBody[table],
              let sql = try rows(
                "SELECT sql FROM sqlite_schema WHERE type='table' AND name=? LIMIT 1",[.text(table)]
              ).first?["sql"] as? String else {
            throw PlannerError.storage("Не удалось проверить определение таблицы \(table). Исходный файл не изменён.")
        }
        let expectedSQL = "CREATE TABLE \(table) \(expected)"
        guard try canonicalSQLTokens(sql) == canonicalSQLTokens(expectedSQL) else {
            throw PlannerError.storage("Таблица \(table) имеет несовместимые ограничения. Исходный файл не изменён.")
        }
    }
    private func validateIndexInventory(for table:String) throws {
        let indexes = try rows("PRAGMA index_list(\(table))")
        func commonFields(_ row:[String:Any]) -> (name:String,unique:Int64,origin:String,partial:Int64)? {
            guard let name = row["name"] as? String, let unique = row["unique"] as? Int64,
                  let origin = row["origin"] as? String, let partial = row["partial"] as? Int64 else {
                return nil
            }
            return (name,unique,origin.lowercased(),partial)
        }
        switch table {
        case "tasks","messages","events":
            guard indexes.isEmpty else {
                throw PlannerError.storage("Таблица \(table) содержит неожиданный индекс. Исходный файл не изменён.")
            }
        case "plans","app_metadata":
            let expectedColumn = table == "plans" ? "day" : "key"
            guard indexes.count == 1, let fields = commonFields(indexes[0]),
                  fields.unique == 1, fields.origin == "pk", fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == [expectedColumn] else {
                throw PlannerError.storage("Таблица \(table) содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "drafts":
            // The canonical named index was introduced in v2. Missing or malformed
            // variants with this exact identity are repairable after backup; every
            // other explicit or implicit index changes application semantics.
            guard indexes.count <= 1 else {
                throw PlannerError.storage("Таблица drafts содержит неожиданные индексы. Исходный файл не изменён.")
            }
            if let row = indexes.first {
                guard let fields = commonFields(row),
                      fields.name.lowercased() == "idx_drafts_message_id",
                      fields.origin == "c" else {
                    throw PlannerError.storage("Таблица drafts содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
        default:
            throw PlannerError.storage("Не удалось проверить индексы базы. Исходный файл не изменён.")
        }
    }
    private func validateDraftForeignKeyDefinition() throws {
        let actual = try rows("PRAGMA foreign_key_list(drafts)").map { row -> SQLiteForeignKeySignature in
            guard let id = row["id"] as? Int64, let sequence = row["seq"] as? Int64,
                  let parentTable = row["table"] as? String, let sourceColumn = row["from"] as? String,
                  let targetColumn = row["to"] as? String, let onUpdate = row["on_update"] as? String,
                  let onDelete = row["on_delete"] as? String, let match = row["match"] as? String else {
                throw PlannerError.storage("Не удалось проверить связь черновиков. Исходный файл не изменён.")
            }
            return SQLiteForeignKeySignature(
                id:id,sequence:sequence,parentTable:parentTable.lowercased(),
                sourceColumn:sourceColumn.lowercased(),targetColumn:targetColumn.lowercased(),
                onUpdate:onUpdate.uppercased(),onDelete:onDelete.uppercased(),match:match.uppercased()
            )
        }
        // SQLite's foreign_key_list exposes actions and MATCH, but not whether a
        // constraint was declared DEFERRABLE. Validate every observable field.
        let expected = [SQLiteForeignKeySignature(
            id:0,sequence:0,parentTable:"messages",sourceColumn:"message_id",targetColumn:"id",
            onUpdate:"NO ACTION",onDelete:"NO ACTION",match:"NONE"
        )]
        guard actual == expected else {
            throw PlannerError.storage("Связь drafts.message_id → messages.id имеет несовместимую структуру. Исходный файл не изменён.")
        }
    }
    func validatePlannerSchema(version:Int64) throws {
        let applicationID = (try rows("PRAGMA application_id").first?["application_id"] as? Int64) ?? 0
        guard applicationID == 0 || applicationID == plannerApplicationID else {
            throw PlannerError.storage("Файл SQLite принадлежит другому приложению. Исходный файл не изменён.")
        }
        let objects = try rows("SELECT type,name,tbl_name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'")
        let expectedTables = Set(plannerSchema.keys)
        var existingTables = Set<String>()
        for object in objects {
            guard let type = object["type"] as? String, let name = object["name"] as? String,
                  let table = object["tbl_name"] as? String else {
                throw PlannerError.storage("Не удалось проверить структуру базы. Исходный файл не изменён.")
            }
            switch type {
            case "table":
                guard expectedTables.contains(name) else {
                    throw PlannerError.storage("Файл SQLite не является базой AndreyPlanner: обнаружена посторонняя таблица. Исходный файл не изменён.")
                }
                existingTables.insert(name)
            case "index":
                guard expectedTables.contains(table) else {
                    throw PlannerError.storage("Файл SQLite не является базой AndreyPlanner: обнаружен посторонний индекс. Исходный файл не изменён.")
                }
            default:
                throw PlannerError.storage("Файл SQLite не является базой AndreyPlanner: обнаружен посторонний объект схемы. Исходный файл не изменён.")
            }
        }
        for table in existingTables {
            guard try tableColumns(table) == plannerSchema[table] else {
                throw PlannerError.storage("Таблица \(table) имеет несовместимую структуру. Исходный файл не изменён.")
            }
            if table == "drafts" { try validateDraftForeignKeyDefinition() }
            try validateTableDDL(table)
            try validateIndexInventory(for:table)
        }
        let legacyTables = expectedTables.subtracting([plannerMetadataTable])
        // Version 0 may be an empty file left by sqlite3_open or an interrupted legacy
        // initialization. Only an exact subset of our schema is safe to complete.
        guard version == 0 || existingTables == expectedTables || existingTables == legacyTables else {
            throw PlannerError.storage("База AndreyPlanner имеет неполную схему. Исходный файл не изменён.")
        }
    }
    func databaseIDState() throws -> DatabaseIDState {
        let exists = try rows("SELECT 1 AS found FROM sqlite_master WHERE type='table' AND name='app_metadata' LIMIT 1")
        guard !exists.isEmpty else { return .missing }
        guard let value = try rows("SELECT value FROM app_metadata WHERE key='database_id' LIMIT 1").first?["value"] as? String else {
            return .missing
        }
        return isValidDatabaseID(value) ? .valid(value) : .invalid
    }
    func draftMessageIndexIsValid() throws -> Bool {
        let metadata = try rows("PRAGMA index_list(drafts)").first { $0["name"] as? String == "idx_drafts_message_id" }
        guard metadata?["unique"] as? Int64 == 0,
              metadata?["origin"] as? String == "c",
              metadata?["partial"] as? Int64 == 0 else { return false }
        let entries = try rows("PRAGMA index_xinfo(idx_drafts_message_id)")
        guard entries.count == 2 else { return false }
        func integer(_ key:String, in row:[String:Any]) -> Int64? { row[key] as? Int64 }
        let key = entries[0], rowID = entries[1]
        return integer("seqno",in:key) == 0 && integer("cid",in:key) == 1 &&
            key["name"] as? String == "message_id" && integer("desc",in:key) == 0 &&
            (key["coll"] as? String)?.uppercased() == "BINARY" && integer("key",in:key) == 1 &&
            integer("seqno",in:rowID) == 1 && integer("cid",in:rowID) == -1 &&
            rowID["name"] is NSNull && integer("desc",in:rowID) == 0 &&
            (rowID["coll"] as? String)?.uppercased() == "BINARY" && integer("key",in:rowID) == 0
    }
    func validateDraftMessageIndex() throws {
        guard try draftMessageIndexIsValid() else {
            throw PlannerError.storage("Индекс черновиков имеет несовместимую структуру. Исходный файл не изменён.")
        }
    }
    func applicationID() throws -> Int64 {
        (try rows("PRAGMA application_id").first?["application_id"] as? Int64) ?? 0
    }
    func isPristineEmptyDatabase() throws -> Bool {
        let version = (try rows("PRAGMA user_version").first?["user_version"] as? Int64) ?? 0
        guard version == 0, try applicationID() == 0 else { return false }
        return try rows("SELECT 1 AS found FROM sqlite_master LIMIT 1").isEmpty
    }
    func validateForeignKeys() throws {
        let violations:[[String:Any]]
        do { violations = try rows("PRAGMA foreign_key_check") }
        catch {
            throw PlannerError.storage("Не удалось проверить связи в базе. Исходный файл не изменён: \(error.localizedDescription)")
        }
        guard violations.isEmpty else {
            let tables = Set(violations.compactMap { $0["table"] as? String }).sorted().joined(separator:", ")
            let suffix = tables.isEmpty ? "" : " (таблицы: \(tables))"
            throw PlannerError.storage("В базе обнаружены нарушенные связи\(suffix). Исходный файл не изменён.")
        }
    }
    private func migrateV0toV1() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS tasks (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          title TEXT NOT NULL, project TEXT NOT NULL, result TEXT NOT NULL,
          minutes INTEGER NOT NULL CHECK(minutes BETWEEN 5 AND 480),
          priority INTEGER NOT NULL CHECK(priority BETWEEN 1 AND 3),
          due_date TEXT NOT NULL DEFAULT '',
          status TEXT NOT NULL DEFAULT 'todo' CHECK(status IN ('todo','done','archived')),
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT
        );
        CREATE TABLE IF NOT EXISTS messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT NOT NULL,
          content TEXT NOT NULL, created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS drafts (
          id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL,
          task_json TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', task_id INTEGER,
          FOREIGN KEY(message_id) REFERENCES messages(id)
        );
        CREATE TABLE IF NOT EXISTS plans (day TEXT PRIMARY KEY, plan_json TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS events (
          id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER,
          kind TEXT NOT NULL, details TEXT NOT NULL, created_at TEXT NOT NULL
        );
        PRAGMA user_version=1;
        """)
    }
    private func configureV2(repairDatabaseID:Bool, repairDraftIndex:Bool) throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS app_metadata (
          key TEXT PRIMARY KEY, value TEXT NOT NULL
        );
        """)
        if repairDatabaseID {
            try exec("""
            INSERT INTO app_metadata(key,value) VALUES('database_id',lower(hex(randomblob(16))))
            ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            """)
        }
        if repairDraftIndex { try exec("DROP INDEX IF EXISTS idx_drafts_message_id") }
        try exec("""
        CREATE INDEX IF NOT EXISTS idx_drafts_message_id ON drafts(message_id);
        PRAGMA application_id=1095781454;
        """)
    }
    func migratePlannerSchema(from initialVersion:Int64, repairDatabaseID:Bool,
                              repairDraftIndex:Bool) throws {
        var version = initialVersion
        while version < plannerSchemaVersion {
            switch version {
            case 0:
                try migrateV0toV1()
                version = 1
                try validatePlannerSchema(version:version)
            case 1:
                try configureV2(repairDatabaseID:repairDatabaseID,
                                repairDraftIndex:repairDraftIndex)
                try exec("PRAGMA user_version=2")
                version = 2
            default:
                throw PlannerError.storage("Неизвестный путь миграции базы. Исходный файл не изменён.")
            }
        }
        if initialVersion == plannerSchemaVersion {
            try configureV2(repairDatabaseID:repairDatabaseID,
                            repairDraftIndex:repairDraftIndex)
        }
        try validatePlannerSchema(version:plannerSchemaVersion)
        try validateDraftMessageIndex()
        guard case .valid = try databaseIDState() else {
            throw PlannerError.storage("Не удалось создать корректный идентификатор базы. Исходный файл не изменён.")
        }
        try validateForeignKeys()
    }
    func backup(to url: URL) throws {
        let fm = FileManager.default
        let temporaryDirectory = fm.temporaryDirectory.appendingPathComponent(
            "AndreyPlanner-backup-\(UUID().uuidString)",isDirectory:true
        )
        try fm.createDirectory(at:temporaryDirectory,withIntermediateDirectories:false,
                               attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:temporaryDirectory) }
        let temporaryURL = temporaryDirectory.appendingPathComponent("snapshot.sqlite3")
        do {
            let target = try SQLiteConnection(url:temporaryURL)
            guard let b = sqlite3_backup_init(target.handle,"main",handle,"main") else { throw failure() }
            var code:Int32 = SQLITE_OK
            let deadline = Date().addingTimeInterval(10)
            repeat {
                code = sqlite3_backup_step(b,256)
                if code == SQLITE_BUSY || code == SQLITE_LOCKED { Thread.sleep(forTimeInterval:0.05) }
            } while (code == SQLITE_OK || code == SQLITE_BUSY || code == SQLITE_LOCKED) && Date() < deadline
            let finish = sqlite3_backup_finish(b)
            guard code == SQLITE_DONE && finish == SQLITE_OK else {
                throw PlannerError.storage("Резервную копию создать не удалось. Закрой старый планировщик и повтори запуск.")
            }
        }
        // Publish only through the already-open O_EXCL descriptor. No SQLite
        // connection reopens the user-selected path, so a rename race cannot make
        // the backup overwrite a different inode.
        try SecureDestination.withExclusiveFile(at:url) { descriptor in
            try SecureDestination.copyContents(of:temporaryURL,to:descriptor)
        }
    }
}

/// Synchronous local operations are serialized. No model/network operation holds this lock.
public final class PlannerStore: @unchecked Sendable {
    public let url: URL
    public private(set) var initialBackupURL: URL?
    private let db: SQLiteConnection
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    public static var defaultURL: URL {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AndreyPlanner/planner.sqlite3")
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/AndreyPlanner/planner.sqlite3")
        #endif
    }
    public convenience init(url: URL, backupBeforeNative: Bool = true) throws {
        try self.init(url:url,backupBeforeNative:backupBeforeNative,
                      afterFileReservationForTesting:nil)
    }
    init(url: URL, backupBeforeNative: Bool,
         afterFileReservationForTesting:(() throws -> Void)?) throws {
        self.url = url
        let fm = FileManager.default, parent = url.deletingLastPathComponent()
        try fm.createDirectory(at: parent,withIntermediateDirectories: true,attributes: [.posixPermissions:0o700])
        let createdByThisInitializer = try SecureDestination.reserveSQLiteFileIfMissing(at:url)
        let fileIdentity = try sqliteFileIdentity(at:url)
        try afterFileReservationForTesting?()
        try validateSQLiteFileIdentity(fileIdentity,at:url)
        db = try SQLiteConnection(url:url,create:false)
        try validateSQLiteFileIdentity(fileIdentity,at:url)
        // Anchor the future backup source to the same inode before taking the
        // initialization write reservation; never reopen its path during migration.
        let stableBackupSource = try SQLiteConnection(url:url,create:false,readOnly:true)
        try validateSQLiteFileIdentity(fileIdentity,at:url)

        var createdBackup:URL?
        var markerNeedsWrite = false
        let marker = parent.appendingPathComponent(".native-v03-initialized")
        try db.transaction {
            try validateSQLiteFileIdentity(fileIdentity,at:url)
            let version = (try db.rows("PRAGMA user_version").first?["user_version"] as? Int64) ?? 0
            guard version <= plannerSchemaVersion else {
                throw PlannerError.storage("База создана более новой версией. Она не изменена: нужен совместимый планировщик.")
            }
            // O_EXCL determines who created the path. The second check happens only
            // after BEGIN IMMEDIATE: if another process populated our reserved file
            // first, it is now treated as pre-existing and must be backed up.
            let isPristine = try db.isPristineEmptyDatabase()
            let hasPreexistingContent = !createdByThisInitializer || !isPristine
            if hasPreexistingContent {
                let check = try db.rows("PRAGMA integrity_check")
                guard check.count == 1, check.first?["integrity_check"] as? String == "ok" else {
                    throw PlannerError.storage("SQLite обнаружила проблему в базе. Исходный файл не заменён.")
                }
            }
            try db.validatePlannerSchema(version:version)
            try db.validateForeignKeys()

            let databaseIDState = try db.databaseIDState()
            let databaseID:String?
            if case .valid(let value) = databaseIDState { databaseID = value }
            else { databaseID = nil }
            let repairDatabaseID = databaseID == nil
            let repairDraftIndex = !(try db.draftMessageIndexIsValid())
            let repairApplicationID = (try db.applicationID()) == 0
            let requiresDatabaseWrite = version < plannerSchemaVersion || repairDatabaseID ||
                repairDraftIndex || repairApplicationID
            let expectedMarker = databaseID.map(nativeMarkerData(databaseID:))
            let markerMatches = expectedMarker.map { (try? Data(contentsOf:marker)) == $0 } ?? false
            markerNeedsWrite = backupBeforeNative && !markerMatches
            if hasPreexistingContent && (requiresDatabaseWrite || markerNeedsWrite) {
                let directory = parent.appendingPathComponent("Backups",isDirectory:true)
                try fm.createDirectory(at:directory,withIntermediateDirectories:true,
                                       attributes:[.posixPermissions:0o700])
                // Persist the Backups directory entry too. Always syncing avoids a
                // fileExists/create race if another process created it concurrently.
                try SecureDestination.syncDirectory(at:parent)
                let backup = directory.appendingPathComponent(
                    "before-native-\(PlannerClock.day())-\(UUID().uuidString).sqlite3"
                )
                // The primary handle owns the write reservation. A distinct
                // read-only handle can take a stable backup without self-deadlock.
                try validateSQLiteFileIdentity(fileIdentity,at:url)
                try stableBackupSource.backup(to:backup)
                try validateSQLiteFileIdentity(fileIdentity,at:url)
                createdBackup = backup
            }
            try validateSQLiteFileIdentity(fileIdentity,at:url)
            if requiresDatabaseWrite {
                try db.migratePlannerSchema(from:version,repairDatabaseID:repairDatabaseID,
                                            repairDraftIndex:repairDraftIndex)
            } else {
                try db.validatePlannerSchema(version:version)
                try db.validateDraftMessageIndex()
                try db.validateForeignKeys()
            }
            try validateSQLiteFileIdentity(fileIdentity,at:url)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            try validateSQLiteFileIdentity(fileIdentity,at:url)
            if markerNeedsWrite {
                guard case .valid(let databaseID) = try db.databaseIDState() else {
                    throw PlannerError.storage("Не удалось сохранить идентификатор базы после безопасной инициализации.")
                }
                try nativeMarkerData(databaseID:databaseID).write(to:marker,options:.atomic)
                try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:marker.path)
            }
            try validateSQLiteFileIdentity(fileIdentity,at:url)
        }
        // No fallible operation follows COMMIT: callers never observe an init
        // failure after a migration has already become durable.
        initialBackupURL = createdBackup
    }
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }
    private func decode<T:Decodable>(_ type: T.Type, row: [String:Any]) throws -> T {
        try decoder.decode(type,from:JSONSerialization.data(withJSONObject:row))
    }
    private func json<T:Encodable>(_ value:T) throws -> String { String(decoding:try encoder.encode(value),as:UTF8.self) }
    private func validID(_ id:Int64) throws {
        guard id > 0 else { throw PlannerError.invalid("Неверный идентификатор.") }
    }
    public func tasks(includeArchived:Bool = false) throws -> [PlannerTask] {
        try locked {
            try db.rows("SELECT * FROM tasks " + (includeArchived ? "" : "WHERE status!='archived' ") +
                        "ORDER BY CASE status WHEN 'todo' THEN 0 ELSE 1 END, priority, id DESC")
                .map { try decode(PlannerTask.self,row:$0) }
        }
    }
    public func messages(limit:Int = 80) throws -> [ChatMessage] {
        try locked {
            let rows = try db.rows("SELECT * FROM messages ORDER BY id DESC LIMIT ?",[.int(Int64(max(1,min(limit,10000))))])
            return try rows.reversed().map { raw in
                var row = raw; var drafts: [[String:Any]] = []
                guard let id = row["id"] as? Int64 else { throw PlannerError.storage("Повреждён идентификатор сообщения.") }
                for d in try db.rows("SELECT * FROM drafts WHERE message_id=? ORDER BY id",[.int(id)]) {
                    guard let text = d["task_json"] as? String else { throw PlannerError.storage("Повреждён черновик.") }
                    drafts.append(["id":d["id"] ?? NSNull(),"status":d["status"] ?? NSNull(),
                                   "task_id":d["task_id"] ?? NSNull(),"task":try JSONSerialization.jsonObject(with:Data(text.utf8))])
                }
                row["drafts"] = drafts; return try decode(ChatMessage.self,row:row)
            }
        }
    }
    @discardableResult public func addMessage(role:String, content:String, drafts:[TaskInput] = []) throws -> Int64 {
        guard ["user","assistant","notice"].contains(role) else { throw PlannerError.invalid("Неизвестная роль сообщения.") }
        let content = try Validation.text(content,name:"Сообщение",limit:role == "user" ? 4000 : 8000,required:true)
        guard drafts.count <= 8, drafts.isEmpty || role == "assistant" else { throw PlannerError.invalid("Некорректные предложения задач.") }
        let drafts = try drafts.map { try $0.validated() }
        return try locked { try db.transaction {
            try db.run("INSERT INTO messages(role,content,created_at) VALUES(?,?,?)",[.text(role),.text(content),.text(PlannerClock.now())])
            let id = db.lastID
            for t in drafts {
                try db.run("INSERT INTO drafts(message_id,task_json) VALUES(?,?)",[.int(id),.text(try json(t))])
            }
            return id
        } }
    }
    @discardableResult public func addTask(_ input:TaskInput, draftID:Int64? = nil) throws -> Int64 {
        let task = try input.validated()
        return try locked { try db.transaction {
            if let draftID {
                try validID(draftID)
                guard let d = try db.rows("SELECT * FROM drafts WHERE id=?",[.int(draftID)]).first else {
                    throw PlannerError.invalid("Черновик не найден.")
                }
                if d["status"] as? String == "saved", let id = d["task_id"] as? Int64 { return id }
                guard d["status"] as? String == "pending" else { throw PlannerError.invalid("Этот черновик уже отклонён.") }
            }
            let stamp = PlannerClock.now()
            try db.run("INSERT INTO tasks(title,project,result,minutes,priority,due_date,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                       [.text(task.title),.text(task.project),.text(task.result),.int(Int64(task.minutes)),.int(Int64(task.priority)),
                        .text(task.due_date),.text(stamp),.text(stamp)])
            let id = db.lastID
            try event(id,kind:"created",details:try json(task))
            if let draftID {
                try db.run("UPDATE drafts SET status='saved',task_id=?,task_json=? WHERE id=?",
                           [.int(id),.text(try json(task)),.int(draftID)])
            }
            return id
        } }
    }
    private func event(_ id:Int64,kind:String,details:String) throws {
        try db.run("INSERT INTO events(task_id,kind,details,created_at) VALUES(?,?,?,?)",
                   [.int(id),.text(kind),.text(details),.text(PlannerClock.now())])
    }
    private func invalidatePlans(_ taskID:Int64) throws {
        var affectedDays:[String] = []
        for row in try db.rows("SELECT day,plan_json FROM plans ORDER BY day") {
            guard let rowDay = row["day"] as? String, let raw = row["plan_json"] as? String else {
                throw PlannerError.storage("Повреждена запись плана. Задача и планы не изменены.")
            }
            guard let plan = try? decoder.decode(DayPlan.self,from:Data(raw.utf8)) else {
                // Plans are a rebuildable cache. Remove malformed cache rows in the
                // same transaction so they cannot block an unrelated task mutation.
                affectedDays.append(rowDay)
                continue
            }
            if plan.blocks.contains(where:{$0.task_id == taskID}) || plan.remaining.contains(where:{$0.task_id == taskID}) {
                affectedDays.append(rowDay)
            }
        }
        // Always bind the SQLite row key. The embedded plan.day may itself be stale.
        for day in affectedDays { try db.run("DELETE FROM plans WHERE day=?",[.text(day)]) }
    }
    public func updateTask(id:Int64,input:TaskInput) throws {
        try validID(id); let task = try input.validated()
        try locked { try db.transaction {
            guard let before = try db.rows("SELECT * FROM tasks WHERE id=? AND status!='archived'",[.int(id)]).first else {
                throw PlannerError.invalid("Задача не найдена.")
            }
            try db.run("UPDATE tasks SET title=?,project=?,result=?,minutes=?,priority=?,due_date=?,updated_at=? WHERE id=?",
                       [.text(task.title),.text(task.project),.text(task.result),.int(Int64(task.minutes)),.int(Int64(task.priority)),
                        .text(task.due_date),.text(PlannerClock.now()),.int(id)])
            try invalidatePlans(id)
            let after = try JSONSerialization.jsonObject(with:encoder.encode(task))
            let details = try JSONSerialization.data(withJSONObject:["before":before,"after":after])
            try event(id,kind:"edited",details:String(decoding:details,as:UTF8.self))
        } }
    }
    public func setStatus(id:Int64,status:String) throws {
        try validID(id)
        guard ["todo","done","archived"].contains(status) else { throw PlannerError.invalid("Неизвестный статус задачи.") }
        try locked { try db.transaction {
            guard let old = try db.rows("SELECT status FROM tasks WHERE id=?",[.int(id)]).first?["status"] as? String else {
                throw PlannerError.invalid("Задача не найдена.")
            }
            if old == status { return }
            let stamp = PlannerClock.now()
            try db.run("UPDATE tasks SET status=?,updated_at=?,completed_at=? WHERE id=?",
                       [.text(status),.text(stamp),status == "done" ? .text(stamp) : .null,.int(id)])
            if status == "archived" { try invalidatePlans(id) }
            try event(id,kind:"status",details:try json(["from":old,"to":status]))
        } }
    }
    public func discardDraft(id:Int64) throws {
        try validID(id)
        try locked { try db.run("UPDATE drafts SET status='discarded' WHERE id=? AND status='pending'",[.int(id)]) }
    }
    public func plan(day:String) throws -> DayPlan? {
        let day = try Validation.day(day)
        return try locked {
            guard let raw = try db.rows("SELECT plan_json FROM plans WHERE day=?",[.text(day)]).first?["plan_json"] as? String else { return nil }
            return try decoder.decode(DayPlan.self,from:Data(raw.utf8))
        }
    }
    @discardableResult public func savePlan(_ settings:PlanSettings) throws -> DayPlan {
        try locked { try db.transaction {
            let tasks = try db.rows("SELECT * FROM tasks WHERE status='todo'").map { try decode(PlannerTask.self,row:$0) }
            let plan = try Scheduler.make(tasks:tasks,settings:settings)
            try db.run("INSERT INTO plans(day,plan_json) VALUES(?,?) ON CONFLICT(day) DO UPDATE SET plan_json=excluded.plan_json",
                       [.text(plan.day),.text(try json(plan))])
            return plan
        } }
    }
    public func deletePlan(day:String) throws {
        let day = try Validation.day(day)
        try locked { try db.run("DELETE FROM plans WHERE day=?",[.text(day)]) }
    }
    public func exportJSON() throws -> Data {
        try locked { try db.transaction {
            var result:[String:Any] = ["schema_version":1,"exported_at":PlannerClock.now()]
            // Constant names only: no user text enters SQL identifiers.
            for table in ["tasks","messages","drafts","plans","events"] {
                result[table] = try db.rows("SELECT * FROM \(table)")
            }
            return try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        } }
    }
    public func exportJSON(to destination:URL) throws { try SecureDestination.write(try exportJSON(),to:destination) }
    public func backup(to destination:URL) throws { try locked { try db.backup(to:destination) } }
}
