import Foundation
import CoreFoundation
import CryptoKit
import CSQLite
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private enum SQLValue {
    case text(String), int(Int64), blob(Data), null
}

private struct LegacyHierarchyDependency:Equatable {
    let taskID:Int64
    let predecessorID:Int64
}

private struct SQLiteFileIdentity:Equatable {
    let device:UInt64
    let inode:UInt64
}

private struct RegularFileMetadata:Equatable {
    let identity:SQLiteFileIdentity
    let size:Int64
    let linkCount:UInt64
    let modifiedSeconds:Int64
    let modifiedNanoseconds:Int64
    let changedSeconds:Int64
    let changedNanoseconds:Int64
}

private struct RegularFileCopy {
    let metadata:RegularFileMetadata
    let sha256:String

    var identity:SQLiteFileIdentity { metadata.identity }
    var size:Int64 { metadata.size }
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

private func regularFileMetadata(of descriptor:Int32) throws -> RegularFileMetadata {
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
    #if canImport(Darwin)
    let modifiedSeconds = Int64(information.st_mtimespec.tv_sec)
    let modifiedNanoseconds = Int64(information.st_mtimespec.tv_nsec)
    let changedSeconds = Int64(information.st_ctimespec.tv_sec)
    let changedNanoseconds = Int64(information.st_ctimespec.tv_nsec)
    #elseif canImport(Glibc)
    let modifiedSeconds = Int64(information.st_mtim.tv_sec)
    let modifiedNanoseconds = Int64(information.st_mtim.tv_nsec)
    let changedSeconds = Int64(information.st_ctim.tv_sec)
    let changedNanoseconds = Int64(information.st_ctim.tv_nsec)
    #endif
    return RegularFileMetadata(
        identity:SQLiteFileIdentity(device:UInt64(information.st_dev),inode:UInt64(information.st_ino)),
        size:Int64(information.st_size),linkCount:UInt64(information.st_nlink),
        modifiedSeconds:modifiedSeconds,modifiedNanoseconds:modifiedNanoseconds,
        changedSeconds:changedSeconds,changedNanoseconds:changedNanoseconds
    )
}

private func pathMetadata(at url:URL) throws -> (mode:mode_t,links:UInt64) {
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
        throw PlannerError.storage("Не удалось проверить путь: \(String(cString:strerror(callError))).")
    }
    return (mode_t(information.st_mode) & mode_t(S_IFMT),UInt64(information.st_nlink))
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
    static func ensurePrivateDirectory(at url:URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath:url.path) {
            try fm.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try syncDirectory(at:url.deletingLastPathComponent())
        }
        let metadata = try pathMetadata(at:url)
        guard metadata.mode == mode_t(S_IFDIR) else {
            throw PlannerError.storage("Каталог резервных копий заменён ссылкой или специальным объектом.")
        }
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:url.path)
    }
    static func isOwnedRegularFile(at url:URL) -> Bool {
        guard let metadata = try? pathMetadata(at:url) else { return false }
        return metadata.mode == mode_t(S_IFREG) && metadata.links == 1
    }
    static func regularMetadataIfPresent(at url:URL) throws -> RegularFileMetadata? {
        var descriptor:Int32 = -1
        var openError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { openError = EINVAL; return }
            #if canImport(Darwin)
            descriptor = Darwin.open(path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            #elseif canImport(Glibc)
            descriptor = Glibc.open(path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            #endif
            if descriptor < 0 { openError = errno }
        }
        if descriptor < 0,openError == ENOENT { return nil }
        guard descriptor >= 0 else {
            throw fileError("Не удалось безопасно открыть служебный файл SQLite",code:openError)
        }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(descriptor)
            #elseif canImport(Glibc)
            _ = Glibc.close(descriptor)
            #endif
        }
        let metadata = try regularFileMetadata(of:descriptor)
        guard metadata.linkCount == 1 else {
            throw PlannerError.storage("Служебный файл SQLite имеет дополнительные жёсткие ссылки.")
        }
        return metadata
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
    @discardableResult static func copyContents(
        of sourceURL:URL,to destination:Int32
    ) throws -> RegularFileCopy {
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
        let initialMetadata = try regularFileMetadata(of:source)
        guard initialMetadata.linkCount == 1 else {
            throw PlannerError.storage("Исходный файл имеет дополнительные жёсткие ссылки. Операция безопасно остановлена.")
        }
        var buffer = [UInt8](repeating:0,count:64 * 1024)
        let capacity = buffer.count
        var hasher = SHA256()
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
            hasher.update(data:Data(buffer[0..<count]))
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
        guard try regularFileMetadata(of:source) == initialMetadata else {
            throw PlannerError.storage("Исходный файл изменился во время чтения. Операция безопасно остановлена.")
        }
        return RegularFileCopy(
            metadata:initialMetadata,
            sha256:hasher.finalize().map { String(format:"%02x",$0) }.joined()
        )
    }
    static func replaceRawContents(of targetURL:URL,expectedIdentity:SQLiteFileIdentity,
                                   with sourceURL:URL) throws {
        var target:Int32 = -1
        var openError:Int32 = 0
        targetURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { openError = EINVAL; return }
            #if canImport(Darwin)
            target = Darwin.open(path,O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
            #elseif canImport(Glibc)
            target = Glibc.open(path,O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
            #endif
            if target < 0 { openError = errno }
        }
        guard target >= 0 else { throw fileError("Не удалось открыть рабочую базу для восстановления",code:openError) }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(target)
            #elseif canImport(Glibc)
            _ = Glibc.close(target)
            #endif
        }
        let metadata = try regularFileMetadata(of:target)
        guard metadata.identity == expectedIdentity,metadata.linkCount == 1 else {
            throw PlannerError.storage("Файл рабочей базы был заменён или имеет дополнительные ссылки.")
        }
        #if canImport(Darwin)
        guard Darwin.ftruncate(target,0) == 0 else { throw fileError("Не удалось очистить рабочую базу",code:errno) }
        #elseif canImport(Glibc)
        guard Glibc.ftruncate(target,0) == 0 else { throw fileError("Не удалось очистить рабочую базу",code:errno) }
        #endif
        try copyContents(of:sourceURL,to:target)
        #if canImport(Darwin)
        guard Darwin.fsync(target) == 0 else { throw fileError("Не удалось надёжно записать рабочую базу",code:errno) }
        #elseif canImport(Glibc)
        guard Glibc.fsync(target) == 0 else { throw fileError("Не удалось надёжно записать рабочую базу",code:errno) }
        #endif
        try validateSQLiteFileIdentity(expectedIdentity,at:targetURL)
        try syncDirectory(at:targetURL.deletingLastPathComponent())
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
    """,
    "task_hierarchy":"""
    (
      child_task_id INTEGER PRIMARY KEY,
      parent_task_id INTEGER NOT NULL,
      position INTEGER NOT NULL CHECK(position >= 0),
      FOREIGN KEY(child_task_id) REFERENCES tasks(id) ON DELETE CASCADE,
      FOREIGN KEY(parent_task_id) REFERENCES tasks(id) ON DELETE RESTRICT,
      CHECK(child_task_id <> parent_task_id),
      UNIQUE(parent_task_id, position)
    )
    """,
    "projects":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT NOT NULL UNIQUE,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
    """,
    "project_details":"""
    (
      project_id INTEGER PRIMARY KEY,
      goal TEXT NOT NULL DEFAULT '',
      definition_of_done TEXT NOT NULL DEFAULT '',
      state TEXT NOT NULL DEFAULT 'active' CHECK(state IN ('planned','active','paused','completed')),
      planned_start_date TEXT NOT NULL DEFAULT '',
      planned_end_date TEXT NOT NULL DEFAULT '',
      accent TEXT NOT NULL DEFAULT 'automatic' CHECK(accent IN ('automatic','blue','purple','teal','green','orange','indigo','red')),
      owner TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE
    )
    """,
    "project_archive_states":"""
    (
      project_id INTEGER PRIMARY KEY,
      archived_at TEXT NOT NULL,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE
    )
    """,
    "project_materials":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      project_id INTEGER NOT NULL,
      display_name TEXT NOT NULL,
      content_type TEXT NOT NULL DEFAULT '',
      byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
      bookmark_data BLOB NOT NULL CHECK(typeof(bookmark_data) = 'blob' AND length(bookmark_data) BETWEEN 1 AND 4194304),
      last_known_path TEXT NOT NULL,
      file_identity TEXT NOT NULL,
      position INTEGER NOT NULL CHECK(position >= 0),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      UNIQUE(project_id, position),
      UNIQUE(project_id, file_identity)
    )
    """,
    "project_stages":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      project_id INTEGER NOT NULL,
      name TEXT NOT NULL,
      position INTEGER NOT NULL CHECK(position >= 0),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      UNIQUE(project_id, position),
      UNIQUE(project_id, name)
    )
    """,
    "project_stage_details":"""
    (
      stage_id INTEGER PRIMARY KEY,
      goal TEXT NOT NULL DEFAULT '',
      definition_of_done TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE CASCADE
    )
    """,
    "project_stage_controls":"""
    (
      stage_id INTEGER PRIMARY KEY,
      state TEXT NOT NULL DEFAULT 'automatic' CHECK(state IN ('automatic','planned','active','paused','completed','skipped')),
      planned_start_date TEXT NOT NULL DEFAULT '',
      planned_end_date TEXT NOT NULL DEFAULT '',
      accent TEXT NOT NULL DEFAULT 'automatic' CHECK(accent IN ('automatic','blue','purple','teal','green','orange','indigo','red')),
      wip_limit INTEGER NOT NULL DEFAULT 0 CHECK(wip_limit BETWEEN 0 AND 99),
      owner TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE CASCADE
    )
    """,
    "project_notes":"""
    (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      project_id INTEGER NOT NULL,
      stage_id INTEGER,
      title TEXT NOT NULL,
      body TEXT NOT NULL,
      kind TEXT NOT NULL CHECK(kind IN ('general','requirement','decision','risk','meeting')),
      is_pinned INTEGER NOT NULL DEFAULT 0 CHECK(is_pinned IN (0,1)),
      position INTEGER NOT NULL CHECK(position >= 0),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE SET NULL,
      UNIQUE(project_id, position)
    )
    """,
    "project_note_details":"""
    (
      note_id INTEGER PRIMARY KEY,
      status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('draft','active','resolved','archived')),
      owner TEXT NOT NULL DEFAULT '',
      tags_json TEXT NOT NULL DEFAULT '[]',
      target_date TEXT NOT NULL DEFAULT '',
      risk_impact TEXT NOT NULL DEFAULT 'unspecified' CHECK(risk_impact IN ('unspecified','low','medium','high','critical')),
      risk_probability TEXT NOT NULL DEFAULT 'unspecified' CHECK(risk_probability IN ('unspecified','low','medium','high','critical')),
      mitigation TEXT NOT NULL DEFAULT '',
      decision_rationale TEXT NOT NULL DEFAULT '',
      decision_date TEXT NOT NULL DEFAULT '',
      occurred_date TEXT NOT NULL DEFAULT '',
      participants_json TEXT NOT NULL DEFAULT '[]',
      action_items_json TEXT NOT NULL DEFAULT '[]',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(note_id) REFERENCES project_notes(id) ON DELETE CASCADE
    )
    """,
    "project_note_archive_states":"""
    (
      note_id INTEGER PRIMARY KEY,
      previous_status TEXT NOT NULL CHECK(previous_status IN ('draft','active','resolved')),
      archived_at TEXT NOT NULL,
      FOREIGN KEY(note_id) REFERENCES project_notes(id) ON DELETE CASCADE
    )
    """,
    "task_planning":"""
    (
      task_id INTEGER PRIMARY KEY,
      stage_id INTEGER,
      start_date TEXT NOT NULL DEFAULT '',
      manual_block_reason TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
      FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE SET NULL
    )
    """,
    "task_planning_details":"""
    (
      task_id INTEGER PRIMARY KEY,
      kind TEXT NOT NULL DEFAULT 'task' CHECK(kind IN ('task','feature','bug','research','technical_debt','documentation','testing')),
      state TEXT NOT NULL DEFAULT 'automatic' CHECK(state IN ('automatic','backlog','ready','in_progress','review','testing','paused')),
      assignee TEXT NOT NULL DEFAULT '',
      story_points INTEGER NOT NULL DEFAULT 0 CHECK(story_points BETWEEN 0 AND 100),
      labels_json TEXT NOT NULL DEFAULT '[]',
      description TEXT NOT NULL DEFAULT '',
      schedule_mode TEXT NOT NULL DEFAULT 'automatic' CHECK(schedule_mode IN ('automatic','task','milestone')),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE
    )
    """,
    "task_dependencies":"""
    (
      task_id INTEGER NOT NULL,
      predecessor_task_id INTEGER NOT NULL,
      created_at TEXT NOT NULL,
      PRIMARY KEY(task_id, predecessor_task_id),
      FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
      FOREIGN KEY(predecessor_task_id) REFERENCES tasks(id) ON DELETE CASCADE,
      CHECK(task_id <> predecessor_task_id)
    )
    """,
    "project_comments":"""
    (
      id TEXT PRIMARY KEY,
      project_id INTEGER NOT NULL,
      task_id INTEGER,
      parent_comment_id TEXT,
      author_member_id TEXT,
      author_display_name TEXT NOT NULL CHECK(length(author_display_name) BETWEEN 1 AND 120),
      body TEXT NOT NULL CHECK(length(body) BETWEEN 1 AND 4000),
      mentions_json TEXT NOT NULL DEFAULT '[]',
      member_links_json TEXT NOT NULL DEFAULT '[]',
      task_links_json TEXT NOT NULL DEFAULT '[]',
      stage_links_json TEXT NOT NULL DEFAULT '[]',
      material_links_json TEXT NOT NULL DEFAULT '[]',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      edited_at TEXT,
      deleted_at TEXT,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE SET NULL,
      FOREIGN KEY(parent_comment_id) REFERENCES project_comments(id) ON DELETE CASCADE,
      FOREIGN KEY(author_member_id) REFERENCES team_members(id) ON DELETE RESTRICT
    )
    """,
    "project_discussion_states":"""
    (
      project_id INTEGER NOT NULL,
      scope_kind TEXT NOT NULL CHECK(scope_kind IN ('project','task')),
      scope_id INTEGER NOT NULL,
      principal_key TEXT NOT NULL,
      member_id TEXT,
      is_watching INTEGER NOT NULL DEFAULT 0 CHECK(is_watching IN (0,1)),
      last_read_at TEXT,
      last_read_comment_id TEXT,
      updated_at TEXT NOT NULL,
      PRIMARY KEY(project_id,scope_kind,scope_id,principal_key),
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(member_id) REFERENCES team_members(id) ON DELETE CASCADE,
      FOREIGN KEY(last_read_comment_id) REFERENCES project_comments(id) ON DELETE SET NULL
    )
    """,
    "project_sprints":"""
    (
      id TEXT PRIMARY KEY,
      project_id INTEGER NOT NULL,
      name TEXT NOT NULL,
      goal TEXT NOT NULL DEFAULT '',
      state TEXT NOT NULL DEFAULT 'planned' CHECK(state IN ('planned','active','completed','archived')),
      archived_previous_state TEXT CHECK(
        archived_previous_state IS NULL OR
        archived_previous_state IN ('planned','active','completed')
      ),
      start_date TEXT NOT NULL DEFAULT '',
      end_date TEXT NOT NULL DEFAULT '',
      position INTEGER NOT NULL CHECK(position >= 0),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      UNIQUE(project_id, position),
      UNIQUE(project_id, name)
    )
    """,
    "task_sprint_assignments":"""
    (
      task_id INTEGER PRIMARY KEY,
      sprint_id TEXT NOT NULL,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
      FOREIGN KEY(sprint_id) REFERENCES project_sprints(id) ON DELETE CASCADE
    )
    """,
    "team_workspaces":"""
    (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      archived_at TEXT
    )
    """,
    "team_members":"""
    (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL,
      display_name TEXT NOT NULL,
      job_title TEXT NOT NULL DEFAULT '',
      email TEXT NOT NULL DEFAULT '',
      phone TEXT NOT NULL DEFAULT '',
      contact_note TEXT NOT NULL DEFAULT '',
      accent TEXT NOT NULL DEFAULT 'automatic' CHECK(accent IN ('automatic','blue','purple','teal','green','orange','indigo','red')),
      avatar_data BLOB CHECK(avatar_data IS NULL OR (typeof(avatar_data)='blob' AND length(avatar_data) BETWEEN 1 AND 2097152)),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      archived_at TEXT,
      FOREIGN KEY(workspace_id) REFERENCES team_workspaces(id) ON DELETE RESTRICT
    )
    """,
    "project_team_scopes":"""
    (
      project_id INTEGER PRIMARY KEY,
      workspace_id TEXT NOT NULL,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      archived_at TEXT,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(workspace_id) REFERENCES team_workspaces(id) ON DELETE RESTRICT
    )
    """,
    "project_memberships":"""
    (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL,
      project_id INTEGER NOT NULL,
      member_id TEXT NOT NULL,
      role TEXT NOT NULL CHECK(role IN ('owner','manager','member','viewer')),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      archived_at TEXT,
      FOREIGN KEY(workspace_id) REFERENCES team_workspaces(id) ON DELETE RESTRICT,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(member_id) REFERENCES team_members(id) ON DELETE RESTRICT,
      UNIQUE(project_id, member_id)
    )
    """,
    "project_team_assignments":"""
    (
      id TEXT PRIMARY KEY,
      project_id INTEGER NOT NULL,
      target_kind TEXT NOT NULL CHECK(target_kind IN ('project','stage','task','note')),
      target_id INTEGER NOT NULL CHECK(target_id > 0),
      member_id TEXT NOT NULL,
      responsibility TEXT NOT NULL CHECK(responsibility IN ('projectOwner','stageOwner','primaryAssignee','collaborator','watcher','noteOwner','meetingParticipant')),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      archived_at TEXT,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(member_id) REFERENCES team_members(id) ON DELETE RESTRICT,
      UNIQUE(target_kind, target_id, member_id, responsibility)
    )
    """,
    "project_audit_events":"""
    (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL,
      project_id INTEGER,
      actor_member_id TEXT,
      actor_kind TEXT NOT NULL CHECK(actor_kind IN ('localAdministrator','member','system')),
      action TEXT NOT NULL CHECK(action IN ('viewProject','createProject','editProjectSettings','manageProjectLifecycle','manageProjectTeam','manageProjectOwnership','manageProjectStages','manageTaskAssignments','editProjectContent','editProjectTasks','editTaskPlanning','duplicateProject','manageWorkspaceMembers','manageWorkspaceData')),
      target_kind TEXT NOT NULL CHECK(length(target_kind) BETWEEN 1 AND 80),
      target_id TEXT CHECK(target_id IS NULL OR length(target_id) BETWEEN 1 AND 120),
      occurred_at TEXT NOT NULL,
      details_json TEXT NOT NULL DEFAULT '{}',
      FOREIGN KEY(workspace_id) REFERENCES team_workspaces(id) ON DELETE RESTRICT,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(actor_member_id) REFERENCES team_members(id) ON DELETE RESTRICT,
      CHECK((actor_kind='member' AND actor_member_id IS NOT NULL) OR
            (actor_kind<>'member' AND actor_member_id IS NULL))
    )
    """,
    "activity_log":"""
    (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL,
      project_id INTEGER,
      actor_member_id TEXT,
      actor_display_name TEXT NOT NULL CHECK(length(actor_display_name) BETWEEN 1 AND 120),
      actor_kind TEXT NOT NULL CHECK(actor_kind IN ('localAdministrator','member','system')),
      authorization_action TEXT NOT NULL CHECK(authorization_action IN ('viewProject','createProject','editProjectSettings','manageProjectLifecycle','manageProjectTeam','manageProjectOwnership','manageProjectStages','manageTaskAssignments','editProjectContent','editProjectTasks','editTaskPlanning','duplicateProject','manageWorkspaceMembers','manageWorkspaceData')),
      entity_kind TEXT NOT NULL CHECK(entity_kind IN ('workspace','project','teamMember','projectMember','stage','stageCollection','sprint','release','task','taskDependency','note','noteCollection','material','materialCollection','comment','dayPlan','message','draft')),
      entity_id TEXT CHECK(entity_id IS NULL OR length(entity_id) BETWEEN 1 AND 120),
      activity_action TEXT NOT NULL CHECK(activity_action IN ('created','updated','archived','restored','deleted','reordered','moved','duplicated','imported','activated','deactivated','statusChanged','assigneeChanged','deadlineChanged','priorityChanged','stageChanged','sprintChanged','releaseChanged','dependencyAdded','dependencyRemoved','blocked','unblocked','commentAdded','commentUpdated','commentDeleted','materialAdded','materialUpdated','materialRemoved','membershipChanged','ownershipChanged','planSaved','planDeleted')),
      source TEXT NOT NULL CHECK(source IN ('localUser','automation','importProcess','recovery','migration','system')),
      occurred_at TEXT NOT NULL,
      changed_fields_json TEXT NOT NULL DEFAULT '{}',
      correlation_id TEXT CHECK(correlation_id IS NULL OR length(correlation_id)=36),
      FOREIGN KEY(workspace_id) REFERENCES team_workspaces(id) ON DELETE RESTRICT,
      FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
      FOREIGN KEY(actor_member_id) REFERENCES team_members(id) ON DELETE RESTRICT,
      CHECK((actor_kind='member' AND actor_member_id IS NOT NULL) OR
            (actor_kind<>'member' AND actor_member_id IS NULL))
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
private let plannerSchemaVersion:Int64 = 16
private let plannerMetadataTable = "app_metadata"
private let plannerLegacyTeamBackfillKey = "team_legacy_backfill_v12"
private let plannerJSONFormatVersion = 16
private let plannerJSONFormatName = "andreyplanner.full-export"
private let plannerJSONImportOrder = [
    "projects","project_details","project_archive_states","tasks","project_stages","project_stage_details",
    "project_stage_controls","task_hierarchy","project_notes","project_note_details",
    "project_note_archive_states","task_planning","task_planning_details",
    "task_dependencies","team_workspaces","team_members","project_team_scopes",
    "project_memberships","project_team_assignments","project_comments",
    "project_discussion_states",
    "project_sprints","task_sprint_assignments","activity_log",
    "messages","drafts","plans","events"
]
private let plannerJSONTeamTables:Set<String> = [
    "team_workspaces","team_members","project_team_scopes",
    "project_memberships","project_team_assignments"
]
private let plannerJSONAuditTables:Set<String> = ["activity_log"]
private let plannerJSONV15FeatureTables:Set<String> = [
    "project_comments","project_sprints","task_sprint_assignments"
]
private let plannerJSONV16FeatureTables:Set<String> = ["project_discussion_states"]
private let plannerJSONV10Tables = Set(plannerJSONImportOrder)
    .subtracting(plannerJSONTeamTables)
    .subtracting(plannerJSONAuditTables)
    .subtracting(plannerJSONV15FeatureTables)
    .subtracting(plannerJSONV16FeatureTables)
private let plannerJSONV8Tables = plannerJSONV10Tables.subtracting([
    "project_note_archive_states","project_archive_states"
])
private let plannerJSONV9Tables = plannerJSONV10Tables.subtracting(["project_archive_states"])
private let plannerJSONV11Tables = Set(plannerJSONImportOrder)
    .subtracting(plannerJSONAuditTables).subtracting(plannerJSONV15FeatureTables)
    .subtracting(plannerJSONV16FeatureTables)
private let plannerJSONV12Tables = plannerJSONV11Tables
private let plannerJSONV13Tables = Set(plannerJSONImportOrder)
    .subtracting(["activity_log"]).subtracting(plannerJSONV15FeatureTables)
    .subtracting(plannerJSONV16FeatureTables)
    .union(["project_audit_events"])
private let plannerJSONV14Tables = Set(plannerJSONImportOrder).subtracting([
    "project_comments","project_discussion_states","project_sprints","task_sprint_assignments"
])
private let plannerJSONV15Tables = Set(plannerJSONImportOrder)
    .subtracting(["project_discussion_states"])
private let plannerJSONV16Tables = Set(plannerJSONImportOrder)

/// UUIDv5-shaped deterministic identity used only when a legacy row has no
/// persisted UUID yet. Replaying the same pre-migration backup therefore
/// recreates the same collaboration graph instead of inventing new identities.
private func migratedTeamEntityID(_ seed:String) -> TeamEntityID {
    var bytes = Array(SHA256.hash(data:Data(seed.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    return TeamEntityID(rawValue:UUID(uuid:(
        bytes[0],bytes[1],bytes[2],bytes[3],bytes[4],bytes[5],bytes[6],bytes[7],
        bytes[8],bytes[9],bytes[10],bytes[11],bytes[12],bytes[13],bytes[14],bytes[15]
    )))
}

private struct ParsedPlannerJSON {
    let version:Int
    let tables:[String:[[String:Any]]]
    let omittedMaterials:Int
    let warnings:[String]
    let legacyTeamNamespace:String
}

private func activityEntityKind(for legacyKind:String) -> ActivityLogEntityKind {
    switch legacyKind {
    case "project": return .project
    case "teamMember": return .teamMember
    case "projectMember","projectOwner": return .projectMember
    // Team assignments persist the raw target-kind values, while the older
    // project APIs use the prefixed spellings.  Keep both vocabularies mapped
    // to the same domain entity so assignment changes never fall back to a
    // misleading workspace event.
    case "stage","projectStage": return .stage
    case "projectStages": return .stageCollection
    case "task": return .task
    case "taskDependency": return .taskDependency
    case "note","projectNote": return .note
    case "projectNotes": return .noteCollection
    case "material","projectMaterial": return .material
    case "projectMaterials": return .materialCollection
    case "sprint","projectSprint": return .sprint
    case "comment","projectComment": return .comment
    case "dayPlan": return .dayPlan
    case "message": return .message
    case "draft": return .draft
    default: return .workspace
    }
}

private func activityAction(for operation:String,entity:ActivityLogEntityKind,
                            details:[String:Any]) -> ActivityLogAction {
    if entity == .taskDependency {
        if operation == "add" { return .dependencyAdded }
        if operation == "remove" { return .dependencyRemoved }
    }
    if entity == .projectMember {
        if operation == "set" { return .ownershipChanged }
        if ["changeRole","add","remove","createAndAdd"].contains(operation) {
            return .membershipChanged
        }
    }
    if entity == .dayPlan {
        if operation == "save" { return .planSaved }
        if operation == "delete" { return .planDeleted }
    }
    switch operation {
    case "create","implicitCreate","createWithOwner","createWithTeam","createAndAdd",
         "createSubtask": return .created
    case "archive": return .archived
    case "restore": return .restored
    case "activate": return .activated
    case "deactivate": return .deactivated
    case "delete","deleteUnreferenced": return .deleted
    case "reorder","reorderSubtasks","reorderWithinParent": return .reordered
    case "moveSubtask": return .moved
    case "duplicate": return .duplicated
    case "importPortableProject": return .imported
    case "setStatus","changeState": return .statusChanged
    case "setAssignment","setParticipants","setTaskTeam","updatePlanningAndTeam":
        return .assigneeChanged
    case "setSchedule","shiftSchedule": return .deadlineChanged
    case "setStage": return .stageChanged
    case "setSprint": return .sprintChanged
    case "setRelease": return .releaseChanged
    case "setBlockReason":
        return (details["isBlocked"] as? Bool) == false ? .unblocked : .blocked
    case "addOrRefresh" where entity == .materialCollection: return .materialAdded
    case "refresh" where entity == .material: return .materialUpdated
    case "removeLink" where entity == .material: return .materialRemoved
    default: return .updated
    }
}

let activityRedactedValue = "[redacted]"

/// Recognises common identifier-field spellings without treating ordinary
/// lowercase words such as `invalid` as identifiers. Portable export and
/// validation share this predicate so future ID fields cannot leak local keys
/// merely by switching from `taskID` to `taskId` or `task_id`.
func activityFieldKeyLooksLikeIdentifier(_ key:String) -> Bool {
    let lowered = key.lowercased()
    if ["invalid","valid","solid","fluid","grid","avoid","void","rapid","timid","hybrid","orchid"]
        .contains(lowered) { return false }
    return lowered == "id" || lowered == "ids" ||
        lowered.hasSuffix("id") || lowered.hasSuffix("ids")
}

private let activitySensitiveFragments = [
    "path","bookmark","token","secret","password","credential","privatekey","cookie"
]

/// Activity changes are deliberately a small, presentation-safe audit view,
/// not a second copy of the edited model.  This check is shared by local
/// writes, database/JSON validation and the portable-project validator so an
/// explicit `changedFields` dictionary cannot bypass the safety boundary.
func activityFieldNameIsSafe(_ field:String) -> Bool {
    let lowered = field.lowercased()
    return !field.isEmpty && field == field.trimmingCharacters(in:.whitespacesAndNewlines) &&
        field.utf8.count <= 80 && !field.contains("/") && !field.contains("\\") &&
        !field.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f } &&
        !activitySensitiveFragments.contains { lowered.contains($0) }
}

func sanitizedActivityValue(_ value:String?) -> String? {
    guard let value else { return nil }
    if value == activityRedactedValue { return value }
    let lowered = value.lowercased()
    guard value.utf8.count <= 240,!value.contains("/"),!value.contains("\\"),
          !value.unicodeScalars.contains(where:{ $0.value < 0x20 || $0.value == 0x7f }),
          !activitySensitiveFragments.contains(where:{ lowered.contains($0) }) else {
        return activityRedactedValue
    }
    return value
}

func sanitizedActivityChanges(
    _ changes:[String:ActivityFieldChange]
) -> [String:ActivityFieldChange] {
    var result:[String:ActivityFieldChange] = [:]
    for (field,change) in changes where activityFieldNameIsSafe(field) {
        result[field] = ActivityFieldChange(
            oldValue:sanitizedActivityValue(change.oldValue),
            newValue:sanitizedActivityValue(change.newValue)
        )
    }
    return result
}

private let activityChangedMarker = ActivityFieldChange(oldValue:"false",newValue:"true")

private let activityRawContentFields:Set<String> = [
    "body","title","description","goal","message","content","result",
    "definitionofdone","mitigation","decisionrationale","contactnote"
]

func activityChangesAreSanitized(_ changes:[String:ActivityFieldChange]) -> Bool {
    guard sanitizedActivityChanges(changes) == changes else { return false }
    return changes.allSatisfy { field,change in
        let normalized = field.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !activityRawContentFields.contains(normalized) else { return false }
        if normalized.hasSuffix("changed") {
            return change == activityChangedMarker
        }
        return true
    }
}

/// Produces a field-level audit delta without retaining the edited value. This
/// is used for user-authored titles, descriptions and document-like content:
/// the feed can explain what changed while the activity table never becomes a
/// second copy of private project data.
private func activityChangedFields(
    _ fields:[(name:String,changed:Bool)]
) -> [String:ActivityFieldChange] {
    Dictionary(uniqueKeysWithValues:fields.compactMap { field in
        field.changed ? (field.name,activityChangedMarker) : nil
    })
}

private struct TeamAssignmentActivityTarget:Hashable {
    var projectID:Int64
    var targetKind:TeamAssignmentTargetKind
    var targetID:Int64
}

private struct TeamAssignmentActivityKey:Hashable {
    var target:TeamAssignmentActivityTarget
    var responsibility:TeamResponsibilityKind
}

private struct TeamAssignmentActivityDelta {
    var key:TeamAssignmentActivityKey
    var before:[TeamEntityID]
    var after:[TeamEntityID]
}

private func safeActivityScalar(_ value:Any) -> String? {
    let text:String
    if value is NSNull { return nil }
    if let value = value as? String { text = value }
    else if let value = value as? NSNumber { text = value.stringValue }
    else if let values = value as? [Any] {
        text = values.compactMap(safeActivityScalar).joined(separator:",")
    } else { return nil }
    return sanitizedActivityValue(text)
}

private func safeActivityChanges(from details:[String:Any]) -> [String:ActivityFieldChange] {
    let safeKeys:Set<String> = [
        "role","responsibility","count","draftCount","state","status","priority",
        "dueDate","startDate","stageID","sprintID","releaseID","assigneeID",
        "sourceProjectID","destinationProjectID","days","allProjects","parentID",
        "initialStageCount","destination","survivor","activeAssignmentCount"
    ]
    var changes:[String:ActivityFieldChange] = [:]
    if details.keys.contains("from") || details.keys.contains("to") {
        changes["value"] = ActivityFieldChange(
            oldValue:details["from"].flatMap(safeActivityScalar),
            newValue:details["to"].flatMap(safeActivityScalar)
        )
    }
    for key in details.keys.sorted() where safeKeys.contains(key) {
        changes[key] = ActivityFieldChange(
            oldValue:nil,newValue:details[key].flatMap(safeActivityScalar)
        )
    }
    return changes
}

private func canonicalActivityChanges(_ changes:[String:ActivityFieldChange]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
    let sanitized = sanitizedActivityChanges(changes)
    guard activityChangesAreSanitized(sanitized) else {
        throw PlannerError.invalid("Изменения события активности содержат пользовательский текст.")
    }
    let data = try encoder.encode(sanitized)
    guard data.count <= 32_768 else {
        throw PlannerError.invalid("Изменения события активности слишком велики.")
    }
    return String(decoding:data,as:UTF8.self)
}

private func strictJSONInteger(_ value:Any,field:String) throws -> Int64 {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) == CFNumberGetTypeID(),!CFNumberIsFloatType(number) else {
        throw PlannerError.storage("Поле \(field) должно быть целым числом.")
    }
    let result = number.int64Value
    guard number.stringValue == String(result) else {
        throw PlannerError.storage("Поле \(field) выходит за допустимый диапазон целого числа.")
    }
    return result
}
private func nativeMarkerData(databaseID:String) -> Data {
    Data("AndreyPlanner native marker v16\ndatabase_id=\(databaseID)\n".utf8)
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
    ],
    "task_hierarchy":[
        .init(name:"child_task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"parent_task_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"position",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "projects":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_details":[
        .init(name:"project_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"goal",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"definition_of_done",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"state",type:"TEXT",notNull:true,defaultSQL:"'active'",primaryKey:0),
        .init(name:"planned_start_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"planned_end_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"accent",type:"TEXT",notNull:true,defaultSQL:"'automatic'",primaryKey:0),
        .init(name:"owner",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_archive_states":[
        .init(name:"project_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"archived_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_materials":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"display_name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"content_type",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"byte_size",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"bookmark_data",type:"BLOB",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"last_known_path",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"file_identity",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"position",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_stages":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"position",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_stage_details":[
        .init(name:"stage_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"goal",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"definition_of_done",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_stage_controls":[
        .init(name:"stage_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"state",type:"TEXT",notNull:true,defaultSQL:"'automatic'",primaryKey:0),
        .init(name:"planned_start_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"planned_end_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"accent",type:"TEXT",notNull:true,defaultSQL:"'automatic'",primaryKey:0),
        .init(name:"wip_limit",type:"INTEGER",notNull:true,defaultSQL:"0",primaryKey:0),
        .init(name:"owner",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_notes":[
        .init(name:"id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"stage_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"title",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"body",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"is_pinned",type:"INTEGER",notNull:true,defaultSQL:"0",primaryKey:0),
        .init(name:"position",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_note_details":[
        .init(name:"note_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"status",type:"TEXT",notNull:true,defaultSQL:"'active'",primaryKey:0),
        .init(name:"owner",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"tags_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"target_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"risk_impact",type:"TEXT",notNull:true,defaultSQL:"'unspecified'",primaryKey:0),
        .init(name:"risk_probability",type:"TEXT",notNull:true,defaultSQL:"'unspecified'",primaryKey:0),
        .init(name:"mitigation",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"decision_rationale",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"decision_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"occurred_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"participants_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"action_items_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_note_archive_states":[
        .init(name:"note_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"previous_status",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"archived_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "task_planning":[
        .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"stage_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"start_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"manual_block_reason",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "task_planning_details":[
        .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"kind",type:"TEXT",notNull:true,defaultSQL:"'task'",primaryKey:0),
        .init(name:"state",type:"TEXT",notNull:true,defaultSQL:"'automatic'",primaryKey:0),
        .init(name:"assignee",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"story_points",type:"INTEGER",notNull:true,defaultSQL:"0",primaryKey:0),
        .init(name:"labels_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"description",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"schedule_mode",type:"TEXT",notNull:true,defaultSQL:"'automatic'",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "task_dependencies":[
        .init(name:"task_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:1),
        .init(name:"predecessor_task_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:2),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_comments":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"parent_comment_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"author_member_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"author_display_name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"body",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"mentions_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"member_links_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"task_links_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"stage_links_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"material_links_json",type:"TEXT",notNull:true,defaultSQL:"'[]'",primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"edited_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"deleted_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0)
    ],
    "project_discussion_states":[
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:1),
        .init(name:"scope_kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:2),
        .init(name:"scope_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:3),
        .init(name:"principal_key",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:4),
        .init(name:"member_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"is_watching",type:"INTEGER",notNull:true,defaultSQL:"0",primaryKey:0),
        .init(name:"last_read_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"last_read_comment_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "project_sprints":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"goal",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"state",type:"TEXT",notNull:true,defaultSQL:"'planned'",primaryKey:0),
        .init(name:"archived_previous_state",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"start_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"end_date",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"position",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0)
    ],
    "task_sprint_assignments":[
        .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"sprint_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0)
    ],
    "team_workspaces":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0),
        .init(name:"archived_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "team_members":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"workspace_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"display_name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"job_title",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"email",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"phone",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"contact_note",type:"TEXT",notNull:true,defaultSQL:"''",primaryKey:0),
        .init(name:"accent",type:"TEXT",notNull:true,defaultSQL:"'automatic'",primaryKey:0),
        .init(name:"avatar_data",type:"BLOB",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0),
        .init(name:"archived_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "project_team_scopes":[
        .init(name:"project_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"workspace_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0),
        .init(name:"archived_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "project_memberships":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"workspace_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"member_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"role",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0),
        .init(name:"archived_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "project_team_assignments":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"target_kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"target_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"member_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"responsibility",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0),
        .init(name:"archived_at",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ],
    "project_audit_events":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"workspace_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"project_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"actor_member_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"actor_kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"action",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"target_kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"target_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"occurred_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"details_json",type:"TEXT",notNull:true,defaultSQL:"'{}'",primaryKey:0)
    ],
    "activity_log":[
        .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
        .init(name:"workspace_id",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"project_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"actor_member_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"actor_display_name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"actor_kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"authorization_action",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"entity_kind",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"entity_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
        .init(name:"activity_action",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"source",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"occurred_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
        .init(name:"changed_fields_json",type:"TEXT",notNull:true,defaultSQL:"'{}'",primaryKey:0),
        .init(name:"correlation_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0)
    ]
]

private let plannerV1Tables:Set<String> = ["tasks","messages","drafts","plans","events"]
private let plannerV2Tables:Set<String> = plannerV1Tables.union([plannerMetadataTable])
private let plannerV3Tables:Set<String> = plannerV2Tables.union(["task_hierarchy"])
private let plannerV4Tables:Set<String> = plannerV3Tables.union(["projects","project_materials"])
private let plannerV5Tables:Set<String> = plannerV4Tables.union([
    "project_stages","task_planning","task_dependencies"
])
private let plannerV6Tables:Set<String> = plannerV5Tables.union([
    "project_stage_details","project_notes"
])
private let plannerV7Tables:Set<String> = plannerV6Tables.union([
    "project_stage_controls","task_planning_details"
])
private let plannerV8Tables:Set<String> = plannerV7Tables.union(["project_note_details"])
private let plannerV9Tables:Set<String> = plannerV8Tables.union(["project_note_archive_states"])
private let plannerV10Tables:Set<String> = plannerV9Tables.union(["project_details"])
private let plannerV11Tables:Set<String> = plannerV10Tables.union(["project_archive_states"])
private let plannerV12Tables:Set<String> = plannerV11Tables.union([
    "team_workspaces","team_members","project_team_scopes",
    "project_memberships","project_team_assignments"
])
private let plannerV13Tables:Set<String> = plannerV12Tables.union(["project_audit_events"])
private let plannerV14Tables:Set<String> = plannerV12Tables.union(["activity_log"])
private let plannerV15Tables:Set<String> = plannerV14Tables.union([
    "project_comments","project_sprints","task_sprint_assignments"
])
private let plannerV15ProjectCommentDDLBody = """
(
  id TEXT PRIMARY KEY,
  project_id INTEGER NOT NULL,
  task_id INTEGER,
  author_member_id TEXT,
  author_display_name TEXT NOT NULL CHECK(length(author_display_name) BETWEEN 1 AND 120),
  body TEXT NOT NULL CHECK(length(body) BETWEEN 1 AND 4000),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
  FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
  FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
  FOREIGN KEY(author_member_id) REFERENCES team_members(id) ON DELETE RESTRICT
)
"""
private let plannerV15ProjectCommentColumns:[SQLiteColumnSignature] = [
    .init(name:"id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:1),
    .init(name:"project_id",type:"INTEGER",notNull:true,defaultSQL:nil,primaryKey:0),
    .init(name:"task_id",type:"INTEGER",notNull:false,defaultSQL:nil,primaryKey:0),
    .init(name:"author_member_id",type:"TEXT",notNull:false,defaultSQL:nil,primaryKey:0),
    .init(name:"author_display_name",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
    .init(name:"body",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
    .init(name:"created_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
    .init(name:"updated_at",type:"TEXT",notNull:true,defaultSQL:nil,primaryKey:0),
    .init(name:"version",type:"INTEGER",notNull:true,defaultSQL:"1",primaryKey:0)
]
private let plannerV16Tables:Set<String> = plannerV15Tables.union([
    "project_discussion_states"
])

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
    func setBusyTimeout(milliseconds:Int32) {
        sqlite3_busy_timeout(handle,milliseconds)
    }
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
                case .blob(let data):
                    if data.isEmpty {
                        code = sqlite3_bind_zeroblob(stmt,pos,0)
                    } else {
                        code = data.withUnsafeBytes {
                            sqlite3_bind_blob(stmt,pos,$0.baseAddress,Int32($0.count),transient)
                        }
                    }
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
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(stmt,i))
                    if count == 0 { row[name] = Data() }
                    else if let pointer = sqlite3_column_blob(stmt,i) { row[name] = Data(bytes:pointer,count:count) }
                    else { throw PlannerError.storage("Не удалось прочитать двоичные данные из базы.") }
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
    func readTransaction<T>(_ body: () throws -> T) throws -> T {
        // The first SELECT establishes one stable SQLite snapshot. DEFERRED
        // avoids taking a write reservation for read-only application refreshes.
        try exec("BEGIN DEFERRED")
        do { let value = try body(); try exec("COMMIT"); return value }
        catch { try? exec("ROLLBACK"); throw error }
    }
    /// Checks only SQLite's physical/B-tree consistency. Recovery emergency
    /// snapshots deliberately use this narrower check: their job is to preserve
    /// the exact pre-recovery database even when application-level rows are what
    /// the user is trying to repair.
    func validatePhysicalIntegrity() throws {
        let result = try rows("PRAGMA integrity_check")
        guard result.count == 1,result.first?["integrity_check"] as? String == "ok" else {
            throw PlannerError.storage("SQLite обнаружила физическое повреждение базы.")
        }
    }
    private func recoveryLockingMode(_ sql:String) throws -> String {
        guard let value = try rows(sql).first?["locking_mode"] as? String else {
            throw PlannerError.storage("SQLite не подтвердила режим блокировки восстановления.")
        }
        return value.lowercased()
    }
    private func leaveRecoveryWriterExclusion() throws {
        // A schema read makes SQLite materialize the retained EXCLUSIVE lock
        // before changing modes.  The second read then releases the retained
        // lock in rollback-journal mode; in WAL mode it also verifies that the
        // connection really returned to NORMAL instead of remaining sticky.
        _ = try rows("PRAGMA schema_version")
        guard try recoveryLockingMode("PRAGMA locking_mode=NORMAL") == "normal" else {
            throw PlannerError.storage("SQLite не освободила исключительную блокировку восстановления.")
        }
        _ = try rows("PRAGMA schema_version")
    }
    /// Holds SQLite's cross-process writer exclusion for the complete recovery
    /// critical section.  Merely probing BEGIN/ROLLBACK is insufficient: a
    /// different process could otherwise begin a write between the emergency
    /// backup and destination replacement.  EXCLUSIVE locking mode deliberately
    /// retains the lock after the probe transaction, while allowing the online
    /// backup API to run on this same connection.
    func withRecoveryWriterExclusion<T>(
        connectionWillClose:Bool = false,_ body:() throws -> T
    ) throws -> T {
        sqlite3_busy_timeout(handle,0)
        guard try recoveryLockingMode("PRAGMA locking_mode=EXCLUSIVE") == "exclusive" else {
            sqlite3_busy_timeout(handle,10_000)
            throw PlannerError.storage("SQLite не включила безопасный режим восстановления.")
        }
        guard sqlite3_exec(handle,"BEGIN EXCLUSIVE",nil,nil,nil) == SQLITE_OK else {
            sqlite3_busy_timeout(handle,10_000)
            try? leaveRecoveryWriterExclusion()
            throw PlannerError.storage(
                "Другой процесс сейчас записывает SQLite; восстановление безопасно остановлено."
            )
        }
        guard sqlite3_exec(handle,"ROLLBACK",nil,nil,nil) == SQLITE_OK else {
            sqlite3_busy_timeout(handle,10_000)
            try? leaveRecoveryWriterExclusion()
            throw PlannerError.storage(
                "Не удалось удержать блокировку SQLite; восстановление безопасно остановлено."
            )
        }
        sqlite3_busy_timeout(handle,10_000)
        do {
            let value = try body()
            if !connectionWillClose { try leaveRecoveryWriterExclusion() }
            return value
        } catch {
            let operationError = error
            if connectionWillClose { throw operationError }
            do {
                try leaveRecoveryWriterExclusion()
            } catch {
                throw PlannerError.storage(
                    "Операция восстановления завершилась ошибкой, а блокировку SQLite не удалось освободить: " +
                    "\(operationError.localizedDescription) Ошибка блокировки: \(error.localizedDescription)"
                )
            }
            throw operationError
        }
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
        case "task_hierarchy": sql = "PRAGMA table_xinfo(task_hierarchy)"
        case "projects": sql = "PRAGMA table_xinfo(projects)"
        case "project_details": sql = "PRAGMA table_xinfo(project_details)"
        case "project_archive_states": sql = "PRAGMA table_xinfo(project_archive_states)"
        case "project_materials": sql = "PRAGMA table_xinfo(project_materials)"
        case "project_stages": sql = "PRAGMA table_xinfo(project_stages)"
        case "project_stage_details": sql = "PRAGMA table_xinfo(project_stage_details)"
        case "project_stage_controls": sql = "PRAGMA table_xinfo(project_stage_controls)"
        case "project_notes": sql = "PRAGMA table_xinfo(project_notes)"
        case "project_note_details": sql = "PRAGMA table_xinfo(project_note_details)"
        case "project_note_archive_states": sql = "PRAGMA table_xinfo(project_note_archive_states)"
        case "task_planning": sql = "PRAGMA table_xinfo(task_planning)"
        case "task_planning_details": sql = "PRAGMA table_xinfo(task_planning_details)"
        case "task_dependencies": sql = "PRAGMA table_xinfo(task_dependencies)"
        case "project_comments": sql = "PRAGMA table_xinfo(project_comments)"
        case "project_discussion_states": sql = "PRAGMA table_xinfo(project_discussion_states)"
        case "project_sprints": sql = "PRAGMA table_xinfo(project_sprints)"
        case "task_sprint_assignments": sql = "PRAGMA table_xinfo(task_sprint_assignments)"
        case "team_workspaces": sql = "PRAGMA table_xinfo(team_workspaces)"
        case "team_members": sql = "PRAGMA table_xinfo(team_members)"
        case "project_team_scopes": sql = "PRAGMA table_xinfo(project_team_scopes)"
        case "project_memberships": sql = "PRAGMA table_xinfo(project_memberships)"
        case "project_team_assignments": sql = "PRAGMA table_xinfo(project_team_assignments)"
        case "project_audit_events": sql = "PRAGMA table_xinfo(project_audit_events)"
        case "activity_log": sql = "PRAGMA table_xinfo(activity_log)"
        default: throw PlannerError.storage("Файл SQLite не является базой Планировщика: обнаружена посторонняя таблица.")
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
    private func validateTableDDL(_ table:String,expectedBody:String? = nil) throws {
        guard let expected = expectedBody ?? plannerTableDDLBody[table],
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
        case "tasks","messages","events","task_planning","project_details","project_archive_states","project_stage_details",
             "project_stage_controls","project_note_details","project_note_archive_states",
             "task_planning_details","task_sprint_assignments":
            guard indexes.isEmpty else {
                throw PlannerError.storage("Таблица \(table) содержит неожиданный индекс. Исходный файл не изменён.")
            }
        case "project_discussion_states":
            guard indexes.count == 1,let fields = commonFields(indexes[0]),
                  fields.unique == 1,fields.origin == "pk",fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) ==
                    ["project_id","scope_kind","scope_id","principal_key"] else {
                throw PlannerError.storage("Таблица состояний обсуждений содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "team_workspaces":
            guard indexes.count == 1,let fields = commonFields(indexes[0]),
                  fields.unique == 1,fields.origin == "pk",fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == ["id"] else {
                throw PlannerError.storage("Таблица \(table) содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "team_members":
            guard indexes.count == 2 else {
                throw PlannerError.storage("Таблица team_members содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false,foundDirectory = false
            for row in indexes {
                guard let fields = commonFields(row) else {
                    throw PlannerError.storage("Таблица team_members содержит повреждённый индекс. Исходный файл не изменён.")
                }
                let columns = try rows(
                    "SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)]
                ).compactMap { $0["name"] as? String }
                if fields.origin == "pk",fields.unique == 1,fields.partial == 0,columns == ["id"] {
                    foundPrimary = true
                } else if fields.name == "idx_team_members_workspace_active",fields.origin == "c",
                          fields.unique == 0,fields.partial == 0,
                          columns == ["workspace_id","archived_at","display_name","id"] {
                    foundDirectory = true
                } else {
                    throw PlannerError.storage("Таблица team_members содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,foundDirectory else {
                throw PlannerError.storage("Таблица team_members содержит неполные индексы. Исходный файл не изменён.")
            }
        case "project_team_scopes":
            guard indexes.count == 1,let fields = commonFields(indexes[0]),
                  fields.name == "idx_project_team_scopes_workspace",fields.origin == "c",
                  fields.unique == 0,fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == ["workspace_id","project_id"] else {
                throw PlannerError.storage("Таблица project_team_scopes содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "plans","app_metadata":
            let expectedColumn = table == "plans" ? "day" : "key"
            guard indexes.count == 1, let fields = commonFields(indexes[0]),
                  fields.unique == 1, fields.origin == "pk", fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == [expectedColumn] else {
                throw PlannerError.storage("Таблица \(table) содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "task_hierarchy":
            guard indexes.count == 1, let fields = commonFields(indexes[0]),
                  fields.unique == 1, fields.origin == "u", fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == ["parent_task_id","position"] else {
                throw PlannerError.storage("Таблица task_hierarchy содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "projects":
            guard indexes.count == 1,let fields = commonFields(indexes[0]),
                  fields.unique == 1,fields.origin == "u",fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == ["name"] else {
                throw PlannerError.storage("Таблица projects содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "project_materials":
            guard indexes.count == 2 else {
                throw PlannerError.storage("Таблица project_materials содержит несовместимые индексы. Исходный файл не изменён.")
            }
            let indexedColumns = try indexes.map { row -> [String] in
                guard let fields = commonFields(row),fields.unique == 1,
                      fields.origin == "u",fields.partial == 0 else {
                    throw PlannerError.storage("Таблица project_materials содержит несовместимый индекс. Исходный файл не изменён.")
                }
                return try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap { $0["name"] as? String }
            }
            guard Set(indexedColumns.map { $0.joined(separator:"\u{1f}") }) ==
                    Set([["project_id","position"],["project_id","file_identity"]]
                        .map { $0.joined(separator:"\u{1f}") }) else {
                throw PlannerError.storage("Таблица project_materials содержит несовместимые индексы. Исходный файл не изменён.")
            }
        case "project_stages":
            guard indexes.count == 2 else {
                throw PlannerError.storage("Таблица project_stages содержит несовместимые индексы. Исходный файл не изменён.")
            }
            let indexedColumns = try indexes.map { row -> [String] in
                guard let fields = commonFields(row),fields.unique == 1,
                      fields.origin == "u",fields.partial == 0 else {
                    throw PlannerError.storage("Таблица project_stages содержит несовместимый индекс. Исходный файл не изменён.")
                }
                return try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap { $0["name"] as? String }
            }
            guard Set(indexedColumns.map { $0.joined(separator:"\u{1f}") }) ==
                    Set([["project_id","position"],["project_id","name"]]
                        .map { $0.joined(separator:"\u{1f}") }) else {
                throw PlannerError.storage("Таблица project_stages содержит несовместимые индексы. Исходный файл не изменён.")
            }
        case "project_sprints":
            guard indexes.count == 3 else {
                throw PlannerError.storage("Таблица project_sprints содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false
            var indexedColumns:[[String]] = []
            for row in indexes {
                guard let fields = commonFields(row),fields.unique == 1,
                      fields.partial == 0 else {
                    throw PlannerError.storage("Таблица project_sprints содержит несовместимые индексы. Исходный файл не изменён.")
                }
                let columns = try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap { $0["name"] as? String }
                if fields.origin == "pk",columns == ["id"] { foundPrimary = true }
                else if fields.origin == "u" { indexedColumns.append(columns) }
                else {
                    throw PlannerError.storage("Таблица project_sprints содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,Set(indexedColumns.map { $0.joined(separator:"\u{1f}") }) ==
                    Set([["project_id","position"],["project_id","name"]]
                        .map { $0.joined(separator:"\u{1f}") }) else {
                throw PlannerError.storage("Таблица project_sprints содержит несовместимые индексы. Исходный файл не изменён.")
            }
        case "project_comments":
            guard indexes.count == 3 else {
                throw PlannerError.storage("Таблица project_comments содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false,foundProject = false,foundTask = false
            for row in indexes {
                guard let fields = commonFields(row),fields.partial == 0 else {
                    throw PlannerError.storage("Таблица project_comments содержит повреждённый индекс. Исходный файл не изменён.")
                }
                let columns = try rows(
                    "SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)]
                ).compactMap { $0["name"] as? String }
                if fields.origin == "pk",fields.unique == 1,columns == ["id"] {
                    foundPrimary = true
                } else if fields.name == "idx_project_comments_project_time",
                   fields.origin == "c",fields.unique == 0,
                   columns == ["project_id","created_at","id"] { foundProject = true }
                else if fields.name == "idx_project_comments_task_time",
                        fields.origin == "c",fields.unique == 0,
                        columns == ["task_id","created_at","id"] { foundTask = true }
                else {
                    throw PlannerError.storage("Таблица project_comments содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,foundProject,foundTask else {
                throw PlannerError.storage("Таблица project_comments содержит неполные индексы. Исходный файл не изменён.")
            }
        case "project_notes":
            guard indexes.count == 1,let fields = commonFields(indexes[0]),
                  fields.unique == 1,fields.origin == "u",fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == ["project_id","position"] else {
                throw PlannerError.storage("Таблица project_notes содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "task_dependencies":
            guard indexes.count == 1,let fields = commonFields(indexes[0]),
                  fields.unique == 1,fields.origin == "pk",fields.partial == 0,
                  try rows("SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)])
                    .compactMap({ $0["name"] as? String }) == ["task_id","predecessor_task_id"] else {
                throw PlannerError.storage("Таблица task_dependencies содержит несовместимый индекс. Исходный файл не изменён.")
            }
        case "project_memberships":
            guard indexes.count == 5 else {
                throw PlannerError.storage("Таблица project_memberships содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false,foundMembership = false,foundOwner = false
            var foundProjectLookup = false,foundMemberLookup = false
            for row in indexes {
                guard let fields = commonFields(row) else {
                    throw PlannerError.storage("Таблица project_memberships содержит повреждённый индекс. Исходный файл не изменён.")
                }
                let columns = try rows(
                    "SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)]
                ).compactMap { $0["name"] as? String }
                if fields.origin == "pk",fields.unique == 1,fields.partial == 0,columns == ["id"] {
                    foundPrimary = true
                } else if fields.origin == "u",fields.unique == 1,fields.partial == 0,
                          columns == ["project_id","member_id"] {
                    foundMembership = true
                } else if fields.name == "idx_project_memberships_active_owner",
                          fields.origin == "c",fields.unique == 1,fields.partial == 1,
                          columns == ["project_id"],
                          let sql = try rows(
                            "SELECT sql FROM sqlite_schema WHERE type='index' AND name=?",[.text(fields.name)]
                          ).first?["sql"] as? String,
                          try canonicalSQLTokens(sql) == canonicalSQLTokens("""
                          CREATE UNIQUE INDEX idx_project_memberships_active_owner
                          ON project_memberships(project_id)
                          WHERE role='owner' AND archived_at IS NULL
                          """) {
                    foundOwner = true
                } else if fields.name == "idx_project_memberships_project_active",
                          fields.origin == "c",fields.unique == 0,fields.partial == 0,
                          columns == ["project_id","archived_at","role","member_id"] {
                    foundProjectLookup = true
                } else if fields.name == "idx_project_memberships_member_active",
                          fields.origin == "c",fields.unique == 0,fields.partial == 0,
                          columns == ["member_id","archived_at","project_id"] {
                    foundMemberLookup = true
                } else {
                    throw PlannerError.storage("Таблица project_memberships содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,foundMembership,foundOwner,foundProjectLookup,foundMemberLookup else {
                throw PlannerError.storage("Таблица project_memberships содержит неполные индексы. Исходный файл не изменён.")
            }
        case "project_team_assignments":
            guard indexes.count == 5 else {
                throw PlannerError.storage("Таблица project_team_assignments содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false,foundAssignment = false,foundSingle = false
            var foundProjectLookup = false,foundMemberLookup = false
            for row in indexes {
                guard let fields = commonFields(row) else {
                    throw PlannerError.storage("Таблица project_team_assignments содержит повреждённый индекс. Исходный файл не изменён.")
                }
                let columns = try rows(
                    "SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)]
                ).compactMap { $0["name"] as? String }
                if fields.origin == "pk",fields.unique == 1,fields.partial == 0,columns == ["id"] {
                    foundPrimary = true
                } else if fields.origin == "u",fields.unique == 1,fields.partial == 0,
                          columns == ["target_kind","target_id","member_id","responsibility"] {
                    foundAssignment = true
                } else if fields.name == "idx_project_team_single_active",
                          fields.origin == "c",fields.unique == 1,fields.partial == 1,
                          columns == ["target_kind","target_id","responsibility"],
                          let sql = try rows(
                            "SELECT sql FROM sqlite_schema WHERE type='index' AND name=?",[.text(fields.name)]
                          ).first?["sql"] as? String,
                          try canonicalSQLTokens(sql) == canonicalSQLTokens("""
                          CREATE UNIQUE INDEX idx_project_team_single_active
                          ON project_team_assignments(target_kind,target_id,responsibility)
                          WHERE archived_at IS NULL AND responsibility IN ('projectOwner','stageOwner','primaryAssignee','noteOwner')
                          """) {
                    foundSingle = true
                } else if fields.name == "idx_project_team_assignments_project_target",
                          fields.origin == "c",fields.unique == 0,fields.partial == 0,
                          columns == ["project_id","archived_at","target_kind","target_id"] {
                    foundProjectLookup = true
                } else if fields.name == "idx_project_team_assignments_member_active",
                          fields.origin == "c",fields.unique == 0,fields.partial == 0,
                          columns == ["member_id","archived_at","project_id"] {
                    foundMemberLookup = true
                } else {
                    throw PlannerError.storage("Таблица project_team_assignments содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,foundAssignment,foundSingle,foundProjectLookup,foundMemberLookup else {
                throw PlannerError.storage("Таблица project_team_assignments содержит неполные индексы. Исходный файл не изменён.")
            }
        case "project_audit_events":
            guard indexes.count == 3 else {
                throw PlannerError.storage("Таблица project_audit_events содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false,foundProjectLookup = false,foundActorLookup = false
            for row in indexes {
                guard let fields = commonFields(row) else {
                    throw PlannerError.storage("Таблица project_audit_events содержит повреждённый индекс. Исходный файл не изменён.")
                }
                let columns = try rows(
                    "SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)]
                ).compactMap { $0["name"] as? String }
                if fields.origin == "pk",fields.unique == 1,fields.partial == 0,columns == ["id"] {
                    foundPrimary = true
                } else if fields.name == "idx_project_audit_events_project_time",
                          fields.origin == "c",fields.unique == 0,fields.partial == 0,
                          columns == ["project_id","occurred_at","id"] {
                    foundProjectLookup = true
                } else if fields.name == "idx_project_audit_events_actor_time",
                          fields.origin == "c",fields.unique == 0,fields.partial == 0,
                          columns == ["actor_member_id","occurred_at","id"] {
                    foundActorLookup = true
                } else {
                    throw PlannerError.storage("Таблица project_audit_events содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,foundProjectLookup,foundActorLookup else {
                throw PlannerError.storage("Таблица project_audit_events содержит неполные индексы. Исходный файл не изменён.")
            }
        case "activity_log":
            guard indexes.count == 5 else {
                throw PlannerError.storage("Таблица activity_log содержит несовместимые индексы. Исходный файл не изменён.")
            }
            var foundPrimary = false,foundProjectLookup = false,foundActorLookup = false
            var foundEntityLookup = false,foundCorrelationLookup = false
            for row in indexes {
                guard let fields = commonFields(row) else {
                    throw PlannerError.storage("Таблица activity_log содержит повреждённый индекс. Исходный файл не изменён.")
                }
                let columns = try rows(
                    "SELECT name FROM pragma_index_info(?) ORDER BY seqno",[.text(fields.name)]
                ).compactMap { $0["name"] as? String }
                if fields.origin == "pk",fields.unique == 1,fields.partial == 0,columns == ["id"] {
                    foundPrimary = true
                } else if fields.name == "idx_activity_log_project_time",fields.origin == "c",
                          fields.unique == 0,fields.partial == 0,
                          columns == ["project_id","occurred_at","id"] {
                    foundProjectLookup = true
                } else if fields.name == "idx_activity_log_actor_time",fields.origin == "c",
                          fields.unique == 0,fields.partial == 0,
                          columns == ["actor_member_id","occurred_at","id"] {
                    foundActorLookup = true
                } else if fields.name == "idx_activity_log_entity_time",fields.origin == "c",
                          fields.unique == 0,fields.partial == 0,
                          columns == ["entity_kind","entity_id","occurred_at","id"] {
                    foundEntityLookup = true
                } else if fields.name == "idx_activity_log_correlation",fields.origin == "c",
                          fields.unique == 0,fields.partial == 0,
                          columns == ["correlation_id","id"] {
                    foundCorrelationLookup = true
                } else {
                    throw PlannerError.storage("Таблица activity_log содержит неожиданный индекс. Исходный файл не изменён.")
                }
            }
            guard foundPrimary,foundProjectLookup,foundActorLookup,
                  foundEntityLookup,foundCorrelationLookup else {
                throw PlannerError.storage("Таблица activity_log содержит неполные индексы. Исходный файл не изменён.")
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
    private func validateTaskHierarchyForeignKeyDefinition() throws {
        let actual = try rows("PRAGMA foreign_key_list(task_hierarchy)").map { row -> SQLiteForeignKeySignature in
            guard let id = row["id"] as? Int64, let sequence = row["seq"] as? Int64,
                  let parentTable = row["table"] as? String, let sourceColumn = row["from"] as? String,
                  let targetColumn = row["to"] as? String, let onUpdate = row["on_update"] as? String,
                  let onDelete = row["on_delete"] as? String, let match = row["match"] as? String else {
                throw PlannerError.storage("Не удалось проверить связи иерархии задач. Исходный файл не изменён.")
            }
            return SQLiteForeignKeySignature(
                id:id,sequence:sequence,parentTable:parentTable.lowercased(),
                sourceColumn:sourceColumn.lowercased(),targetColumn:targetColumn.lowercased(),
                onUpdate:onUpdate.uppercased(),onDelete:onDelete.uppercased(),match:match.uppercased()
            )
        }.sorted { $0.sourceColumn < $1.sourceColumn }
        let expected = ["child_task_id","parent_task_id"].enumerated().map { index,column in
            SQLiteForeignKeySignature(
                id:Int64(index),sequence:0,parentTable:"tasks",sourceColumn:column,targetColumn:"id",
                onUpdate:"NO ACTION",onDelete:column == "child_task_id" ? "CASCADE" : "RESTRICT",match:"NONE"
            )
        }
        // Constraint ids are assigned by SQLite in declaration-dependent order;
        // only the observable relation semantics matter here.
        guard actual.count == expected.count,
              zip(actual,expected).allSatisfy({ observed,wanted in
                  observed.sequence == wanted.sequence && observed.parentTable == wanted.parentTable &&
                  observed.sourceColumn == wanted.sourceColumn && observed.targetColumn == wanted.targetColumn &&
                  observed.onUpdate == wanted.onUpdate && observed.onDelete == wanted.onDelete &&
                  observed.match == wanted.match
              }) else {
            throw PlannerError.storage("Связи иерархии задач имеют несовместимую структуру. Исходный файл не изменён.")
        }
    }
    private func validateProjectMaterialsForeignKeyDefinition() throws {
        let actual = try rows("PRAGMA foreign_key_list(project_materials)")
        guard actual.count == 1,let row = actual.first,
              row["seq"] as? Int64 == 0,
              (row["table"] as? String)?.lowercased() == "projects",
              (row["from"] as? String)?.lowercased() == "project_id",
              (row["to"] as? String)?.lowercased() == "id",
              (row["on_update"] as? String)?.uppercased() == "NO ACTION",
              (row["on_delete"] as? String)?.uppercased() == "CASCADE",
              (row["match"] as? String)?.uppercased() == "NONE" else {
            throw PlannerError.storage("Связь project_materials.project_id → projects.id имеет несовместимую структуру. Исходный файл не изменён.")
        }
    }
    private func foreignKeySignatures(for table:String, failureMessage:String) throws -> [SQLiteForeignKeySignature] {
        try rows("PRAGMA foreign_key_list(\(table))").map { row in
            guard let id = row["id"] as? Int64,let sequence = row["seq"] as? Int64,
                  let parentTable = row["table"] as? String,let sourceColumn = row["from"] as? String,
                  let targetColumn = row["to"] as? String,let onUpdate = row["on_update"] as? String,
                  let onDelete = row["on_delete"] as? String,let match = row["match"] as? String else {
                throw PlannerError.storage(failureMessage)
            }
            return SQLiteForeignKeySignature(
                id:id,sequence:sequence,parentTable:parentTable.lowercased(),
                sourceColumn:sourceColumn.lowercased(),targetColumn:targetColumn.lowercased(),
                onUpdate:onUpdate.uppercased(),onDelete:onDelete.uppercased(),match:match.uppercased()
            )
        }.sorted { ($0.sourceColumn,$0.parentTable) < ($1.sourceColumn,$1.parentTable) }
    }
    private func validateProjectPlanningForeignKeyDefinitions(
        _ table:String,version:Int64? = nil
    ) throws {
        let message = "Связи таблицы \(table) имеют несовместимую структуру. Исходный файл не изменён."
        let actual = try foreignKeySignatures(for:table,failureMessage:message)
        let expected:[(String,String,String,String)]
        switch table {
        case "project_stages":
            expected = [("project_id","projects","id","CASCADE")]
        case "project_details":
            expected = [("project_id","projects","id","CASCADE")]
        case "project_archive_states":
            expected = [("project_id","projects","id","CASCADE")]
        case "project_stage_details":
            expected = [("stage_id","project_stages","id","CASCADE")]
        case "project_stage_controls":
            expected = [("stage_id","project_stages","id","CASCADE")]
        case "project_notes":
            expected = [
                ("project_id","projects","id","CASCADE"),
                ("stage_id","project_stages","id","SET NULL")
            ]
        case "project_note_details":
            expected = [("note_id","project_notes","id","CASCADE")]
        case "project_note_archive_states":
            expected = [("note_id","project_notes","id","CASCADE")]
        case "task_planning":
            expected = [
                ("stage_id","project_stages","id","SET NULL"),
                ("task_id","tasks","id","CASCADE")
            ]
        case "task_planning_details":
            expected = [("task_id","tasks","id","CASCADE")]
        case "task_dependencies":
            expected = [
                ("predecessor_task_id","tasks","id","CASCADE"),
                ("task_id","tasks","id","CASCADE")
            ]
        case "project_comments":
            if version == 15 {
                expected = [
                    ("author_member_id","team_members","id","RESTRICT"),
                    ("project_id","projects","id","CASCADE"),
                    ("task_id","tasks","id","CASCADE")
                ]
            } else {
                expected = [
                    ("author_member_id","team_members","id","RESTRICT"),
                    ("parent_comment_id","project_comments","id","CASCADE"),
                    ("project_id","projects","id","CASCADE"),
                    ("task_id","tasks","id","SET NULL")
                ]
            }
        case "project_discussion_states":
            expected = [
                ("last_read_comment_id","project_comments","id","SET NULL"),
                ("member_id","team_members","id","CASCADE"),
                ("project_id","projects","id","CASCADE")
            ]
        case "project_sprints":
            expected = [("project_id","projects","id","CASCADE")]
        case "task_sprint_assignments":
            expected = [
                ("sprint_id","project_sprints","id","CASCADE"),
                ("task_id","tasks","id","CASCADE")
            ]
        default:
            throw PlannerError.storage(message)
        }
        guard actual.count == expected.count,
              zip(actual,expected).allSatisfy({ observed,wanted in
                  observed.sequence == 0 && observed.sourceColumn == wanted.0 &&
                  observed.parentTable == wanted.1 && observed.targetColumn == wanted.2 &&
                  observed.onUpdate == "NO ACTION" && observed.onDelete == wanted.3 &&
                  observed.match == "NONE"
              }) else {
            throw PlannerError.storage(message)
        }
    }
    private func validateTeamForeignKeyDefinitions(_ table:String) throws {
        let message = "Связи таблицы \(table) имеют несовместимую структуру. Исходный файл не изменён."
        let actual = try foreignKeySignatures(for:table,failureMessage:message)
        let expected:[(String,String,String,String)]
        switch table {
        case "team_members":
            expected = [("workspace_id","team_workspaces","id","RESTRICT")]
        case "project_team_scopes":
            expected = [
                ("project_id","projects","id","CASCADE"),
                ("workspace_id","team_workspaces","id","RESTRICT")
            ]
        case "project_memberships":
            expected = [
                ("member_id","team_members","id","RESTRICT"),
                ("project_id","projects","id","CASCADE"),
                ("workspace_id","team_workspaces","id","RESTRICT")
            ]
        case "project_team_assignments":
            expected = [
                ("member_id","team_members","id","RESTRICT"),
                ("project_id","projects","id","CASCADE")
            ]
        case "project_audit_events","activity_log":
            expected = [
                ("actor_member_id","team_members","id","RESTRICT"),
                ("project_id","projects","id","CASCADE"),
                ("workspace_id","team_workspaces","id","RESTRICT")
            ]
        default:
            throw PlannerError.storage(message)
        }
        guard actual.count == expected.count,
              zip(actual,expected).allSatisfy({ observed,wanted in
                  observed.sequence == 0 && observed.sourceColumn == wanted.0 &&
                  observed.parentTable == wanted.1 && observed.targetColumn == wanted.2 &&
                  observed.onUpdate == "NO ACTION" && observed.onDelete == wanted.3 &&
                  observed.match == "NONE"
              }) else {
            throw PlannerError.storage(message)
        }
    }
    func validatePlannerSchema(version:Int64) throws {
        let applicationID = (try rows("PRAGMA application_id").first?["application_id"] as? Int64) ?? 0
        guard applicationID == 0 || applicationID == plannerApplicationID else {
            throw PlannerError.storage("Файл SQLite принадлежит другому приложению. Исходный файл не изменён.")
        }
        let objects = try rows("SELECT type,name,tbl_name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'")
        let expectedTables:Set<String>
        switch version {
        case 0: expectedTables = plannerV1Tables
        case 1: expectedTables = plannerV1Tables
        case 2: expectedTables = plannerV2Tables
        case 3: expectedTables = plannerV3Tables
        case 4: expectedTables = plannerV4Tables
        case 5: expectedTables = plannerV5Tables
        case 6: expectedTables = plannerV6Tables
        case 7: expectedTables = plannerV7Tables
        case 8: expectedTables = plannerV8Tables
        case 9: expectedTables = plannerV9Tables
        case 10: expectedTables = plannerV10Tables
        case 11: expectedTables = plannerV11Tables
        case 12: expectedTables = plannerV12Tables
        case 13: expectedTables = plannerV13Tables
        case 14: expectedTables = plannerV14Tables
        case 15: expectedTables = plannerV15Tables
        case 16: expectedTables = plannerV16Tables
        default:
            throw PlannerError.storage("Версия схемы базы не поддерживается. Исходный файл не изменён.")
        }
        var existingTables = Set<String>()
        for object in objects {
            guard let type = object["type"] as? String, let name = object["name"] as? String,
                  let table = object["tbl_name"] as? String else {
                throw PlannerError.storage("Не удалось проверить структуру базы. Исходный файл не изменён.")
            }
            switch type {
            case "table":
                guard expectedTables.contains(name) else {
                    throw PlannerError.storage("Файл SQLite не является базой Планировщика: обнаружена посторонняя таблица. Исходный файл не изменён.")
                }
                existingTables.insert(name)
            case "index":
                guard expectedTables.contains(table) else {
                    throw PlannerError.storage("Файл SQLite не является базой Планировщика: обнаружен посторонний индекс. Исходный файл не изменён.")
                }
            default:
                throw PlannerError.storage("Файл SQLite не является базой Планировщика: обнаружен посторонний объект схемы. Исходный файл не изменён.")
            }
        }
        for table in existingTables {
            let expectedColumns = version == 15 && table == "project_comments"
                ? plannerV15ProjectCommentColumns : plannerSchema[table]
            guard try tableColumns(table) == expectedColumns else {
                throw PlannerError.storage("Таблица \(table) имеет несовместимую структуру. Исходный файл не изменён.")
            }
            if table == "drafts" { try validateDraftForeignKeyDefinition() }
            if table == "task_hierarchy" { try validateTaskHierarchyForeignKeyDefinition() }
            if table == "project_materials" { try validateProjectMaterialsForeignKeyDefinition() }
            if ["project_details","project_archive_states","project_stages","project_stage_details","project_stage_controls","project_notes",
                "project_note_details","project_note_archive_states",
                "task_planning","task_planning_details","task_dependencies",
                "project_comments","project_discussion_states","project_sprints","task_sprint_assignments"].contains(table) {
                try validateProjectPlanningForeignKeyDefinitions(table,version:version)
            }
            if ["team_members","project_team_scopes","project_memberships",
                "project_team_assignments","project_audit_events","activity_log"].contains(table) {
                try validateTeamForeignKeyDefinitions(table)
            }
            try validateTableDDL(
                table,expectedBody:version == 15 && table == "project_comments"
                    ? plannerV15ProjectCommentDDLBody : nil
            )
            try validateIndexInventory(for:table)
        }
        // Version 0 may be an empty file left by sqlite3_open or an interrupted legacy
        // initialization. Only an exact subset of our schema is safe to complete.
        guard version == 0 ? existingTables.isSubset(of:expectedTables) : existingTables == expectedTables else {
            throw PlannerError.storage("База Планировщика имеет неполную схему. Исходный файл не изменён.")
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
    func legacyTeamBackfillV12IsComplete() throws -> Bool {
        guard !(try rows(
            "SELECT 1 AS found FROM sqlite_master WHERE type='table' AND name='app_metadata' LIMIT 1"
        )).isEmpty else { return false }
        return try rows(
            "SELECT value FROM app_metadata WHERE key=? LIMIT 1",
            [.text(plannerLegacyTeamBackfillKey)]
        ).first?["value"] as? String == "1"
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
    func validateTaskHierarchyData(version:Int64) throws {
        guard version >= 3 else { return }
        let cycle = try rows("""
        WITH RECURSIVE ancestors(origin,current) AS (
          SELECT child_task_id,parent_task_id FROM task_hierarchy
          UNION
          SELECT ancestors.origin,h.parent_task_id
          FROM ancestors JOIN task_hierarchy h ON h.child_task_id=ancestors.current
        )
        SELECT 1 AS found FROM ancestors WHERE origin=current LIMIT 1
        """)
        guard cycle.isEmpty else {
            throw PlannerError.storage("В иерархии задач обнаружен цикл. Исходный файл не изменён.")
        }
        let nestedParent = try rows("""
        SELECT 1 AS found
        FROM task_hierarchy child_link
        JOIN task_hierarchy parent_link ON parent_link.child_task_id=child_link.parent_task_id
        LIMIT 1
        """)
        guard nestedParent.isEmpty else {
            throw PlannerError.storage("Иерархия задач глубже одного уровня не поддерживается. Исходный файл не изменён.")
        }
        let mismatchedProjects = try rows("""
        SELECT 1 AS found
        FROM task_hierarchy h
        JOIN tasks child ON child.id=h.child_task_id
        JOIN tasks parent ON parent.id=h.parent_task_id
        WHERE child.project<>parent.project LIMIT 1
        """)
        guard mismatchedProjects.isEmpty else {
            throw PlannerError.storage("Связанные задачи находятся в разных проектах. Исходный файл не изменён.")
        }
        var currentParent:Int64?
        var expectedPosition:Int64 = 0
        for row in try rows("SELECT parent_task_id,position FROM task_hierarchy ORDER BY parent_task_id,position,child_task_id") {
            guard let parent = row["parent_task_id"] as? Int64,
                  let position = row["position"] as? Int64 else {
                throw PlannerError.storage("Повреждён порядок подзадач. Исходный файл не изменён.")
            }
            if currentParent != parent { currentParent = parent; expectedPosition = 0 }
            guard position == expectedPosition else {
                throw PlannerError.storage("Порядок подзадач содержит пропуск. Исходный файл не изменён.")
            }
            expectedPosition += 1
        }
    }
    func validateProjectMaterialData(version:Int64) throws {
        guard version >= 4 else { return }
        let invalidProject = try rows("""
        SELECT 1 AS found FROM projects
        WHERE typeof(name)!='text' OR name='' OR length(name)>60 OR name!=trim(name)
           OR instr(name,char(0))>0 OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidProject.isEmpty else {
            throw PlannerError.storage("В проектах обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        // SQLite trim() only removes ASCII spaces. Validate with the same
        // Unicode-aware canonicalization used by every project write so a
        // malformed pre-existing value cannot acquire a different in-memory
        // identity before initialization decides whether a backup/write is due.
        for row in try rows("SELECT name FROM projects") {
            guard let rawName = row["name"] as? String else {
                throw PlannerError.storage("В проектах обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            do {
                let canonicalName = try Validation.text(
                    rawName,name:"Проект",limit:60,required:true
                )
                guard canonicalName == rawName else {
                    throw PlannerError.storage("Имя проекта не является каноническим.")
                }
            } catch {
                throw PlannerError.storage("В проектах обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }
        let missingProject = try rows("""
        SELECT 1 AS found FROM tasks
        LEFT JOIN projects ON projects.name=tasks.project
        WHERE projects.id IS NULL LIMIT 1
        """)
        guard missingProject.isEmpty else {
            throw PlannerError.storage("Для задачи не найдена запись проекта. Исходный файл не изменён.")
        }
        let invalid = try rows("""
        SELECT 1 AS found FROM project_materials
        WHERE typeof(bookmark_data)!='blob' OR length(bookmark_data) NOT BETWEEN 1 AND 4194304
           OR typeof(byte_size)!='integer' OR byte_size<0
           OR typeof(display_name)!='text' OR display_name='' OR length(display_name)>255
           OR display_name!=trim(display_name) OR instr(display_name,char(0))>0
           OR typeof(content_type)!='text' OR length(content_type)>255
           OR content_type!=trim(content_type) OR instr(content_type,char(0))>0
           OR typeof(last_known_path)!='text' OR last_known_path='' OR length(last_known_path)>4096
           OR instr(last_known_path,char(0))>0
           OR typeof(file_identity)!='text' OR file_identity='' OR length(file_identity)>1024
           OR file_identity!=trim(file_identity) OR instr(file_identity,char(0))>0
           OR typeof(position)!='integer' OR position<0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalid.isEmpty else {
            throw PlannerError.storage("В материалах проекта обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        for row in try rows("""
        SELECT display_name,content_type,byte_size,bookmark_data,last_known_path,file_identity
        FROM project_materials
        """) {
            guard let displayName = row["display_name"] as? String,
                  let contentType = row["content_type"] as? String,
                  let byteSize = row["byte_size"] as? Int64,
                  let bookmark = row["bookmark_data"] as? Data,
                  let path = row["last_known_path"] as? String,
                  let identity = row["file_identity"] as? String else {
                throw PlannerError.storage("В материалах проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            let rawInput = ProjectMaterialInput(
                display_name:displayName,content_type:contentType,byte_size:byteSize,
                bookmark_data:bookmark,last_known_path:path,file_identity:identity
            )
            do {
                guard try rawInput.validated() == rawInput else {
                    throw PlannerError.storage("Материал проекта не является каноническим.")
                }
            } catch {
                throw PlannerError.storage("В материалах проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }
        var currentProject:Int64?
        var expectedPosition:Int64 = 0
        for row in try rows("SELECT project_id,position FROM project_materials ORDER BY project_id,position,id") {
            guard let projectID = row["project_id"] as? Int64,
                  let position = row["position"] as? Int64 else {
                throw PlannerError.storage("Повреждён порядок материалов проекта. Исходный файл не изменён.")
            }
            if currentProject != projectID { currentProject = projectID; expectedPosition = 0 }
            guard position == expectedPosition else {
                throw PlannerError.storage("Порядок материалов проекта содержит пропуск. Исходный файл не изменён.")
            }
            expectedPosition += 1
        }
    }
    func validateProjectDetailsData(version:Int64) throws {
        guard version >= 10 else { return }
        let invalid = try rows("""
        SELECT 1 AS found FROM project_details
        WHERE typeof(project_id)!='integer'
           OR typeof(goal)!='text' OR length(goal)>1600 OR goal!=trim(goal) OR instr(goal,char(0))>0
           OR typeof(definition_of_done)!='text' OR length(definition_of_done)>2000
           OR definition_of_done!=trim(definition_of_done) OR instr(definition_of_done,char(0))>0
           OR typeof(state)!='text' OR state NOT IN ('planned','active','paused','completed')
           OR typeof(planned_start_date)!='text' OR typeof(planned_end_date)!='text'
           OR typeof(accent)!='text'
           OR accent NOT IN ('automatic','blue','purple','teal','green','orange','indigo','red')
           OR typeof(owner)!='text' OR length(owner)>120 OR owner!=trim(owner) OR instr(owner,char(0))>0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalid.isEmpty else {
            throw PlannerError.storage("В настройках проектов обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        for row in try rows("""
        SELECT projects.name,details.goal,details.definition_of_done,details.state,
               details.planned_start_date,details.planned_end_date,details.accent,details.owner
        FROM project_details details JOIN projects ON projects.id=details.project_id
        """) {
            guard let name = row["name"] as? String,let goal = row["goal"] as? String,
                  let definition = row["definition_of_done"] as? String,
                  let rawState = row["state"] as? String,let state = ProjectState(rawValue:rawState),
                  let start = row["planned_start_date"] as? String,
                  let end = row["planned_end_date"] as? String,
                  let rawAccent = row["accent"] as? String,let accent = ProjectAccent(rawValue:rawAccent),
                  let owner = row["owner"] as? String else {
                throw PlannerError.storage("В настройках проектов обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            let raw = ProjectInput(
                name:name,goal:goal,definition_of_done:definition,state:state,
                planned_start_date:start,planned_end_date:end,accent:accent,owner:owner
            )
            do {
                guard try raw.validated() == raw else {
                    throw PlannerError.storage("Настройки проекта не являются каноническими.")
                }
            } catch {
                throw PlannerError.storage("В настройках проектов обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }
    }
    func validateProjectArchiveData(version:Int64) throws {
        guard version >= 11 else { return }
        let invalid = try rows("""
        SELECT project_id,archived_at FROM project_archive_states
        WHERE typeof(project_id)!='integer' OR project_id<=0
           OR typeof(archived_at)!='text' OR length(archived_at)>64
           OR instr(archived_at,char(0))>0
        LIMIT 1
        """)
        guard invalid.isEmpty else {
            throw PlannerError.storage("В архиве проектов обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        for row in try rows("SELECT archived_at FROM project_archive_states ORDER BY project_id") {
            guard let archivedAt = row["archived_at"] as? String,
                  PlannerClock.timestampDate(archivedAt) != nil else {
                throw PlannerError.storage("В архиве проектов обнаружена некорректная дата. Исходный файл не изменён.")
            }
        }
    }
    func hierarchyDependencies(version:Int64) throws -> [LegacyHierarchyDependency] {
        guard version >= 5 else { return [] }
        return try rows("""
        WITH RECURSIVE lineage(ancestor_id,descendant_id) AS (
          SELECT parent_task_id,child_task_id FROM task_hierarchy
          UNION
          SELECT lineage.ancestor_id,hierarchy.child_task_id
          FROM lineage
          JOIN task_hierarchy hierarchy ON hierarchy.parent_task_id=lineage.descendant_id
        )
        SELECT DISTINCT dependency.task_id,dependency.predecessor_task_id
        FROM task_dependencies dependency
        JOIN lineage
          ON (dependency.task_id=lineage.ancestor_id
              AND dependency.predecessor_task_id=lineage.descendant_id)
          OR (dependency.predecessor_task_id=lineage.ancestor_id
              AND dependency.task_id=lineage.descendant_id)
        ORDER BY dependency.task_id,dependency.predecessor_task_id
        """).map { row in
            guard let taskID = row["task_id"] as? Int64,
                  let predecessorID = row["predecessor_task_id"] as? Int64 else {
                throw PlannerError.storage("Не удалось прочитать конфликтующую зависимость задач. Исходный файл не изменён.")
            }
            return LegacyHierarchyDependency(taskID:taskID,predecessorID:predecessorID)
        }
    }
    private func invalidatePlansForDependencyRepair(taskIDs:Set<Int64>) throws {
        guard !taskIDs.isEmpty else { return }
        let projects:Set<String> = Set(try rows("SELECT id,project FROM tasks").compactMap { row in
            guard let id = row["id"] as? Int64,taskIDs.contains(id) else { return nil }
            return row["project"] as? String
        })
        let decoder = JSONDecoder()
        var affectedDays:[String] = []
        for row in try rows("SELECT day,plan_json FROM plans ORDER BY day") {
            guard let day = row["day"] as? String,let raw = row["plan_json"] as? String,
                  let plan = try? decoder.decode(DayPlan.self,from:Data(raw.utf8)) else {
                // Plans are a rebuildable cache. A malformed cache entry must not
                // prevent a safe repair of the primary task data.
                if let day = row["day"] as? String { affectedDays.append(day) }
                continue
            }
            let containsTask = plan.blocks.contains {
                $0.task_id.map(taskIDs.contains) == true
            } || plan.remaining.contains { taskIDs.contains($0.task_id) }
            if containsTask || plan.project.isEmpty || projects.contains(plan.project) {
                affectedDays.append(day)
            }
        }
        for day in affectedDays { try run("DELETE FROM plans WHERE day=?",[.text(day)]) }
    }
    func repairHierarchyDependencies(_ dependencies:[LegacyHierarchyDependency]) throws {
        guard !dependencies.isEmpty else { return }
        let stamp = PlannerClock.now()
        for dependency in dependencies {
            try run("""
            DELETE FROM task_dependencies WHERE task_id=? AND predecessor_task_id=?
            """,[.int(dependency.taskID),.int(dependency.predecessorID)])
            let details = "{\"predecessor_task_id\":\(dependency.predecessorID),\"reason\":\"hierarchy_overlap\"}"
            try run("INSERT INTO events(task_id,kind,details,created_at) VALUES(?,?,?,?)",[
                .int(dependency.taskID),.text("dependency_repair"),.text(details),.text(stamp)
            ])
        }
        try invalidatePlansForDependencyRepair(taskIDs:Set(dependencies.map(\.taskID)))
    }
    func validateProjectPlanningData(version:Int64,
                                     allowingHierarchyDependencyRepair:Bool = false) throws {
        guard version >= 5 else { return }
        let invalidStage = try rows("""
        SELECT 1 AS found FROM project_stages
        WHERE typeof(project_id)!='integer'
           OR typeof(name)!='text' OR name='' OR length(name)>60
           OR name!=trim(name) OR instr(name,char(0))>0
           OR typeof(position)!='integer' OR position<0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidStage.isEmpty else {
            throw PlannerError.storage("В этапах проекта обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        var currentProject:Int64?
        var expectedPosition:Int64 = 0
        for row in try rows("SELECT project_id,name,position FROM project_stages ORDER BY project_id,position,id") {
            guard let projectID = row["project_id"] as? Int64,
                  let rawName = row["name"] as? String,
                  let position = row["position"] as? Int64 else {
                throw PlannerError.storage("Повреждён порядок этапов проекта. Исходный файл не изменён.")
            }
            do {
                let canonical = try Validation.text(rawName,name:"Этап",limit:60,required:true)
                guard canonical == rawName else { throw PlannerError.storage("Неканоническое имя этапа.") }
            } catch {
                throw PlannerError.storage("В этапах проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            if currentProject != projectID { currentProject = projectID; expectedPosition = 0 }
            guard position == expectedPosition else {
                throw PlannerError.storage("Порядок этапов проекта содержит пропуск. Исходный файл не изменён.")
            }
            expectedPosition += 1
        }

        let invalidPlanning = try rows("""
        SELECT 1 AS found FROM task_planning
        WHERE typeof(task_id)!='integer'
           OR (stage_id IS NOT NULL AND typeof(stage_id)!='integer')
           OR typeof(start_date)!='text'
           OR typeof(manual_block_reason)!='text' OR length(manual_block_reason)>600
           OR manual_block_reason!=trim(manual_block_reason)
           OR instr(manual_block_reason,char(0))>0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidPlanning.isEmpty else {
            throw PlannerError.storage("В планировании задач обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        let crossProjectStage = try rows("""
        SELECT 1 AS found
        FROM task_planning planning
        JOIN tasks task ON task.id=planning.task_id
        JOIN project_stages stage ON stage.id=planning.stage_id
        JOIN projects project ON project.id=stage.project_id
        WHERE task.project<>project.name LIMIT 1
        """)
        guard crossProjectStage.isEmpty else {
            throw PlannerError.storage("Задача назначена этапу другого проекта. Исходный файл не изменён.")
        }
        for row in try rows("SELECT due_date FROM tasks") {
            guard let due = row["due_date"] as? String else {
                throw PlannerError.storage("Повреждена дата окончания задачи. Исходный файл не изменён.")
            }
            do {
                guard try Validation.day(due,optional:true) == due else {
                    throw PlannerError.storage("Неканоническая дата окончания.")
                }
            } catch {
                throw PlannerError.storage("Повреждена дата окончания задачи. Исходный файл не изменён.")
            }
        }
        for row in try rows("""
        SELECT planning.start_date,planning.manual_block_reason,tasks.due_date
        FROM task_planning planning JOIN tasks ON tasks.id=planning.task_id
        """) {
            guard let start = row["start_date"] as? String,
                  let due = row["due_date"] as? String,
                  let reason = row["manual_block_reason"] as? String else {
                throw PlannerError.storage("Повреждена запись планирования задачи. Исходный файл не изменён.")
            }
            do {
                let canonicalStart = try Validation.day(start,optional:true)
                let canonicalDue = try Validation.day(due,optional:true)
                let canonicalReason = try Validation.text(reason,name:"Причина блокировки",limit:600)
                guard canonicalStart == start,canonicalDue == due,canonicalReason == reason,
                      start.isEmpty || (!due.isEmpty && start <= due) else {
                    throw PlannerError.storage("Неканоническая запись планирования.")
                }
            } catch {
                throw PlannerError.storage("В планировании задач обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }

        let invalidDependency = try rows("""
        SELECT 1 AS found FROM task_dependencies
        WHERE typeof(task_id)!='integer' OR typeof(predecessor_task_id)!='integer'
           OR task_id=predecessor_task_id OR typeof(created_at)!='text'
        LIMIT 1
        """)
        guard invalidDependency.isEmpty else {
            throw PlannerError.storage("В зависимостях задач обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        let crossProjectDependency = try rows("""
        SELECT 1 AS found
        FROM task_dependencies dependency
        JOIN tasks task ON task.id=dependency.task_id
        JOIN tasks predecessor ON predecessor.id=dependency.predecessor_task_id
        WHERE task.project<>predecessor.project LIMIT 1
        """)
        guard crossProjectDependency.isEmpty else {
            throw PlannerError.storage("Зависимые задачи находятся в разных проектах. Исходный файл не изменён.")
        }
        let hierarchyDependencies = try hierarchyDependencies(version:version)
        let cycleSource = allowingHierarchyDependencyRepair ? """
        SELECT dependency.task_id,dependency.predecessor_task_id
        FROM task_dependencies dependency
        WHERE NOT EXISTS (
          SELECT 1 FROM (
            WITH RECURSIVE lineage(ancestor_id,descendant_id) AS (
              SELECT parent_task_id,child_task_id FROM task_hierarchy
              UNION
              SELECT lineage.ancestor_id,hierarchy.child_task_id
              FROM lineage
              JOIN task_hierarchy hierarchy
                ON hierarchy.parent_task_id=lineage.descendant_id
            )
            SELECT ancestor_id,descendant_id FROM lineage
          ) lineage
          WHERE (dependency.task_id=lineage.ancestor_id
                 AND dependency.predecessor_task_id=lineage.descendant_id)
             OR (dependency.predecessor_task_id=lineage.ancestor_id
                 AND dependency.task_id=lineage.descendant_id)
        )
        """ : "SELECT task_id,predecessor_task_id FROM task_dependencies"
        let cycle = try rows("""
        WITH RECURSIVE valid_dependencies(task_id,predecessor_task_id) AS (
          \(cycleSource)
        ),
        predecessors(origin,current) AS (
          SELECT task_id,predecessor_task_id FROM valid_dependencies
          UNION
          SELECT predecessors.origin,dependency.predecessor_task_id
          FROM predecessors
          JOIN valid_dependencies dependency ON dependency.task_id=predecessors.current
        )
        SELECT 1 AS found FROM predecessors WHERE origin=current LIMIT 1
        """)
        guard cycle.isEmpty else {
            throw PlannerError.storage("В зависимостях задач обнаружен цикл. Исходный файл не изменён.")
        }
        guard allowingHierarchyDependencyRepair || hierarchyDependencies.isEmpty else {
            throw PlannerError.storage("Зависимость связывает родительскую задачу с её подзадачей. Исходный файл не изменён.")
        }
        if version >= 7 { try validateProjectControlsData() }
    }
    private func validateProjectControlsData() throws {
        let invalidControls = try rows("""
        SELECT 1 AS found FROM project_stage_controls
        WHERE typeof(stage_id)!='integer'
           OR typeof(state)!='text'
           OR state NOT IN ('automatic','planned','active','paused','completed','skipped')
           OR typeof(planned_start_date)!='text' OR typeof(planned_end_date)!='text'
           OR typeof(accent)!='text'
           OR accent NOT IN ('automatic','blue','purple','teal','green','orange','indigo','red')
           OR typeof(wip_limit)!='integer' OR wip_limit NOT BETWEEN 0 AND 99
           OR typeof(owner)!='text' OR length(owner)>120
           OR owner!=trim(owner) OR instr(owner,char(0))>0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidControls.isEmpty else {
            throw PlannerError.storage("В настройках этапов обнаружены повреждённые управляющие поля. Исходный файл не изменён.")
        }
        for row in try rows("""
        SELECT stages.name,COALESCE(details.goal,'') AS goal,
               COALESCE(details.definition_of_done,'') AS definition_of_done,
               controls.state,controls.planned_start_date,controls.planned_end_date,
               controls.accent,controls.wip_limit,controls.owner
        FROM project_stage_controls controls
        JOIN project_stages stages ON stages.id=controls.stage_id
        LEFT JOIN project_stage_details details ON details.stage_id=stages.id
        """) {
            guard let name = row["name"] as? String,let goal = row["goal"] as? String,
                  let definition = row["definition_of_done"] as? String,
                  let rawState = row["state"] as? String,
                  let state = ProjectStageState(rawValue:rawState),
                  let start = row["planned_start_date"] as? String,
                  let end = row["planned_end_date"] as? String,
                  let rawAccent = row["accent"] as? String,
                  let accent = ProjectStageAccent(rawValue:rawAccent),
                  let wip = row["wip_limit"] as? Int64,
                  let owner = row["owner"] as? String else {
                throw PlannerError.storage("В настройках этапов обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            let raw = ProjectStageInput(
                name:name,goal:goal,definition_of_done:definition,state:state,
                planned_start_date:start,planned_end_date:end,accent:accent,wip_limit:Int(wip),
                owner:owner
            )
            do {
                guard try raw.validated() == raw else {
                    throw PlannerError.storage("Управляющие поля этапа не являются каноническими.")
                }
            } catch {
                throw PlannerError.storage("В настройках этапов обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }
        let invalidPlanningDetails = try rows("""
        SELECT 1 AS found FROM task_planning_details
        WHERE typeof(task_id)!='integer'
           OR typeof(kind)!='text'
           OR kind NOT IN ('task','feature','bug','research','technical_debt','documentation','testing')
           OR typeof(state)!='text'
           OR state NOT IN ('automatic','backlog','ready','in_progress','review','testing','paused')
           OR typeof(assignee)!='text' OR length(assignee)>120
           OR assignee!=trim(assignee) OR instr(assignee,char(0))>0
           OR typeof(story_points)!='integer' OR story_points NOT BETWEEN 0 AND 100
           OR typeof(labels_json)!='text' OR length(labels_json)>4096
           OR typeof(description)!='text' OR length(description)>5000
           OR description!=trim(description) OR instr(description,char(0))>0
           OR typeof(schedule_mode)!='text'
           OR schedule_mode NOT IN ('automatic','task','milestone')
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidPlanningDetails.isEmpty else {
            throw PlannerError.storage("В дополнительных настройках задач обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for row in try rows("""
        SELECT kind,state,assignee,story_points,labels_json,description,schedule_mode
        FROM task_planning_details ORDER BY task_id
        """) {
            guard let rawKind = row["kind"] as? String,
                  let kind = ProjectWorkItemKind(rawValue:rawKind),
                  let rawState = row["state"] as? String,
                  let state = ProjectWorkflowState(rawValue:rawState),
                  let assignee = row["assignee"] as? String,
                  let points = row["story_points"] as? Int64,
                  let labelsJSON = row["labels_json"] as? String,
                  let description = row["description"] as? String,
                  let rawScheduleMode = row["schedule_mode"] as? String,
                  let scheduleMode = ProjectScheduleMode(rawValue:rawScheduleMode) else {
                throw PlannerError.storage("В дополнительных настройках задач обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            do {
                let labels = try decoder.decode([String].self,from:Data(labelsJSON.utf8))
                let raw = TaskPlanningDetailsInput(
                    kind:kind,state:state,assignee:assignee,story_points:Int(points),labels:labels,
                    description:description,schedule_mode:scheduleMode
                )
                guard try raw.validated() == raw,
                      String(decoding:try encoder.encode(labels),as:UTF8.self) == labelsJSON else {
                    throw PlannerError.storage("Дополнительные настройки задачи не являются каноническими.")
                }
            } catch {
                throw PlannerError.storage("В дополнительных настройках задач обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }
    }
    func validateProjectKnowledgeData(version:Int64) throws {
        guard version >= 6 else { return }
        let invalidDetails = try rows("""
        SELECT 1 AS found FROM project_stage_details
        WHERE typeof(stage_id)!='integer'
           OR typeof(goal)!='text' OR length(goal)>1200 OR goal!=trim(goal) OR instr(goal,char(0))>0
           OR typeof(definition_of_done)!='text' OR length(definition_of_done)>2000
           OR definition_of_done!=trim(definition_of_done) OR instr(definition_of_done,char(0))>0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidDetails.isEmpty else {
            throw PlannerError.storage("В настройках этапов обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        for row in try rows("""
        SELECT stages.name,details.goal,details.definition_of_done
        FROM project_stage_details details
        JOIN project_stages stages ON stages.id=details.stage_id
        """) {
            guard let name = row["name"] as? String,let goal = row["goal"] as? String,
                  let definition = row["definition_of_done"] as? String else {
                throw PlannerError.storage("В настройках этапов обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            let raw = ProjectStageInput(name:name,goal:goal,definition_of_done:definition)
            do {
                guard try raw.validated() == raw else {
                    throw PlannerError.storage("Настройки этапа не являются каноническими.")
                }
            } catch {
                throw PlannerError.storage("В настройках этапов обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }

        let invalidNote = try rows("""
        SELECT 1 AS found FROM project_notes
        WHERE typeof(project_id)!='integer'
           OR (stage_id IS NOT NULL AND typeof(stage_id)!='integer')
           OR typeof(title)!='text' OR title='' OR length(title)>160
           OR title!=trim(title) OR instr(title,char(0))>0
           OR typeof(body)!='text' OR length(body)>20000
           OR body!=trim(body) OR instr(body,char(0))>0
           OR typeof(kind)!='text' OR kind NOT IN ('general','requirement','decision','risk','meeting')
           OR typeof(is_pinned)!='integer' OR is_pinned NOT IN (0,1)
           OR typeof(position)!='integer' OR position<0
           OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
        LIMIT 1
        """)
        guard invalidNote.isEmpty else {
            throw PlannerError.storage("В заметках проекта обнаружены повреждённые данные. Исходный файл не изменён.")
        }
        if version >= 8 {
            let invalidExtendedDetails = try rows("""
            SELECT 1 AS found FROM project_note_details
            WHERE typeof(note_id)!='integer'
               OR typeof(status)!='text' OR status NOT IN ('draft','active','resolved','archived')
               OR typeof(owner)!='text' OR length(owner)>120 OR owner!=trim(owner) OR instr(owner,char(0))>0
               OR typeof(tags_json)!='text' OR length(tags_json)>65536
               OR typeof(target_date)!='text' OR length(target_date)>10 OR instr(target_date,char(0))>0
               OR typeof(risk_impact)!='text'
               OR risk_impact NOT IN ('unspecified','low','medium','high','critical')
               OR typeof(risk_probability)!='text'
               OR risk_probability NOT IN ('unspecified','low','medium','high','critical')
               OR typeof(mitigation)!='text' OR length(mitigation)>4000
               OR mitigation!=trim(mitigation) OR instr(mitigation,char(0))>0
               OR typeof(decision_rationale)!='text' OR length(decision_rationale)>4000
               OR decision_rationale!=trim(decision_rationale) OR instr(decision_rationale,char(0))>0
               OR typeof(decision_date)!='text' OR length(decision_date)>10 OR instr(decision_date,char(0))>0
               OR typeof(occurred_date)!='text' OR length(occurred_date)>10 OR instr(occurred_date,char(0))>0
               OR typeof(participants_json)!='text' OR length(participants_json)>65536
               OR typeof(action_items_json)!='text' OR length(action_items_json)>65536
               OR typeof(created_at)!='text' OR typeof(updated_at)!='text'
            LIMIT 1
            """)
            guard invalidExtendedDetails.isEmpty else {
                throw PlannerError.storage("В настройках заметок проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
        }
        if version >= 9 {
            let invalidArchiveState = try rows("""
            SELECT 1 AS found
            FROM project_note_archive_states archive
            LEFT JOIN project_note_details details ON details.note_id=archive.note_id
            WHERE typeof(archive.note_id)!='integer'
               OR typeof(archive.previous_status)!='text'
               OR archive.previous_status NOT IN ('draft','active','resolved')
               OR typeof(archive.archived_at)!='text' OR archive.archived_at=''
               OR length(archive.archived_at)>64 OR instr(archive.archived_at,char(0))>0
               OR COALESCE(details.status,'active')!='archived'
            LIMIT 1
            """)
            guard invalidArchiveState.isEmpty else {
                throw PlannerError.storage(
                    "В истории архива заметок обнаружены повреждённые данные. Исходный файл не изменён."
                )
            }
            let missingArchiveState = try rows("""
            SELECT 1 AS found
            FROM project_note_details details
            LEFT JOIN project_note_archive_states archive ON archive.note_id=details.note_id
            WHERE details.status='archived' AND archive.note_id IS NULL
            LIMIT 1
            """)
            guard missingArchiveState.isEmpty else {
                throw PlannerError.storage(
                    "У архивной заметки отсутствует история восстановления. Исходный файл не изменён."
                )
            }
            for row in try rows(
                "SELECT archived_at FROM project_note_archive_states ORDER BY note_id"
            ) {
                guard let archivedAt = row["archived_at"] as? String,
                      PlannerClock.timestampDate(archivedAt) != nil else {
                    throw PlannerError.storage(
                        "В истории архива заметок обнаружена некорректная дата. Исходный файл не изменён."
                    )
                }
            }
        }
        let crossProjectStage = try rows("""
        SELECT 1 AS found
        FROM project_notes notes JOIN project_stages stages ON stages.id=notes.stage_id
        WHERE notes.project_id<>stages.project_id LIMIT 1
        """)
        guard crossProjectStage.isEmpty else {
            throw PlannerError.storage("Заметка связана с этапом другого проекта. Исходный файл не изменён.")
        }
        let noteRowsSQL:String
        if version >= 8 {
            noteRowsSQL = """
            SELECT notes.project_id,notes.title,notes.body,notes.kind,notes.stage_id,
                   notes.is_pinned,notes.position,
                   COALESCE(details.status,'active') AS note_status,
                   COALESCE(details.owner,'') AS note_owner,
                   COALESCE(details.tags_json,'[]') AS note_tags_json,
                   COALESCE(details.target_date,'') AS note_target_date,
                   COALESCE(details.risk_impact,'unspecified') AS note_risk_impact,
                   COALESCE(details.risk_probability,'unspecified') AS note_risk_probability,
                   COALESCE(details.mitigation,'') AS note_mitigation,
                   COALESCE(details.decision_rationale,'') AS note_decision_rationale,
                   COALESCE(details.decision_date,'') AS note_decision_date,
                   COALESCE(details.occurred_date,'') AS note_occurred_date,
                   COALESCE(details.participants_json,'[]') AS note_participants_json,
                   COALESCE(details.action_items_json,'[]') AS note_action_items_json
            FROM project_notes notes
            LEFT JOIN project_note_details details ON details.note_id=notes.id
            ORDER BY notes.project_id,notes.position,notes.id
            """
        } else {
            noteRowsSQL = """
            SELECT project_id,title,body,kind,stage_id,is_pinned,position,
                   'active' AS note_status,'' AS note_owner,'[]' AS note_tags_json,
                   '' AS note_target_date,'unspecified' AS note_risk_impact,
                   'unspecified' AS note_risk_probability,'' AS note_mitigation,
                   '' AS note_decision_rationale,'' AS note_decision_date,
                   '' AS note_occurred_date,'[]' AS note_participants_json,
                   '[]' AS note_action_items_json
            FROM project_notes ORDER BY project_id,position,id
            """
        }
        var currentProject:Int64?
        var expectedPosition:Int64 = 0
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for row in try rows(noteRowsSQL) {
            guard let projectID = row["project_id"] as? Int64,
                  let title = row["title"] as? String,let body = row["body"] as? String,
                  let rawKind = row["kind"] as? String,let kind = ProjectNoteKind(rawValue:rawKind),
                  let pinned = row["is_pinned"] as? Int64,let position = row["position"] as? Int64,
                  let rawStatus = row["note_status"] as? String,
                  let status = ProjectNoteStatus(rawValue:rawStatus),
                  let owner = row["note_owner"] as? String,
                  let tagsJSON = row["note_tags_json"] as? String,
                  let targetDate = row["note_target_date"] as? String,
                  let rawImpact = row["note_risk_impact"] as? String,
                  let impact = ProjectRiskLevel(rawValue:rawImpact),
                  let rawProbability = row["note_risk_probability"] as? String,
                  let probability = ProjectRiskLevel(rawValue:rawProbability),
                  let mitigation = row["note_mitigation"] as? String,
                  let rationale = row["note_decision_rationale"] as? String,
                  let decisionDate = row["note_decision_date"] as? String,
                  let occurredDate = row["note_occurred_date"] as? String,
                  let participantsJSON = row["note_participants_json"] as? String,
                  let actionsJSON = row["note_action_items_json"] as? String else {
                throw PlannerError.storage("В заметках проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            let stageID:Int64?
            if row["stage_id"] is NSNull { stageID = nil }
            else if let value = row["stage_id"] as? Int64 { stageID = value }
            else {
                throw PlannerError.storage("В заметках проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            do {
                let tags = try decoder.decode([String].self,from:Data(tagsJSON.utf8))
                let participants = try decoder.decode([String].self,from:Data(participantsJSON.utf8))
                let actions = try decoder.decode([String].self,from:Data(actionsJSON.utf8))
                let raw = ProjectNoteInput(
                    title:title,body:body,kind:kind,stage_id:stageID,is_pinned:pinned == 1,
                    status:status,owner:owner,tags:tags,target_date:targetDate,
                    risk_impact:impact,risk_probability:probability,mitigation:mitigation,
                    decision_rationale:rationale,decision_date:decisionDate,
                    occurred_date:occurredDate,participants:participants,action_items:actions
                )
                guard try raw.validated() == raw,
                      String(decoding:try encoder.encode(tags),as:UTF8.self) == tagsJSON,
                      String(decoding:try encoder.encode(participants),as:UTF8.self) == participantsJSON,
                      String(decoding:try encoder.encode(actions),as:UTF8.self) == actionsJSON else {
                    throw PlannerError.storage("Заметка проекта не является канонической.")
                }
            } catch {
                throw PlannerError.storage("В заметках проекта обнаружены повреждённые данные. Исходный файл не изменён.")
            }
            if currentProject != projectID { currentProject = projectID; expectedPosition = 0 }
            guard position == expectedPosition else {
                throw PlannerError.storage("Порядок заметок проекта содержит пропуск. Исходный файл не изменён.")
            }
            expectedPosition += 1
        }
    }
    func validateDiscussionAndSprintData(version:Int64) throws {
        guard version >= 15 else { return }

        let projectWorkspace = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT project_id,workspace_id FROM project_team_scopes"
        ).compactMap { row -> (Int64,String)? in
            guard let projectID = row["project_id"] as? Int64,
                  let workspaceID = row["workspace_id"] as? String else { return nil }
            return (projectID,workspaceID)
        })
        let memberWorkspace = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT id,workspace_id FROM team_members"
        ).compactMap { row -> (String,String)? in
            guard let id = row["id"] as? String,
                  let workspaceID = row["workspace_id"] as? String else { return nil }
            return (id,workspaceID)
        })
        let projectMembershipKeys = Set(try rows(
            "SELECT project_id,member_id FROM project_memberships"
        ).compactMap { row -> String? in
            guard let projectID = row["project_id"] as? Int64,
                  let memberID = row["member_id"] as? String else { return nil }
            return "\(projectID):\(memberID)"
        })
        var commentProjects:[String:Int64] = [:],commentTaskScopes:[String:Int64] = [:]
        var commentParents:[String:String] = [:]
        var commentCreatedAt:[String:String] = [:]
        for row in try rows("SELECT * FROM project_comments ORDER BY project_id,created_at,rowid") {
            guard let rawID = row["id"] as? String,
                  TeamEntityID(storageValue:rawID)?.storageValue == rawID,
                  let projectID = row["project_id"] as? Int64,
                  let authorName = row["author_display_name"] as? String,
                  let body = row["body"] as? String,
                  let createdAt = row["created_at"] as? String,
                  let updatedAt = row["updated_at"] as? String,
                  let recordVersion = row["version"] as? Int64,
                  (1..<Int64.max).contains(recordVersion),
                  PlannerClock.canonicalTimestamp(createdAt) == createdAt,
                  PlannerClock.canonicalTimestamp(updatedAt) == updatedAt,
                  updatedAt >= createdAt,
                  (try? Validation.text(
                    authorName,name:"Автор комментария",limit:120,required:true
                  )) == authorName,
                  (try? ProjectCommentInput(
                    body:body,taskID:row["task_id"] as? Int64
                  ).validated().body) == body else {
                throw PlannerError.storage(
                    "В комментариях проекта обнаружены повреждённые данные. Исходный файл не изменён."
                )
            }
            if let taskID = row["task_id"] as? Int64 {
                guard let task = try rows("""
                SELECT projects.id AS project_id FROM tasks
                JOIN projects ON projects.name=tasks.project WHERE tasks.id=? LIMIT 1
                """,[.int(taskID)]).first,
                      task["project_id"] as? Int64 == projectID else {
                    throw PlannerError.storage(
                        "Комментарий связан с задачей другого проекта. Исходный файл не изменён."
                    )
                }
            } else if !(row["task_id"] is NSNull) {
                throw PlannerError.storage("Комментарий содержит повреждённую связь с задачей.")
            }
            if let authorID = row["author_member_id"] as? String {
                guard TeamEntityID(storageValue:authorID)?.storageValue == authorID,
                      memberWorkspace[authorID] == projectWorkspace[projectID],
                      projectMembershipKeys.contains("\(projectID):\(authorID)") else {
                    throw PlannerError.storage(
                        "Автор комментария не связан с командой проекта."
                    )
                }
            } else if !(row["author_member_id"] is NSNull) {
                throw PlannerError.storage("Комментарий содержит повреждённого автора.")
            }
            commentProjects[rawID] = projectID
            commentTaskScopes[rawID] = row["task_id"] as? Int64 ?? 0
            commentCreatedAt[rawID] = createdAt
            if version >= 16 {
                func canonicalIDs<T:Codable & Hashable>(
                    _ field:String,_ type:T.Type
                ) throws -> [T] {
                    guard let json = row[field] as? String,
                          let data = json.data(using:.utf8),
                          let values = try? JSONDecoder().decode([T].self,from:data),
                          values.count <= 100,
                          Set(values).count == values.count,
                          String(decoding:try JSONEncoder().encode(values),as:UTF8.self) == json else {
                        throw PlannerError.storage("Ссылки комментария повреждены.")
                    }
                    return values
                }
                let mentions = try canonicalIDs("mentions_json",String.self)
                let memberLinks = try canonicalIDs("member_links_json",String.self)
                let taskLinks = try canonicalIDs("task_links_json",Int64.self)
                let stageLinks = try canonicalIDs("stage_links_json",Int64.self)
                let materialLinks = try canonicalIDs("material_links_json",Int64.self)
                guard (mentions + memberLinks).allSatisfy({ raw in
                    TeamEntityID(storageValue:raw)?.storageValue == raw &&
                    projectMembershipKeys.contains("\(projectID):\(raw)")
                }),taskLinks.allSatisfy({ $0 > 0 }),stageLinks.allSatisfy({ $0 > 0 }),
                      materialLinks.allSatisfy({ $0 > 0 }) else {
                    throw PlannerError.storage("Комментарий содержит некорректные ссылки.")
                }
                for taskID in taskLinks {
                    let linked = try rows("""
                    SELECT projects.id AS project_id FROM tasks
                    JOIN projects ON projects.name=tasks.project WHERE tasks.id=? LIMIT 1
                    """,[.int(taskID)]).first?["project_id"] as? Int64
                    guard linked == projectID else {
                        throw PlannerError.storage("Комментарий ссылается на задачу другого проекта.")
                    }
                }
                for (table,ids) in [("project_stages",stageLinks),("project_materials",materialLinks)] {
                    for id in ids {
                        let linked = try rows(
                            "SELECT project_id FROM \(table) WHERE id=? LIMIT 1",[.int(id)]
                        ).first?["project_id"] as? Int64
                        guard linked == projectID else {
                            throw PlannerError.storage("Комментарий ссылается на объект другого проекта.")
                        }
                    }
                }
                for field in ["edited_at","deleted_at"] {
                    if let stamp = row[field] as? String {
                        guard PlannerClock.canonicalTimestamp(stamp) == stamp,
                              stamp >= createdAt,stamp <= updatedAt else {
                            throw PlannerError.storage("Время изменения комментария повреждено.")
                        }
                    } else if !(row[field] is NSNull) {
                        throw PlannerError.storage("Время изменения комментария повреждено.")
                    }
                }
                if let parent = row["parent_comment_id"] as? String {
                    guard TeamEntityID(storageValue:parent)?.storageValue == parent,
                          parent != rawID else {
                        throw PlannerError.storage("Ответ ссылается на некорректный комментарий.")
                    }
                    commentParents[rawID] = parent
                } else if !(row["parent_comment_id"] is NSNull) {
                    throw PlannerError.storage("Ответ содержит повреждённую связь.")
                }
            }
        }
        if version >= 16 {
            for (id,parent) in commentParents {
                guard let projectID = commentProjects[id],
                      commentProjects[parent] == projectID,
                      commentTaskScopes[parent] == commentTaskScopes[id] else {
                    throw PlannerError.storage("Ответ связан с обсуждением другого проекта.")
                }
            }
            // Each comment has at most one parent. Memoizing completed paths
            // makes cycle validation O(n) even for very deep imported chains.
            var completed:Set<String> = []
            for start in commentProjects.keys where !completed.contains(start) {
                var path:[String] = [],pathSet:Set<String> = [],cursor:String? = start
                while let value = cursor,!completed.contains(value) {
                    guard pathSet.insert(value).inserted else {
                        throw PlannerError.storage("В ответах на комментарии обнаружен цикл.")
                    }
                    path.append(value)
                    cursor = commentParents[value]
                }
                completed.formUnion(path)
            }
            for row in try rows("SELECT * FROM project_discussion_states") {
                guard let projectID = row["project_id"] as? Int64,
                      let kind = row["scope_kind"] as? String,["project","task"].contains(kind),
                      let scopeID = row["scope_id"] as? Int64,scopeID > 0,
                      let principal = row["principal_key"] as? String,
                      let watching = row["is_watching"] as? Int64,[0,1].contains(watching),
                      let updated = row["updated_at"] as? String,
                      PlannerClock.canonicalTimestamp(updated) == updated,
                      (kind == "project" ? scopeID == projectID : true) else {
                    throw PlannerError.storage("Состояние обсуждения повреждено.")
                }
                if kind == "task" {
                    guard let taskProject = try rows("""
                    SELECT projects.id AS project_id FROM tasks
                    JOIN projects ON projects.name=tasks.project WHERE tasks.id=? LIMIT 1
                    """,[.int(scopeID)]).first?["project_id"] as? Int64,
                          taskProject == projectID else {
                        throw PlannerError.storage("Состояние обсуждения связано с другой задачей.")
                    }
                }
                if principal == "localAdministrator" {
                    guard row["member_id"] is NSNull else {
                        throw PlannerError.storage("Локальное состояние обсуждения содержит участника.")
                    }
                } else {
                    guard let memberID = row["member_id"] as? String,
                          principal == "member:\(memberID)",
                          projectMembershipKeys.contains("\(projectID):\(memberID)") else {
                        throw PlannerError.storage("Состояние обсуждения содержит неизвестного участника.")
                    }
                }
                if let stamp = row["last_read_at"] as? String {
                    guard PlannerClock.canonicalTimestamp(stamp) == stamp,
                          stamp <= updated else {
                        throw PlannerError.storage("Время прочтения обсуждения повреждено.")
                    }
                } else if !(row["last_read_at"] is NSNull) {
                    throw PlannerError.storage("Время прочтения обсуждения повреждено.")
                }
                if let commentID = row["last_read_comment_id"] as? String {
                    guard let stamp = row["last_read_at"] as? String,
                          commentProjects[commentID] == projectID,
                          (kind != "task" || commentTaskScopes[commentID] == scopeID),
                          commentCreatedAt[commentID] == stamp else {
                        throw PlannerError.storage("Курсор прочтения относится к другому проекту.")
                    }
                } else if !(row["last_read_comment_id"] is NSNull) {
                    throw PlannerError.storage("Курсор прочтения поврежден.")
                }
            }
        }

        var currentProject:Int64?,expectedPosition = 0
        var names:Set<String> = []
        for row in try rows("SELECT * FROM project_sprints ORDER BY project_id,position,id") {
            guard let rawID = row["id"] as? String,
                  TeamEntityID(storageValue:rawID)?.storageValue == rawID,
                  let projectID = row["project_id"] as? Int64,
                  let name = row["name"] as? String,let goal = row["goal"] as? String,
                  let rawState = row["state"] as? String,
                  let state = ProjectSprintState(rawValue:rawState),
                  let start = row["start_date"] as? String,
                  let end = row["end_date"] as? String,
                  let position = row["position"] as? Int64,
                  let createdAt = row["created_at"] as? String,
                  let updatedAt = row["updated_at"] as? String,
                  let recordVersion = row["version"] as? Int64,
                  (1..<Int64.max).contains(recordVersion),
                  PlannerClock.canonicalTimestamp(createdAt) == createdAt,
                  PlannerClock.canonicalTimestamp(updatedAt) == updatedAt,
                  updatedAt >= createdAt else {
                throw PlannerError.storage(
                    "В спринтах проекта обнаружены повреждённые данные. Исходный файл не изменён."
                )
            }
            let input = ProjectSprintInput(
                name:name,goal:goal,state:state,startDate:start,endDate:end
            )
            let previousState:ProjectSprintState?
            if row["archived_previous_state"] is NSNull {
                previousState = nil
            } else if let rawPrevious = row["archived_previous_state"] as? String,
                      let value = ProjectSprintState(rawValue:rawPrevious),value != .archived {
                previousState = value
            } else {
                throw PlannerError.storage("Состояние восстановления спринта повреждено.")
            }
            guard (try? input.validated()) == input,
                  (state == .archived) == (previousState != nil) else {
                throw PlannerError.storage("Спринт проекта не является каноническим.")
            }
            if currentProject != projectID {
                currentProject = projectID
                expectedPosition = 0
                names = []
            }
            guard position == Int64(expectedPosition),
                  names.insert(name.folding(
                    options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                    locale:Locale(identifier:"ru_RU")
                  )).inserted else {
                throw PlannerError.storage("Порядок или названия спринтов проекта повреждены.")
            }
            expectedPosition += 1
        }
        let crossProjectAssignment = try rows("""
        SELECT 1 AS found FROM task_sprint_assignments assignments
        JOIN tasks ON tasks.id=assignments.task_id
        JOIN projects ON projects.name=tasks.project
        JOIN project_sprints sprints ON sprints.id=assignments.sprint_id
        WHERE projects.id<>sprints.project_id
           OR typeof(assignments.created_at)!='text'
           OR typeof(assignments.updated_at)!='text'
        LIMIT 1
        """)
        guard crossProjectAssignment.isEmpty else {
            throw PlannerError.storage(
                "Назначение спринта относится к задаче другого проекта. Исходный файл не изменён."
            )
        }
        for row in try rows(
            "SELECT sprint_id,created_at,updated_at FROM task_sprint_assignments ORDER BY task_id"
        ) {
            guard let sprintID = row["sprint_id"] as? String,
                  TeamEntityID(storageValue:sprintID)?.storageValue == sprintID,
                  let createdAt = row["created_at"] as? String,
                  let updatedAt = row["updated_at"] as? String,
                  PlannerClock.canonicalTimestamp(createdAt) == createdAt,
                  PlannerClock.canonicalTimestamp(updatedAt) == updatedAt,
                  updatedAt >= createdAt else {
                throw PlannerError.storage("Назначение спринта содержит повреждённое время.")
            }
        }
    }
    func validateTeamData(version:Int64) throws {
        guard version >= 12 else { return }

        func identifier(_ raw:Any?,field:String) throws -> TeamEntityID {
            guard let text = raw as? String,
                  let value = TeamEntityID(storageValue:text),value.storageValue == text else {
                throw PlannerError.storage("Поле \(field) содержит неканонический UUID. Исходный файл не изменён.")
            }
            return value
        }
        func metadata(_ row:[String:Any],context:String) throws -> VersionedRecordMetadata {
            guard let created = row["created_at"] as? String,
                  let updated = row["updated_at"] as? String,
                  let version = row["version"] as? Int64,
                  row["archived_at"] is NSNull || row["archived_at"] is String else {
                throw PlannerError.storage("В \(context) повреждены метаданные. Исходный файл не изменён.")
            }
            let value = VersionedRecordMetadata(
                createdAt:created,updatedAt:updated,version:version,
                archivedAt:row["archived_at"] as? String
            )
            do { return try value.validated() }
            catch {
                throw PlannerError.storage("В \(context) повреждены метаданные. Исходный файл не изменён.")
            }
        }

        var workspaces:[TeamEntityID:TeamWorkspace] = [:]
        for row in try rows("SELECT * FROM team_workspaces ORDER BY created_at,id") {
            let id = try identifier(row["id"],field:"team_workspaces.id")
            guard let name = row["name"] as? String else {
                throw PlannerError.storage("В справочнике рабочих пространств повреждена запись.")
            }
            let value = TeamWorkspace(
                id:id,name:name,metadata:try metadata(row,context:"рабочем пространстве")
            )
            do { workspaces[id] = try value.validated() }
            catch {
                throw PlannerError.storage("В справочнике рабочих пространств повреждена запись. Исходный файл не изменён.")
            }
        }
        guard !workspaces.isEmpty,workspaces.values.contains(where:{ !$0.metadata.isArchived }) else {
            throw PlannerError.storage("В базе отсутствует активное рабочее пространство.")
        }

        var members:[TeamEntityID:TeamMember] = [:]
        for row in try rows("SELECT * FROM team_members ORDER BY created_at,id") {
            let id = try identifier(row["id"],field:"team_members.id")
            let workspaceID = try identifier(row["workspace_id"],field:"team_members.workspace_id")
            guard workspaces[workspaceID] != nil,
                  let name = row["display_name"] as? String,
                  let title = row["job_title"] as? String,
                  let email = row["email"] as? String,
                  let phone = row["phone"] as? String,
                  let contact = row["contact_note"] as? String,
                  let accentRaw = row["accent"] as? String,
                  let accent = ProjectAccent(rawValue:accentRaw),
                  row["avatar_data"] is NSNull || row["avatar_data"] is Data else {
                throw PlannerError.storage("В справочнике участников повреждена запись. Исходный файл не изменён.")
            }
            let value = TeamMember(
                id:id,workspaceID:workspaceID,displayName:name,jobTitle:title,email:email,
                phone:phone,contactNote:contact,accent:accent,avatarData:row["avatar_data"] as? Data,
                metadata:try metadata(row,context:"участнике")
            )
            do { members[id] = try value.validated() }
            catch {
                throw PlannerError.storage("В справочнике участников повреждена запись. Исходный файл не изменён.")
            }
        }

        let projectIDs = Set(try rows("SELECT id FROM projects").compactMap { $0["id"] as? Int64 })
        var scopes:[Int64:ProjectTeamScope] = [:]
        for row in try rows("SELECT * FROM project_team_scopes ORDER BY project_id") {
            guard let projectID = row["project_id"] as? Int64,projectIDs.contains(projectID) else {
                throw PlannerError.storage("Командная область ссылается на отсутствующий проект.")
            }
            let workspaceID = try identifier(
                row["workspace_id"],field:"project_team_scopes.workspace_id"
            )
            guard workspaces[workspaceID] != nil else {
                throw PlannerError.storage("Командная область ссылается на отсутствующее пространство.")
            }
            let value = ProjectTeamScope(
                projectID:projectID,workspaceID:workspaceID,
                metadata:try metadata(row,context:"командной области проекта")
            )
            do { scopes[projectID] = try value.validated() }
            catch {
                throw PlannerError.storage("Командная область проекта повреждена. Исходный файл не изменён.")
            }
        }
        guard Set(scopes.keys) == projectIDs else {
            throw PlannerError.storage("Не для каждого проекта создана командная область.")
        }

        struct MembershipState {
            let value:ProjectMembership
        }
        var memberships:[String:MembershipState] = [:]
        var activeMemberships:[Int64:[ProjectMembership]] = [:]
        for row in try rows("SELECT * FROM project_memberships ORDER BY project_id,created_at,id") {
            let id = try identifier(row["id"],field:"project_memberships.id")
            let workspaceID = try identifier(
                row["workspace_id"],field:"project_memberships.workspace_id"
            )
            let memberID = try identifier(row["member_id"],field:"project_memberships.member_id")
            guard let projectID = row["project_id"] as? Int64,
                  let rawRole = row["role"] as? String,
                  let role = ProjectMembershipRole(rawValue:rawRole),
                  let scope = scopes[projectID],scope.workspaceID == workspaceID,
                  let member = members[memberID],member.workspaceID == workspaceID else {
                throw PlannerError.storage("Участие в проекте имеет несовместимые связи.")
            }
            let value = ProjectMembership(
                id:id,workspaceID:workspaceID,projectID:projectID,memberID:memberID,role:role,
                metadata:try metadata(row,context:"участии в проекте")
            )
            do {
                let checked = try value.validated()
                memberships["\(projectID):\(memberID.storageValue)"] = MembershipState(value:checked)
                if !checked.metadata.isArchived {
                    guard member.isActive,!scope.metadata.isArchived,
                          workspaces[workspaceID]?.metadata.isArchived == false else {
                        throw PlannerError.storage("Активное участие связано с неактивной командной сущностью.")
                    }
                    activeMemberships[projectID,default:[]].append(checked)
                }
            } catch {
                throw PlannerError.storage("Участие в проекте повреждено. Исходный файл не изменён.")
            }
        }

        let stageProjects = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT id,project_id FROM project_stages"
        ).compactMap { row -> (Int64,Int64)? in
            guard let id = row["id"] as? Int64,let project = row["project_id"] as? Int64 else { return nil }
            return (id,project)
        })
        let taskProjects = Dictionary(uniqueKeysWithValues:try rows("""
        SELECT tasks.id,projects.id AS project_id
        FROM tasks JOIN projects ON projects.name=tasks.project
        """).compactMap { row -> (Int64,Int64)? in
            guard let id = row["id"] as? Int64,let project = row["project_id"] as? Int64 else { return nil }
            return (id,project)
        })
        let noteRows = try rows("SELECT id,project_id,kind FROM project_notes")
        let noteProjects = Dictionary(uniqueKeysWithValues:noteRows.compactMap { row -> (Int64,Int64)? in
            guard let id = row["id"] as? Int64,let project = row["project_id"] as? Int64 else { return nil }
            return (id,project)
        })
        let meetingNoteIDs = Set(noteRows.compactMap { row -> Int64? in
            row["kind"] as? String == ProjectNoteKind.meeting.rawValue ? row["id"] as? Int64 : nil
        })

        var activeAssignments:[ProjectTeamAssignment] = []
        for row in try rows("SELECT * FROM project_team_assignments ORDER BY created_at,id") {
            let id = try identifier(row["id"],field:"project_team_assignments.id")
            let memberID = try identifier(
                row["member_id"],field:"project_team_assignments.member_id"
            )
            guard let projectID = row["project_id"] as? Int64,
                  let rawTarget = row["target_kind"] as? String,
                  let target = TeamAssignmentTargetKind(rawValue:rawTarget),
                  let targetID = row["target_id"] as? Int64,
                  let rawKind = row["responsibility"] as? String,
                  let responsibility = TeamResponsibilityKind(rawValue:rawKind),
                  let member = members[memberID],let scope = scopes[projectID],
                  member.workspaceID == scope.workspaceID else {
                throw PlannerError.storage("Командное назначение имеет несовместимые связи.")
            }
            let value = ProjectTeamAssignment(
                id:id,projectID:projectID,targetKind:target,targetID:targetID,
                memberID:memberID,responsibility:responsibility,
                metadata:try metadata(row,context:"командном назначении")
            )
            let checked:ProjectTeamAssignment
            do { checked = try value.validated() }
            catch {
                throw PlannerError.storage("Командное назначение повреждено. Исходный файл не изменён.")
            }
            let targetMatches:Bool
            switch checked.targetKind {
            case .project: targetMatches = projectIDs.contains(targetID) && targetID == projectID
            case .stage: targetMatches = stageProjects[targetID] == projectID
            case .task: targetMatches = taskProjects[targetID] == projectID
            case .note: targetMatches = noteProjects[targetID] == projectID
            }
            guard targetMatches,
                  checked.responsibility != .meetingParticipant || meetingNoteIDs.contains(targetID) else {
                throw PlannerError.storage("Командное назначение относится к неверному объекту проекта.")
            }
            if !checked.metadata.isArchived {
                guard member.isActive,
                      let membership = memberships["\(projectID):\(memberID.storageValue)"]?.value,
                      !membership.metadata.isArchived else {
                    throw PlannerError.storage("Активное назначение принадлежит неактивному участнику проекта.")
                }
                if membership.role == .viewer,
                   ![TeamResponsibilityKind.watcher,.meetingParticipant].contains(checked.responsibility) {
                    throw PlannerError.storage("Наблюдателю назначена исполнительская ответственность.")
                }
                activeAssignments.append(checked)
            }
        }

        let taskGroups = Dictionary(grouping:activeAssignments.filter { $0.targetKind == .task }) {
            "\($0.targetID):\($0.memberID.storageValue)"
        }
        for group in taskGroups.values {
            let roles = Set(group.map(\.responsibility))
            guard !(roles.contains(.primaryAssignee) && roles.contains(.collaborator)) else {
                throw PlannerError.storage("Основной исполнитель повторяется среди соисполнителей.")
            }
        }
        for (projectID,active) in activeMemberships where !active.isEmpty {
            let owners = active.filter { $0.role == .owner }
            guard owners.count <= 1 else {
                throw PlannerError.storage("У проекта не может быть нескольких активных владельцев.")
            }
            let leaders = activeAssignments.filter {
                $0.projectID == projectID && $0.targetKind == .project &&
                $0.responsibility == .projectOwner
            }
            if owners.isEmpty {
                guard leaders.isEmpty else {
                    throw PlannerError.storage("Назначение руководителя не подтверждено ролью владельца.")
                }
            } else {
                guard leaders.count == 1,leaders[0].memberID == owners[0].memberID else {
                    throw PlannerError.storage("У команды проекта должен быть один действующий руководитель-владелец.")
                }
            }
        }
    }
    func validateProjectAuditData(version:Int64) throws {
        if version >= 14 {
            try validateActivityLogData()
            return
        }
        guard version >= 13 else { return }
        let workspaceIDs = Set(try rows("SELECT id FROM team_workspaces").compactMap {
            $0["id"] as? String
        })
        let memberWorkspace = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT id,workspace_id FROM team_members"
        ).compactMap { row -> (String,String)? in
            guard let id = row["id"] as? String,
                  let workspaceID = row["workspace_id"] as? String else { return nil }
            return (id,workspaceID)
        })
        let projectWorkspace = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT project_id,workspace_id FROM project_team_scopes"
        ).compactMap { row -> (Int64,String)? in
            guard let projectID = row["project_id"] as? Int64,
                  let workspaceID = row["workspace_id"] as? String else { return nil }
            return (projectID,workspaceID)
        })
        for row in try rows("SELECT * FROM project_audit_events ORDER BY occurred_at,id") {
            guard let rawID = row["id"] as? String,
                  let id = TeamEntityID(storageValue:rawID),id.storageValue == rawID,
                  let workspaceID = row["workspace_id"] as? String,
                  workspaceIDs.contains(workspaceID),
                  let rawActorKind = row["actor_kind"] as? String,
                  let actorKind = ProjectAuditActorKind(rawValue:rawActorKind),
                  let rawAction = row["action"] as? String,
                  ProjectAuthorizationAction(rawValue:rawAction) != nil,
                  let targetKind = row["target_kind"] as? String,
                  (1...80).contains(targetKind.count),
                  let occurredAt = row["occurred_at"] as? String,
                  PlannerClock.timestampDate(occurredAt) != nil,
                  let detailsJSON = row["details_json"] as? String,
                  detailsJSON.utf8.count <= 16_384,
                  let details = try? JSONSerialization.jsonObject(with:Data(detailsJSON.utf8)),
                  details is [String:Any] else {
                throw PlannerError.storage("Журнал действий проекта содержит повреждённую запись. Исходный файл не изменён.")
            }
            guard let canonicalData = try? JSONSerialization.data(
                withJSONObject:details,options:[.sortedKeys,.withoutEscapingSlashes]
            ),String(decoding:canonicalData,as:UTF8.self) == detailsJSON else {
                throw PlannerError.storage("Детали журнала действий не являются каноническим JSON.")
            }
            let projectID = row["project_id"] as? Int64
            if let projectID {
                guard projectWorkspace[projectID] == workspaceID else {
                    throw PlannerError.storage("Журнал действий относится к неверному пространству проекта.")
                }
            } else if !(row["project_id"] is NSNull) {
                throw PlannerError.storage("Журнал действий содержит повреждённый идентификатор проекта.")
            }
            let action = ProjectAuthorizationAction(rawValue:rawAction)!
            let isWorkspaceAction = [
                ProjectAuthorizationAction.manageWorkspaceMembers,.manageWorkspaceData
            ].contains(action)
            guard isWorkspaceAction ? projectID == nil : projectID != nil else {
                throw PlannerError.storage("Действие в журнале имеет несовместимую область авторизации.")
            }
            let memberID = row["actor_member_id"] as? String
            if actorKind == .member {
                guard let memberID,
                      let parsed = TeamEntityID(storageValue:memberID),parsed.storageValue == memberID,
                      memberWorkspace[memberID] == workspaceID else {
                    throw PlannerError.storage("Журнал действий содержит неизвестного участника.")
                }
                guard !isWorkspaceAction,action != .createProject else {
                    throw PlannerError.storage("Участник не может быть автором административного действия рабочего пространства.")
                }
            } else if !(row["actor_member_id"] is NSNull) {
                throw PlannerError.storage("Системное действие не должно ссылаться на участника.")
            }
            if actorKind == .system,action != .manageWorkspaceData {
                throw PlannerError.storage("Системный actor указан для пользовательского действия.")
            }
            if let targetID = row["target_id"] as? String {
                guard (1...120).contains(targetID.count) else {
                    throw PlannerError.storage("Журнал действий содержит повреждённый объект действия.")
                }
            } else if !(row["target_id"] is NSNull) {
                throw PlannerError.storage("Журнал действий содержит повреждённый объект действия.")
            }
        }
    }
    private func validateActivityLogData() throws {
        let tableNames = Set(try rows(
            "SELECT name FROM sqlite_master WHERE type='table'"
        ).compactMap { $0["name"] as? String })
        let validatesDiscussionEntities = tableNames.contains("project_comments") &&
            tableNames.contains("project_sprints")
        let workspaceIDs = Set(try rows("SELECT id FROM team_workspaces").compactMap {
            $0["id"] as? String
        })
        let memberWorkspace = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT id,workspace_id FROM team_members"
        ).compactMap { row -> (String,String)? in
            guard let id = row["id"] as? String,
                  let workspaceID = row["workspace_id"] as? String else { return nil }
            return (id,workspaceID)
        })
        let projectWorkspace = Dictionary(uniqueKeysWithValues:try rows(
            "SELECT project_id,workspace_id FROM project_team_scopes"
        ).compactMap { row -> (Int64,String)? in
            guard let projectID = row["project_id"] as? Int64,
                  let workspaceID = row["workspace_id"] as? String else { return nil }
            return (projectID,workspaceID)
        })
        let projectMembershipKeys = Set(try rows(
            "SELECT project_id,member_id FROM project_memberships"
        ).compactMap { row -> String? in
            guard let projectID = row["project_id"] as? Int64,
                  let memberID = row["member_id"] as? String else { return nil }
            return "\(projectID):\(memberID)"
        })
        let decoder = JSONDecoder(),encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        for row in try rows("SELECT * FROM activity_log ORDER BY occurred_at,id") {
            guard let rawID = row["id"] as? String,
                  let id = TeamEntityID(storageValue:rawID),id.storageValue == rawID,
                  let workspaceID = row["workspace_id"] as? String,
                  workspaceIDs.contains(workspaceID),
                  let actorName = row["actor_display_name"] as? String,
                  (1...120).contains(actorName.count),!actorName.contains("\0"),
                  let rawActorKind = row["actor_kind"] as? String,
                  let actorKind = ProjectAuditActorKind(rawValue:rawActorKind),
                  let rawAuthorization = row["authorization_action"] as? String,
                  let authorization = ProjectAuthorizationAction(rawValue:rawAuthorization),
                  let rawEntity = row["entity_kind"] as? String,
                  let entity = ActivityLogEntityKind(rawValue:rawEntity),
                  let rawAction = row["activity_action"] as? String,
                  ActivityLogAction(rawValue:rawAction) != nil,
                  let rawSource = row["source"] as? String,
                  ActivityLogSource(rawValue:rawSource) != nil,
                  let occurredAt = row["occurred_at"] as? String,
                  PlannerClock.isCanonicalTimestamp(occurredAt),
                  let changesJSON = row["changed_fields_json"] as? String,
                  changesJSON.utf8.count <= 32_768,
                  let changes = try? decoder.decode(
                    [String:ActivityFieldChange].self,from:Data(changesJSON.utf8)
                  ),String(decoding:try encoder.encode(changes),as:UTF8.self) == changesJSON,
                  activityChangesAreSanitized(changes) else {
                throw PlannerError.storage("Единый журнал активности содержит повреждённую запись. Исходный файл не изменён.")
            }
            let projectID = row["project_id"] as? Int64
            if let projectID {
                guard projectWorkspace[projectID] == workspaceID else {
                    throw PlannerError.storage("Событие активности относится к неверному пространству проекта.")
                }
            } else if !(row["project_id"] is NSNull) {
                throw PlannerError.storage("Событие активности содержит повреждённый проект.")
            }
            let workspaceAction = [
                ProjectAuthorizationAction.manageWorkspaceMembers,.manageWorkspaceData
            ].contains(authorization)
            guard workspaceAction ? projectID == nil : projectID != nil else {
                throw PlannerError.storage("Событие активности имеет несовместимую область авторизации.")
            }
            let memberID = row["actor_member_id"] as? String
            if actorKind == .member {
                guard let memberID,let parsed = TeamEntityID(storageValue:memberID),
                      parsed.storageValue == memberID,memberWorkspace[memberID] == workspaceID else {
                    throw PlannerError.storage("Событие активности содержит неизвестного автора.")
                }
                if let projectID,
                   !projectMembershipKeys.contains("\(projectID):\(memberID)") {
                    throw PlannerError.storage(
                        "Автор события активности не связан с командой проекта."
                    )
                }
            } else if !(row["actor_member_id"] is NSNull) {
                throw PlannerError.storage("Системный автор события не должен ссылаться на участника.")
            }
            if actorKind == .system,authorization != .manageWorkspaceData {
                throw PlannerError.storage("Системный actor указан для пользовательского события.")
            }
            if let entityID = row["entity_id"] as? String {
                guard (1...120).contains(entityID.count),!entityID.contains("\0") else {
                    throw PlannerError.storage("Событие активности содержит повреждённый объект.")
                }
                if validatesDiscussionEntities,let projectID,
                   let uuid = TeamEntityID(storageValue:entityID) {
                    let table:String?
                    switch entity {
                    case .comment: table = "project_comments"
                    case .sprint: table = "project_sprints"
                    default: table = nil
                    }
                    if let table,let liveProjectID = try rows(
                        "SELECT project_id FROM \(table) WHERE id=? LIMIT 1",
                        [.text(uuid.storageValue)]
                    ).first?["project_id"] as? Int64,liveProjectID != projectID {
                        throw PlannerError.storage(
                            "Событие активности ссылается на объект другого проекта."
                        )
                    }
                }
            } else if !(row["entity_id"] is NSNull) {
                throw PlannerError.storage("Событие активности содержит повреждённый объект.")
            }
            if let correlationID = row["correlation_id"] as? String {
                guard let parsed = TeamEntityID(storageValue:correlationID),
                      parsed.storageValue == correlationID else {
                    throw PlannerError.storage("Событие активности содержит повреждённую корреляцию.")
                }
            } else if !(row["correlation_id"] is NSNull) {
                throw PlannerError.storage("Событие активности содержит повреждённую корреляцию.")
            }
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
    private func configureV3() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS task_hierarchy (
          child_task_id INTEGER PRIMARY KEY,
          parent_task_id INTEGER NOT NULL,
          position INTEGER NOT NULL CHECK(position >= 0),
          FOREIGN KEY(child_task_id) REFERENCES tasks(id) ON DELETE CASCADE,
          FOREIGN KEY(parent_task_id) REFERENCES tasks(id) ON DELETE RESTRICT,
          CHECK(child_task_id <> parent_task_id),
          UNIQUE(parent_task_id, position)
        );
        """)
    }
    private func configureV4() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS projects (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL UNIQUE,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
        INSERT OR IGNORE INTO projects(name,created_at,updated_at)
          SELECT project,MIN(created_at),MAX(updated_at)
          FROM tasks GROUP BY project ORDER BY project;
        CREATE TABLE IF NOT EXISTS project_materials (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          project_id INTEGER NOT NULL,
          display_name TEXT NOT NULL,
          content_type TEXT NOT NULL DEFAULT '',
          byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
          bookmark_data BLOB NOT NULL CHECK(typeof(bookmark_data) = 'blob' AND length(bookmark_data) BETWEEN 1 AND 4194304),
          last_known_path TEXT NOT NULL,
          file_identity TEXT NOT NULL,
          position INTEGER NOT NULL CHECK(position >= 0),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
          UNIQUE(project_id, position),
          UNIQUE(project_id, file_identity)
        );
        """)
    }
    private func configureV5() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_stages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          project_id INTEGER NOT NULL,
          name TEXT NOT NULL,
          position INTEGER NOT NULL CHECK(position >= 0),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
          UNIQUE(project_id, position),
          UNIQUE(project_id, name)
        );
        CREATE TABLE IF NOT EXISTS task_planning (
          task_id INTEGER PRIMARY KEY,
          stage_id INTEGER,
          start_date TEXT NOT NULL DEFAULT '',
          manual_block_reason TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
          FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE SET NULL
        );
        CREATE TABLE IF NOT EXISTS task_dependencies (
          task_id INTEGER NOT NULL,
          predecessor_task_id INTEGER NOT NULL,
          created_at TEXT NOT NULL,
          PRIMARY KEY(task_id, predecessor_task_id),
          FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE,
          FOREIGN KEY(predecessor_task_id) REFERENCES tasks(id) ON DELETE CASCADE,
          CHECK(task_id <> predecessor_task_id)
        );
        """)
    }
    private func configureV6() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_stage_details (
          stage_id INTEGER PRIMARY KEY,
          goal TEXT NOT NULL DEFAULT '',
          definition_of_done TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE CASCADE
        );
        CREATE TABLE IF NOT EXISTS project_notes (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          project_id INTEGER NOT NULL,
          stage_id INTEGER,
          title TEXT NOT NULL,
          body TEXT NOT NULL,
          kind TEXT NOT NULL CHECK(kind IN ('general','requirement','decision','risk','meeting')),
          is_pinned INTEGER NOT NULL DEFAULT 0 CHECK(is_pinned IN (0,1)),
          position INTEGER NOT NULL CHECK(position >= 0),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE,
          FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE SET NULL,
          UNIQUE(project_id, position)
        );
        """)
    }
    private func configureV7() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_stage_controls (
          stage_id INTEGER PRIMARY KEY,
          state TEXT NOT NULL DEFAULT 'automatic' CHECK(state IN ('automatic','planned','active','paused','completed','skipped')),
          planned_start_date TEXT NOT NULL DEFAULT '',
          planned_end_date TEXT NOT NULL DEFAULT '',
          accent TEXT NOT NULL DEFAULT 'automatic' CHECK(accent IN ('automatic','blue','purple','teal','green','orange','indigo','red')),
          wip_limit INTEGER NOT NULL DEFAULT 0 CHECK(wip_limit BETWEEN 0 AND 99),
          owner TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(stage_id) REFERENCES project_stages(id) ON DELETE CASCADE
        );
        CREATE TABLE IF NOT EXISTS task_planning_details (
          task_id INTEGER PRIMARY KEY,
          kind TEXT NOT NULL DEFAULT 'task' CHECK(kind IN ('task','feature','bug','research','technical_debt','documentation','testing')),
          state TEXT NOT NULL DEFAULT 'automatic' CHECK(state IN ('automatic','backlog','ready','in_progress','review','testing','paused')),
          assignee TEXT NOT NULL DEFAULT '',
          story_points INTEGER NOT NULL DEFAULT 0 CHECK(story_points BETWEEN 0 AND 100),
          labels_json TEXT NOT NULL DEFAULT '[]',
          description TEXT NOT NULL DEFAULT '',
          schedule_mode TEXT NOT NULL DEFAULT 'automatic' CHECK(schedule_mode IN ('automatic','task','milestone')),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE
        );
        """)
    }
    private func configureV8() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_note_details (
          note_id INTEGER PRIMARY KEY,
          status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('draft','active','resolved','archived')),
          owner TEXT NOT NULL DEFAULT '',
          tags_json TEXT NOT NULL DEFAULT '[]',
          target_date TEXT NOT NULL DEFAULT '',
          risk_impact TEXT NOT NULL DEFAULT 'unspecified' CHECK(risk_impact IN ('unspecified','low','medium','high','critical')),
          risk_probability TEXT NOT NULL DEFAULT 'unspecified' CHECK(risk_probability IN ('unspecified','low','medium','high','critical')),
          mitigation TEXT NOT NULL DEFAULT '',
          decision_rationale TEXT NOT NULL DEFAULT '',
          decision_date TEXT NOT NULL DEFAULT '',
          occurred_date TEXT NOT NULL DEFAULT '',
          participants_json TEXT NOT NULL DEFAULT '[]',
          action_items_json TEXT NOT NULL DEFAULT '[]',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(note_id) REFERENCES project_notes(id) ON DELETE CASCADE
        );
        """)
    }
    private func configureV9() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_note_archive_states (
          note_id INTEGER PRIMARY KEY,
          previous_status TEXT NOT NULL CHECK(previous_status IN ('draft','active','resolved')),
          archived_at TEXT NOT NULL,
          FOREIGN KEY(note_id) REFERENCES project_notes(id) ON DELETE CASCADE
        );
        INSERT OR IGNORE INTO project_note_archive_states(note_id,previous_status,archived_at)
          SELECT notes.id,CASE WHEN notes.body='' THEN 'draft' ELSE 'active' END,notes.updated_at
          FROM project_notes notes
          JOIN project_note_details details ON details.note_id=notes.id
          WHERE details.status='archived';
        """)
    }
    private func configureV10() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_details (
          project_id INTEGER PRIMARY KEY,
          goal TEXT NOT NULL DEFAULT '',
          definition_of_done TEXT NOT NULL DEFAULT '',
          state TEXT NOT NULL DEFAULT 'active' CHECK(state IN ('planned','active','paused','completed')),
          planned_start_date TEXT NOT NULL DEFAULT '',
          planned_end_date TEXT NOT NULL DEFAULT '',
          accent TEXT NOT NULL DEFAULT 'automatic' CHECK(accent IN ('automatic','blue','purple','teal','green','orange','indigo','red')),
          owner TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE
        );
        """)
    }
    private func configureV11() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS project_archive_states (
          project_id INTEGER PRIMARY KEY,
          archived_at TEXT NOT NULL,
          FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE
        );
        """)
    }
    private func configureV12() throws {
        for table in [
            "team_workspaces","team_members","project_team_scopes",
            "project_memberships","project_team_assignments"
        ] {
            guard let body = plannerTableDDLBody[table] else {
                throw PlannerError.storage("Не найдено определение командной таблицы \(table).")
            }
            try exec("CREATE TABLE IF NOT EXISTS \(table) \(body)")
        }
        try exec("""
        CREATE UNIQUE INDEX IF NOT EXISTS idx_project_memberships_active_owner
        ON project_memberships(project_id)
        WHERE role='owner' AND archived_at IS NULL;
        CREATE UNIQUE INDEX IF NOT EXISTS idx_project_team_single_active
        ON project_team_assignments(target_kind,target_id,responsibility)
        WHERE archived_at IS NULL AND responsibility IN ('projectOwner','stageOwner','primaryAssignee','noteOwner');
        CREATE INDEX IF NOT EXISTS idx_team_members_workspace_active
        ON team_members(workspace_id,archived_at,display_name,id);
        CREATE INDEX IF NOT EXISTS idx_project_team_scopes_workspace
        ON project_team_scopes(workspace_id,project_id);
        CREATE INDEX IF NOT EXISTS idx_project_memberships_project_active
        ON project_memberships(project_id,archived_at,role,member_id);
        CREATE INDEX IF NOT EXISTS idx_project_memberships_member_active
        ON project_memberships(member_id,archived_at,project_id);
        CREATE INDEX IF NOT EXISTS idx_project_team_assignments_project_target
        ON project_team_assignments(project_id,archived_at,target_kind,target_id);
        CREATE INDEX IF NOT EXISTS idx_project_team_assignments_member_active
        ON project_team_assignments(member_id,archived_at,project_id);
        """)
        let workspaceID:String
        if let existing = try rows(
            "SELECT id FROM team_workspaces WHERE archived_at IS NULL ORDER BY created_at,id LIMIT 1"
        ).first?["id"] as? String {
            workspaceID = existing
        } else {
            let namespace = try rows(
                "SELECT value FROM app_metadata WHERE key='database_id' LIMIT 1"
            ).first?["value"] as? String ?? UUID().uuidString.lowercased()
            workspaceID = migratedTeamEntityID(
                "andreyplanner:\(namespace):workspace:primary"
            ).storageValue
            let now = PlannerClock.now()
            try run("""
            INSERT INTO team_workspaces(id,name,created_at,updated_at,version,archived_at)
            VALUES(?,?,?,?,1,NULL)
            """,[.text(workspaceID),.text("Моё пространство"),.text(now),.text(now)])
        }
        try run("""
        INSERT OR IGNORE INTO project_team_scopes(
          project_id,workspace_id,created_at,updated_at,version,archived_at
        )
        SELECT id,?,created_at,updated_at,1,NULL FROM projects
        """,[.text(workspaceID)])
    }
    private func configureV13() throws {
        guard let body = plannerTableDDLBody["project_audit_events"] else {
            throw PlannerError.storage("Не найдено определение таблицы аудита проекта.")
        }
        try exec("CREATE TABLE IF NOT EXISTS project_audit_events \(body)")
        try exec("""
        CREATE INDEX IF NOT EXISTS idx_project_audit_events_project_time
        ON project_audit_events(project_id,occurred_at,id);
        CREATE INDEX IF NOT EXISTS idx_project_audit_events_actor_time
        ON project_audit_events(actor_member_id,occurred_at,id);
        """)
    }
    private func configureV14() throws {
        guard let body = plannerTableDDLBody["activity_log"] else {
            throw PlannerError.storage("Не найдено определение единого журнала активности.")
        }
        try exec("CREATE TABLE IF NOT EXISTS activity_log \(body)")
        try exec("""
        CREATE INDEX IF NOT EXISTS idx_activity_log_project_time
        ON activity_log(project_id,occurred_at,id);
        CREATE INDEX IF NOT EXISTS idx_activity_log_actor_time
        ON activity_log(actor_member_id,occurred_at,id);
        CREATE INDEX IF NOT EXISTS idx_activity_log_entity_time
        ON activity_log(entity_kind,entity_id,occurred_at,id);
        CREATE INDEX IF NOT EXISTS idx_activity_log_correlation
        ON activity_log(correlation_id,id);
        """)
        let legacyExists = !(try rows(
            "SELECT 1 AS found FROM sqlite_master WHERE type='table' AND name='project_audit_events' LIMIT 1"
        )).isEmpty
        if legacyExists {
            let memberNames = Dictionary(uniqueKeysWithValues:try rows(
                "SELECT id,display_name FROM team_members"
            ).compactMap { row -> (String,String)? in
                guard let id = row["id"] as? String,
                      let name = row["display_name"] as? String else { return nil }
                return (id,name)
            })
            for row in try rows("SELECT * FROM project_audit_events ORDER BY occurred_at,id") {
                guard let id = row["id"] as? String,
                      let workspaceID = row["workspace_id"] as? String,
                      let rawActorKind = row["actor_kind"] as? String,
                      let actorKind = ProjectAuditActorKind(rawValue:rawActorKind),
                      let rawAuthorization = row["action"] as? String,
                      ProjectAuthorizationAction(rawValue:rawAuthorization) != nil,
                      let targetKind = row["target_kind"] as? String,
                      let occurredAt = row["occurred_at"] as? String,
                      let canonicalOccurredAt = PlannerClock.canonicalTimestamp(occurredAt),
                      let detailsJSON = row["details_json"] as? String,
                      let details = try JSONSerialization.jsonObject(
                        with:Data(detailsJSON.utf8)
                      ) as? [String:Any] else {
                    throw PlannerError.storage("Не удалось перенести прежний журнал активности.")
                }
                let entity = activityEntityKind(for:targetKind)
                let operation = details["operation"] as? String ?? "update"
                let activity = activityAction(for:operation,entity:entity,details:details)
                let actorMemberID = row["actor_member_id"] as? String
                let actorName:String
                switch actorKind {
                case .member:
                    guard let actorMemberID,let name = memberNames[actorMemberID] else {
                        throw PlannerError.storage("Не удалось восстановить автора события активности.")
                    }
                    actorName = name
                case .localAdministrator: actorName = "Локальный администратор"
                case .system: actorName = "Система"
                }
                let correlationID = (details["correlationID"] as? String).flatMap {
                    TeamEntityID(storageValue:$0)?.storageValue
                }
                try run("""
                INSERT INTO activity_log(
                  id,workspace_id,project_id,actor_member_id,actor_display_name,actor_kind,
                  authorization_action,entity_kind,entity_id,activity_action,source,
                  occurred_at,changed_fields_json,correlation_id
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,[
                    .text(id),.text(workspaceID),
                    (row["project_id"] as? Int64).map(SQLValue.int) ?? .null,
                    actorMemberID.map(SQLValue.text) ?? .null,.text(actorName),.text(rawActorKind),
                    .text(rawAuthorization),.text(entity.rawValue),
                    (row["target_id"] as? String).map(SQLValue.text) ?? .null,
                    .text(activity.rawValue),.text(ActivityLogSource.migration.rawValue),
                    .text(canonicalOccurredAt),.text(try canonicalActivityChanges(
                        safeActivityChanges(from:details)
                    )),correlationID.map(SQLValue.text) ?? .null
                ])
            }
            try exec("DROP TABLE project_audit_events")
        }
    }
    private func configureV15() throws {
        for table in ["project_comments","project_sprints","task_sprint_assignments"] {
            guard let body = plannerTableDDLBody[table] else {
                throw PlannerError.storage("Не найдено определение таблицы \(table).")
            }
            try exec("CREATE TABLE IF NOT EXISTS \(table) \(body)")
        }
        try exec("""
        CREATE INDEX IF NOT EXISTS idx_project_comments_project_time
        ON project_comments(project_id,created_at,id);
        CREATE INDEX IF NOT EXISTS idx_project_comments_task_time
        ON project_comments(task_id,created_at,id);
        """)
    }
    private func configureV16() throws {
        guard let body = plannerTableDDLBody["project_discussion_states"] else {
            throw PlannerError.storage("Не найдено определение состояний обсуждений.")
        }
        try exec("CREATE TABLE IF NOT EXISTS project_discussion_states \(body)")
    }
    private func migrateV15toV16() throws {
        guard let body = plannerTableDDLBody["project_comments"] else {
            throw PlannerError.storage("Не найдено новое определение комментариев.")
        }
        // Rebuild is required both for the self-reply relation and for changing
        // task deletion from CASCADE to SET NULL. The surrounding migration
        // transaction makes the old table and all bodies recoverable together.
        try exec("ALTER TABLE project_comments RENAME TO project_comments_v15")
        try exec("CREATE TABLE project_comments \(body)")
        try exec("""
        INSERT INTO project_comments(
          id,project_id,task_id,parent_comment_id,author_member_id,author_display_name,
          body,mentions_json,member_links_json,task_links_json,stage_links_json,
          material_links_json,created_at,updated_at,edited_at,deleted_at,version
        )
        SELECT id,project_id,task_id,NULL,author_member_id,author_display_name,
               body,'[]','[]','[]','[]','[]',created_at,updated_at,NULL,NULL,version
        FROM project_comments_v15 ORDER BY created_at,rowid
        """)
        try exec("DROP TABLE project_comments_v15")
        try exec("""
        CREATE INDEX idx_project_comments_project_time
        ON project_comments(project_id,created_at,id);
        CREATE INDEX idx_project_comments_task_time
        ON project_comments(task_id,created_at,id);
        """)
        try configureV16()
    }
    /// Converts the five legacy free-text responsibility fields into the v12
    /// team graph. The old text is deliberately left untouched: it remains a
    /// human-readable fallback until the user explicitly edits the matching
    /// typed assignment. The same idempotent pass also repairs early v12
    /// databases that predate the completion marker.
    fileprivate func migrateLegacyTeamResponsibilitiesToV12(
        identityNamespace proposedNamespace:String? = nil,projectID projectFilter:Int64? = nil
    ) throws {
        guard let workspaceText = try rows(
            "SELECT id FROM team_workspaces WHERE archived_at IS NULL ORDER BY created_at,id LIMIT 1"
        ).first?["id"] as? String,
              TeamEntityID(storageValue:workspaceText) != nil else {
            throw PlannerError.storage("Не удалось определить пространство для миграции ответственных.")
        }
        guard let databaseID = try rows(
            "SELECT value FROM app_metadata WHERE key='database_id' LIMIT 1"
        ).first?["value"] as? String,isValidDatabaseID(databaseID) else {
            throw PlannerError.storage("Не удалось определить идентификатор базы для миграции ответственных.")
        }
        let identityNamespace = proposedNamespace ?? databaseID

        struct LegacyResponsibility {
            let projectID:Int64
            let targetKind:TeamAssignmentTargetKind
            let targetID:Int64
            let responsibility:TeamResponsibilityKind
            let rawName:String
        }
        func identity(_ raw:String) -> (displayName:String,key:String)? {
            let displayName = raw.split(whereSeparator:{ $0.isWhitespace })
                .map(String.init).joined(separator:" ")
            guard !displayName.isEmpty,!displayName.contains("\0"),
                  displayName.unicodeScalars.count <= 120 else { return nil }
            let folded = displayName.precomposedStringWithCompatibilityMapping.folding(
                options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                locale:Locale(identifier:"ru_RU")
            )
            let key = folded.split(whereSeparator:{ $0.isWhitespace })
                .map(String.init).joined(separator:" ").lowercased()
            guard key.unicodeScalars.contains(where:{ CharacterSet.alphanumerics.contains($0) }) else {
                return nil
            }
            return (displayName,key)
        }

        var values:[LegacyResponsibility] = []
        for row in try rows("""
        SELECT projects.id AS project_id,projects.id AS target_id,details.owner AS raw_name
        FROM project_details details JOIN projects ON projects.id=details.project_id
        WHERE details.owner<>''\(projectFilter == nil ? "" : " AND projects.id=?")
        ORDER BY projects.id
        """,projectFilter.map { [.int($0)] } ?? []) {
            if let projectID = row["project_id"] as? Int64,
               let targetID = row["target_id"] as? Int64,
               let name = row["raw_name"] as? String {
                values.append(.init(projectID:projectID,targetKind:.project,targetID:targetID,
                                    responsibility:.projectOwner,rawName:name))
            }
        }
        for row in try rows("""
        SELECT stages.project_id,stages.id AS target_id,controls.owner AS raw_name
        FROM project_stage_controls controls
        JOIN project_stages stages ON stages.id=controls.stage_id
        WHERE controls.owner<>''\(projectFilter == nil ? "" : " AND stages.project_id=?")
        ORDER BY stages.project_id,stages.position,stages.id
        """,projectFilter.map { [.int($0)] } ?? []) {
            if let projectID = row["project_id"] as? Int64,
               let targetID = row["target_id"] as? Int64,
               let name = row["raw_name"] as? String {
                values.append(.init(projectID:projectID,targetKind:.stage,targetID:targetID,
                                    responsibility:.stageOwner,rawName:name))
            }
        }
        for row in try rows("""
        SELECT projects.id AS project_id,tasks.id AS target_id,details.assignee AS raw_name
        FROM task_planning_details details
        JOIN tasks ON tasks.id=details.task_id
        JOIN projects ON projects.name=tasks.project
        WHERE details.assignee<>''\(projectFilter == nil ? "" : " AND projects.id=?")
        ORDER BY projects.id,tasks.id
        """,projectFilter.map { [.int($0)] } ?? []) {
            if let projectID = row["project_id"] as? Int64,
               let targetID = row["target_id"] as? Int64,
               let name = row["raw_name"] as? String {
                values.append(.init(projectID:projectID,targetKind:.task,targetID:targetID,
                                    responsibility:.primaryAssignee,rawName:name))
            }
        }
        let noteRows = try rows("""
        SELECT notes.project_id,notes.id AS target_id,notes.kind,
               details.owner AS raw_name,details.participants_json
        FROM project_note_details details
        JOIN project_notes notes ON notes.id=details.note_id
        \(projectFilter == nil ? "" : "WHERE notes.project_id=?")
        ORDER BY notes.project_id,notes.position,notes.id
        """,projectFilter.map { [.int($0)] } ?? [])
        let decoder = JSONDecoder()
        for row in noteRows {
            guard let projectID = row["project_id"] as? Int64,
                  let targetID = row["target_id"] as? Int64 else { continue }
            if let name = row["raw_name"] as? String,!name.isEmpty {
                values.append(.init(projectID:projectID,targetKind:.note,targetID:targetID,
                                    responsibility:.noteOwner,rawName:name))
            }
            if row["kind"] as? String == ProjectNoteKind.meeting.rawValue,
               let json = row["participants_json"] as? String,
               let names = try? decoder.decode([String].self,from:Data(json.utf8)) {
                for name in names {
                    values.append(.init(projectID:projectID,targetKind:.note,targetID:targetID,
                                        responsibility:.meetingParticipant,rawName:name))
                }
            }
        }

        let stamp = PlannerClock.now()
        var memberByKey:[String:String] = [:]
        var membershipRoles:[String:ProjectMembershipRole] = [:]
        let typedHistory = Set(try rows("""
        SELECT target_kind,target_id,responsibility FROM project_team_assignments
        """).compactMap { row -> String? in
            guard let target = row["target_kind"] as? String,
                  let targetID = row["target_id"] as? Int64,
                  let responsibility = row["responsibility"] as? String else { return nil }
            return "\(target):\(targetID):\(responsibility)"
        })
        for value in values {
            let historyKey = "\(value.targetKind.rawValue):\(value.targetID):" +
                value.responsibility.rawValue
            guard !typedHistory.contains(historyKey) else { continue }
            guard let person = identity(value.rawName) else { continue }
            let memberID:String
            if let existing = memberByKey[person.key] {
                memberID = existing
            } else {
                memberID = migratedTeamEntityID(
                    "andreyplanner:\(identityNamespace):legacy-member:\(person.key)"
                ).storageValue
                try run("""
                INSERT INTO team_members(
                  id,workspace_id,display_name,job_title,email,phone,contact_note,accent,
                  avatar_data,created_at,updated_at,version,archived_at
                ) VALUES(?,?,?,'','','','','automatic',NULL,?,?,1,NULL)
                """,[
                    .text(memberID),.text(workspaceText),.text(person.displayName),
                    .text(stamp),.text(stamp)
                ])
                memberByKey[person.key] = memberID
            }

            let membershipKey = "\(value.projectID):\(memberID)"
            let desiredRole:ProjectMembershipRole = value.responsibility == .projectOwner
                ? .owner : (membershipRoles[membershipKey] ?? .member)
            if let existingRole = membershipRoles[membershipKey] {
                if existingRole != .owner,desiredRole == .owner {
                    try run("""
                    UPDATE project_memberships
                    SET role='owner',updated_at=?,version=version+1
                    WHERE project_id=? AND member_id=?
                    """,[.text(stamp),.int(value.projectID),.text(memberID)])
                    membershipRoles[membershipKey] = .owner
                }
            } else {
                try run("""
                INSERT INTO project_memberships(
                  id,workspace_id,project_id,member_id,role,
                  created_at,updated_at,version,archived_at
                ) VALUES(?,?,?,?,?,?,?,1,NULL)
                """,[
                    .text(migratedTeamEntityID(
                        "andreyplanner:\(identityNamespace):membership:\(value.projectID):\(memberID)"
                    ).storageValue),.text(workspaceText),.int(value.projectID),
                    .text(memberID),.text(desiredRole.rawValue),.text(stamp),.text(stamp)
                ])
                membershipRoles[membershipKey] = desiredRole
            }
            try run("""
            INSERT OR IGNORE INTO project_team_assignments(
              id,project_id,target_kind,target_id,member_id,responsibility,
              created_at,updated_at,version,archived_at
            ) VALUES(?,?,?,?,?,?,?,?,1,NULL)
            """,[
                .text(migratedTeamEntityID(
                    "andreyplanner:\(identityNamespace):assignment:\(value.projectID):" +
                    "\(value.targetKind.rawValue):\(value.targetID):" +
                    "\(value.responsibility.rawValue):\(memberID)"
                ).storageValue),.int(value.projectID),
                .text(value.targetKind.rawValue),.int(value.targetID),.text(memberID),
                .text(value.responsibility.rawValue),.text(stamp),.text(stamp)
            ])
        }
    }
    private func ensureLegacyTeamBackfillV12(force:Bool = false) throws {
        // A genuine v11 database cannot have completed the v12 backfill.  The
        // force path also makes recovery robust when a fixture or an interrupted
        // pre-release build happened to persist the marker before user_version.
        if !force {
            guard try !legacyTeamBackfillV12IsComplete() else { return }
        }
        try migrateLegacyTeamResponsibilitiesToV12()
        try run("""
        INSERT INTO app_metadata(key,value) VALUES(?, '1')
        ON CONFLICT(key) DO UPDATE SET value=excluded.value
        """,[.text(plannerLegacyTeamBackfillKey)])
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
                try validatePlannerSchema(version:version)
            case 2:
                try configureV2(repairDatabaseID:repairDatabaseID,
                                repairDraftIndex:repairDraftIndex)
                try configureV3()
                try exec("PRAGMA user_version=3")
                version = 3
            case 3:
                try configureV4()
                try exec("PRAGMA user_version=4")
                version = 4
            case 4:
                try configureV5()
                try exec("PRAGMA user_version=5")
                version = 5
            case 5:
                try configureV6()
                try exec("PRAGMA user_version=6")
                version = 6
            case 6:
                try configureV7()
                try exec("PRAGMA user_version=7")
                version = 7
            case 7:
                try configureV8()
                try exec("PRAGMA user_version=8")
                version = 8
            case 8:
                try configureV9()
                try exec("PRAGMA user_version=9")
                version = 9
            case 9:
                try configureV10()
                try exec("PRAGMA user_version=10")
                version = 10
            case 10:
                try configureV11()
                try exec("PRAGMA user_version=11")
                version = 11
            case 11:
                try configureV12()
                try ensureLegacyTeamBackfillV12(force:true)
                try exec("PRAGMA user_version=12")
                version = 12
            case 12:
                try configureV13()
                try exec("PRAGMA user_version=13")
                version = 13
            case 13:
                try configureV14()
                try exec("PRAGMA user_version=14")
                version = 14
            case 14:
                try configureV15()
                try exec("PRAGMA user_version=15")
                version = 15
            case 15:
                try migrateV15toV16()
                try exec("PRAGMA user_version=16")
                version = 16
            default:
                throw PlannerError.storage("Неизвестный путь миграции базы. Исходный файл не изменён.")
            }
        }
        if initialVersion == plannerSchemaVersion {
            try configureV2(repairDatabaseID:repairDatabaseID,
                            repairDraftIndex:repairDraftIndex)
            try configureV3()
            try configureV4()
            try configureV5()
            try configureV6()
            try configureV7()
            try configureV8()
            try configureV9()
            try configureV10()
            try configureV11()
            try configureV12()
            try ensureLegacyTeamBackfillV12()
            try configureV14()
            try configureV15()
            try configureV16()
        }
        try validatePlannerSchema(version:plannerSchemaVersion)
        try validateDraftMessageIndex()
        guard case .valid = try databaseIDState() else {
            throw PlannerError.storage("Не удалось создать корректный идентификатор базы. Исходный файл не изменён.")
        }
        try validateForeignKeys()
        try validateTaskHierarchyData(version:plannerSchemaVersion)
        try validateProjectMaterialData(version:plannerSchemaVersion)
        try validateProjectDetailsData(version:plannerSchemaVersion)
        try validateProjectArchiveData(version:plannerSchemaVersion)
        try validateProjectPlanningData(version:plannerSchemaVersion)
        try validateProjectKnowledgeData(version:plannerSchemaVersion)
        try validateDiscussionAndSprintData(version:plannerSchemaVersion)
        try validateTeamData(version:plannerSchemaVersion)
        try validateProjectAuditData(version:plannerSchemaVersion)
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
        _ = try SecureDestination.withExclusiveFile(at:url) { descriptor in
            try SecureDestination.copyContents(of:temporaryURL,to:descriptor)
        }
    }
    /// Replaces this connection's main database through SQLite's online backup
    /// transaction.  Callers must serialize every operation using this handle.
    func replaceContents(from source:SQLiteConnection) throws {
        guard source !== self else { throw PlannerError.invalid("Нельзя восстановить базу из неё самой.") }
        guard let backup = sqlite3_backup_init(handle,"main",source.handle,"main") else { throw failure() }
        var code:Int32 = SQLITE_OK
        let deadline = Date().addingTimeInterval(30)
        repeat {
            code = sqlite3_backup_step(backup,256)
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { Thread.sleep(forTimeInterval:0.05) }
        } while (code == SQLITE_OK || code == SQLITE_BUSY || code == SQLITE_LOCKED) && Date() < deadline
        let finish = sqlite3_backup_finish(backup)
        guard code == SQLITE_DONE && finish == SQLITE_OK else {
            throw PlannerError.storage("Не удалось атомарно восстановить базу SQLite.")
        }
        // The backup API commits its destination transaction before returning
        // SQLITE_DONE.  Sync the SQLite file while the validated handle remains
        // open so a reported success is durable.
        guard sqlite3_db_cacheflush(handle) == SQLITE_OK else {
            throw PlannerError.storage("Восстановленная база не была надёжно записана на диск.")
        }
    }
}

/// Synchronous local operations are serialized. No model/network operation holds this lock.
public final class PlannerStore: @unchecked Sendable {
    public let url: URL
    public private(set) var initialBackupURL: URL?
    private let db: SQLiteConnection
    private let fileIdentity:SQLiteFileIdentity
    private let lock = NSRecursiveLock()
    private var currentAuthorizationPrincipal:ProjectAuthorizationPrincipal = .localAdministrator
    private var duplicateImportSourceProjectID:Int64?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Deterministic concurrency checkpoint used only by @testable tests.
    var readCheckpointForTesting:(@Sendable (String) -> Void)?
    /// Deterministic failure checkpoint used only by @testable recovery tests.
    var recoveryCheckpointForTesting:(@Sendable (String) throws -> Void)?
    /// Deterministic failure checkpoint used only by @testable compound-editor
    /// tests. It fires after the subject row has changed, but before typed team
    /// links are written, while the same SQLite transaction is still open.
    var compoundEditorCheckpointForTesting:(@Sendable (String) throws -> Void)?
    /// Failure injection after active graph consolidation but before the
    /// duplicate card is archived. Used to prove merge atomicity.
    var teamMergeCheckpointForTesting:(@Sendable (String) throws -> Void)?
    /// Fires immediately before the append-only audit row is inserted. The
    /// subject mutation and this hook share the same SQLite transaction, so a
    /// thrown test error must roll both back.
    var auditCheckpointForTesting:(@Sendable (String) throws -> Void)?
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
        fileIdentity = try sqliteFileIdentity(at:url)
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
        let marker = parent.appendingPathComponent(".native-v16-initialized")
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
            try db.validateTaskHierarchyData(version:version)
            try db.validateProjectMaterialData(version:version)
            try db.validateProjectDetailsData(version:version)
            try db.validateProjectArchiveData(version:version)
            // A legacy build could persist a dependency between a parent and its
            // own child. All other planning corruption remains a hard failure;
            // these exact rows are collected for repair only after a backup.
            try db.validateProjectPlanningData(
                version:version,allowingHierarchyDependencyRepair:true
            )
            let hierarchyDependencies = try db.hierarchyDependencies(version:version)
            try db.validateProjectKnowledgeData(version:version)
            try db.validateDiscussionAndSprintData(version:version)
            try db.validateTeamData(version:version)
            try db.validateProjectAuditData(version:version)

            let databaseIDState = try db.databaseIDState()
            let databaseID:String?
            if case .valid(let value) = databaseIDState { databaseID = value }
            else { databaseID = nil }
            let repairDatabaseID = databaseID == nil
            let repairDraftIndex = !(try db.draftMessageIndexIsValid())
            let repairApplicationID = (try db.applicationID()) == 0
            let repairLegacyTeamBackfill: Bool
            if version == plannerSchemaVersion {
                repairLegacyTeamBackfill = !(try db.legacyTeamBackfillV12IsComplete())
            } else {
                repairLegacyTeamBackfill = false
            }
            let requiresDatabaseWrite = version < plannerSchemaVersion || repairDatabaseID ||
                repairDraftIndex || repairApplicationID || repairLegacyTeamBackfill ||
                !hierarchyDependencies.isEmpty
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
            // The snapshot above contains the untouched invalid rows. Repair only
            // the redundant hierarchy/dependency overlap in this same transaction;
            // tasks, hierarchy and unrelated dependencies remain intact.
            try db.repairHierarchyDependencies(hierarchyDependencies)
            if requiresDatabaseWrite {
                try db.migratePlannerSchema(from:version,repairDatabaseID:repairDatabaseID,
                                            repairDraftIndex:repairDraftIndex)
            } else {
                try db.validatePlannerSchema(version:version)
                try db.validateDraftMessageIndex()
                try db.validateForeignKeys()
                try db.validateTaskHierarchyData(version:version)
                try db.validateProjectMaterialData(version:version)
                try db.validateProjectDetailsData(version:version)
                try db.validateProjectArchiveData(version:version)
                try db.validateProjectPlanningData(version:version)
                try db.validateProjectKnowledgeData(version:version)
                try db.validateDiscussionAndSprintData(version:version)
                try db.validateTeamData(version:version)
                try db.validateProjectAuditData(version:version)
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
        for legacyName in [
            ".native-v15-initialized",".native-v14-initialized",".native-v13-initialized"
        ] {
            let legacyMarker = parent.appendingPathComponent(legacyName)
            if SecureDestination.isOwnedRegularFile(at:legacyMarker) {
                try? fm.removeItem(at:legacyMarker)
            }
        }
        initialBackupURL = createdBackup
    }
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }
    public func setAuthorizationPrincipal(_ principal:ProjectAuthorizationPrincipal) {
        locked { currentAuthorizationPrincipal = principal }
    }
    public func authorizationPrincipal() -> ProjectAuthorizationPrincipal {
        locked { currentAuthorizationPrincipal }
    }
    /// Executes a queued operation with the actor captured when that operation
    /// was enqueued. The recursive lock covers the complete domain mutation,
    /// preventing a later profile switch from changing its effective actor.
    public func withAuthorizationPrincipal<Result>(
        _ principal:ProjectAuthorizationPrincipal,
        operation:() throws -> Result
    ) rethrows -> Result {
        try locked {
            let previous = currentAuthorizationPrincipal
            currentAuthorizationPrincipal = principal
            defer { currentAuthorizationPrincipal = previous }
            return try operation()
        }
    }
    public func databaseIdentifier() throws -> String {
        try locked {
            guard case .valid(let value) = try db.databaseIDState() else {
                throw PlannerError.storage("В базе отсутствует корректный идентификатор.")
            }
            return value
        }
    }
    private func deniedDecision(
        action:ProjectAuthorizationAction,projectID:Int64?,role:ProjectMembershipRole? = nil,
        code:ProjectAuthorizationReasonCode,reason:String
    ) -> ProjectAuthorizationDecision {
        ProjectAuthorizationDecision(
            action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
            role:role,isAllowed:false,reasonCode:code,reason:reason
        )
    }
    private func authorizationDecisionUnlocked(
        for action:ProjectAuthorizationAction,projectID:Int64?
    ) throws -> ProjectAuthorizationDecision {
        if [.createProject,.manageWorkspaceMembers,.manageWorkspaceData].contains(action) {
            guard currentAuthorizationPrincipal == .localAdministrator else {
                return deniedDecision(
                    action:action,projectID:projectID,code:.administratorRequired,
                    reason:"Это действие доступно только локальному администратору рабочего пространства."
                )
            }
            return ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
                isAllowed:true
            )
        }
        guard let projectID else {
            return deniedDecision(
                action:action,projectID:nil,code:.projectNotFound,
                reason:"Для проверки прав не указан проект."
            )
        }
        guard let projectRow = try projectRow(id:projectID) else {
            return deniedDecision(
                action:action,projectID:projectID,code:.projectNotFound,
                reason:"Проект не найден."
            )
        }
        let project = try decodedProject(projectRow)
        if project.isArchived,
           ![.viewProject,.duplicateProject,.manageProjectLifecycle].contains(action) {
            return deniedDecision(
                action:action,projectID:projectID,code:.projectArchived,
                reason:"Проект в архиве доступен только для чтения. Сначала восстанови проект."
            )
        }
        if currentAuthorizationPrincipal == .localAdministrator {
            return ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
                isAllowed:true
            )
        }
        guard case .member(let actorID) = currentAuthorizationPrincipal else {
            return deniedDecision(
                action:action,projectID:projectID,code:.actorNotFound,
                reason:"Не удалось определить участника, выполняющего действие."
            )
        }
        guard let actorRow = try teamMemberRow(actorID) else {
            return deniedDecision(
                action:action,projectID:projectID,code:.actorNotFound,
                reason:"Текущий участник не найден в рабочем пространстве."
            )
        }
        let actor = try decodedTeamMember(actorRow)
        guard actor.isActive else {
            return deniedDecision(
                action:action,projectID:projectID,code:.actorInactive,
                reason:"Текущий участник деактивирован."
            )
        }
        guard let membershipRow = try membershipRow(projectID:projectID,memberID:actorID) else {
            return deniedDecision(
                action:action,projectID:projectID,code:.membershipMissing,
                reason:"Текущий участник не входит в команду проекта."
            )
        }
        let membership = try decodedProjectMembership(membershipRow)
        guard !membership.metadata.isArchived else {
            return deniedDecision(
                action:action,projectID:projectID,role:membership.role,
                code:.membershipInactive,reason:"Участие текущего пользователя в проекте деактивировано."
            )
        }
        guard membership.workspaceID == actor.workspaceID else {
            throw PlannerError.storage("Участник и его роль относятся к разным рабочим пространствам.")
        }
        let allowed:Bool
        switch membership.role {
        case .owner:
            allowed = true
        case .manager:
            allowed = [
                .viewProject,.editProjectSettings,.manageProjectTeam,.manageProjectStages,
                .manageTaskAssignments,.editProjectContent,.editProjectTasks,
                .editTaskPlanning,.duplicateProject
            ].contains(action)
        case .member:
            allowed = [
                .viewProject,.editProjectContent,.editProjectTasks,.editTaskPlanning
            ].contains(action)
        case .viewer:
            allowed = action == .viewProject
        }
        if allowed {
            return ProjectAuthorizationDecision(
                action:action,principal:currentAuthorizationPrincipal,projectID:projectID,
                role:membership.role,isAllowed:true
            )
        }
        return deniedDecision(
            action:action,projectID:projectID,role:membership.role,
            code:.insufficientRole,
            reason:"Роль «\(membership.role.displayName)» не разрешает это действие."
        )
    }
    public func authorizationDecision(
        for action:ProjectAuthorizationAction,projectID:Int64? = nil
    ) throws -> ProjectAuthorizationDecision {
        try locked { try authorizationDecisionUnlocked(for:action,projectID:projectID) }
    }
    private func requireAuthorizationUnlocked(
        _ action:ProjectAuthorizationAction,projectID:Int64? = nil
    ) throws {
        let decision = try authorizationDecisionUnlocked(for:action,projectID:projectID)
        guard decision.isAllowed else { throw PlannerError.authorizationDenied(decision) }
    }
    private func readableProjectIDsUnlocked() throws -> Set<Int64> {
        switch currentAuthorizationPrincipal {
        case .localAdministrator:
            return Set(try db.rows("SELECT id FROM projects").compactMap { $0["id"] as? Int64 })
        case .member(let memberID):
            guard let memberRow = try teamMemberRow(memberID),
                  (try decodedTeamMember(memberRow)).isActive else { return [] }
            return Set(try db.rows("""
            SELECT memberships.project_id
            FROM project_memberships memberships
            JOIN project_team_scopes scopes ON scopes.project_id=memberships.project_id
            WHERE memberships.member_id=? AND memberships.archived_at IS NULL
              AND scopes.archived_at IS NULL
            """,[.text(memberID.storageValue)]).compactMap { $0["project_id"] as? Int64 })
        }
    }
    private func recoveryCount(_ table:String) throws -> Int {
        let allowed:Set<String> = [
            "projects","tasks","project_notes","project_materials","messages"
        ]
        precondition(allowed.contains(table))
        guard let count = try db.rows("SELECT COUNT(*) AS count FROM \(table)").first?["count"] as? Int64,
              count >= 0,count <= Int64(Int.max) else {
            throw PlannerError.storage("Не удалось подсчитать данные восстанавливаемой базы.")
        }
        return Int(count)
    }
    private func validateRecoveryCandidateUnlocked() throws -> DatabaseSummary {
        let integrity = try db.rows("PRAGMA integrity_check")
        guard integrity.count == 1,integrity.first?["integrity_check"] as? String == "ok" else {
            throw PlannerError.storage("SQLite обнаружила повреждение восстанавливаемой базы.")
        }
        let version = (try db.rows("PRAGMA user_version").first?["user_version"] as? Int64) ?? -1
        guard version == plannerSchemaVersion else {
            throw PlannerError.storage("Восстанавливаемая база не приведена к текущей версии схемы.")
        }
        try db.validatePlannerSchema(version:version)
        try db.validateDraftMessageIndex()
        guard case .valid(let databaseID) = try db.databaseIDState() else {
            throw PlannerError.storage("В восстанавливаемой базе отсутствует корректный идентификатор.")
        }
        try db.validateForeignKeys()
        try db.validateTaskHierarchyData(version:version)
        try db.validateProjectMaterialData(version:version)
        try db.validateProjectDetailsData(version:version)
        try db.validateProjectArchiveData(version:version)
        try db.validateProjectPlanningData(version:version)
        try db.validateProjectKnowledgeData(version:version)
        try db.validateDiscussionAndSprintData(version:version)
        try db.validateTeamData(version:version)
        try db.validateProjectAuditData(version:version)

        let taskIDs = Set(try db.rows("SELECT * FROM tasks ORDER BY id").map { row -> Int64 in
            guard let id = row["id"] as? Int64,id > 0,
                  let title = row["title"] as? String,let project = row["project"] as? String,
                  let result = row["result"] as? String,let minutes = row["minutes"] as? Int64,
                  let priority = row["priority"] as? Int64,let due = row["due_date"] as? String,
                  let status = row["status"] as? String,["todo","done","archived"].contains(status),
                  let created = row["created_at"] as? String,let updated = row["updated_at"] as? String,
                  PlannerClock.timestampDate(created) != nil,PlannerClock.timestampDate(updated) != nil,
                  minutes >= Int64(Int.min),minutes <= Int64(Int.max),
                  priority >= Int64(Int.min),priority <= Int64(Int.max) else {
                throw PlannerError.storage("В восстанавливаемой базе повреждена задача.")
            }
            let raw = TaskInput(title:title,project:project,result:result,minutes:Int(minutes),
                                priority:Int(priority),due_date:due)
            guard (try? raw.validated()) == raw else {
                throw PlannerError.storage("В восстанавливаемой базе задача не является канонической.")
            }
            if row["completed_at"] is NSNull {
                guard status != "done" else {
                    throw PlannerError.storage("У завершённой задачи отсутствует время завершения.")
                }
            } else {
                guard let completed = row["completed_at"] as? String,
                      PlannerClock.timestampDate(completed) != nil,status == "done" else {
                    throw PlannerError.storage("В задаче повреждено время завершения.")
                }
            }
            return id
        })

        var messageRoles:[Int64:String] = [:]
        for row in try db.rows("SELECT * FROM messages ORDER BY id") {
            guard let id = row["id"] as? Int64,id > 0,let role = row["role"] as? String,
                  ["user","assistant","notice"].contains(role),let content = row["content"] as? String,
                  let created = row["created_at"] as? String,PlannerClock.timestampDate(created) != nil else {
                throw PlannerError.storage("В восстанавливаемой базе повреждено сообщение.")
            }
            let limit = role == "user" ? 4_000 : 8_000
            guard (try? Validation.text(content,name:"Сообщение",limit:limit,required:true)) == content else {
                throw PlannerError.storage("Сообщение в восстанавливаемой базе не является каноническим.")
            }
            messageRoles[id] = role
        }
        var draftCounts:[Int64:Int] = [:]
        for row in try db.rows("SELECT * FROM drafts ORDER BY message_id,id") {
            guard let messageID = row["message_id"] as? Int64,messageRoles[messageID] == "assistant",
                  let text = row["task_json"] as? String,
                  let status = row["status"] as? String,["pending","saved","discarded"].contains(status),
                  let data = text.data(using:.utf8),
                  let task = try? decoder.decode(TaskInput.self,from:data),
                  (try? task.validated()) == task else {
                throw PlannerError.storage("В восстанавливаемой базе повреждён черновик задачи.")
            }
            if let taskID = row["task_id"] as? Int64 {
                guard status == "saved",taskIDs.contains(taskID) else {
                    throw PlannerError.storage("Черновик ссылается на отсутствующую задачу.")
                }
            } else if !(row["task_id"] is NSNull) {
                throw PlannerError.storage("В черновике повреждён идентификатор задачи.")
            }
            draftCounts[messageID,default:0] += 1
            guard draftCounts[messageID,default:0] <= 8 else {
                throw PlannerError.storage("Одно сообщение содержит слишком много черновиков.")
            }
        }

        for row in try db.rows("SELECT day,plan_json FROM plans ORDER BY day") {
            guard let day = row["day"] as? String,(try? Validation.day(day)) == day,
                  let raw = row["plan_json"] as? String,
                  let plan = try? decoder.decode(DayPlan.self,from:Data(raw.utf8)),plan.day == day else {
                throw PlannerError.storage("В восстанавливаемой базе повреждён план дня.")
            }
            let start = try Validation.clock(plan.start),end = try Validation.clock(plan.end)
            guard start < end,(15...120).contains(plan.focus),(0...60).contains(plan.pause),
                  (try? Validation.text(plan.project,name:"Проект",limit:60)) == plan.project,
                  (try? Scheduler.busy(plan.busy,start:start,end:end)) != nil,
                  plan.blocks.allSatisfy({ block in
                      guard let a = try? Validation.clock(block.start),let b = try? Validation.clock(block.end),
                            a < b,block.minutes == b-a,["work","busy","break"].contains(block.kind) else { return false }
                      return block.task_id.map(taskIDs.contains) ?? true
                  }),plan.remaining.allSatisfy({ taskIDs.contains($0.task_id) && $0.minutes >= 0 }),
                  plan.work_minutes >= 0,plan.remaining_minutes >= 0 else {
                throw PlannerError.storage("План дня содержит некорректные интервалы.")
            }
        }
        for row in try db.rows("SELECT task_id,kind,details,created_at FROM events ORDER BY id") {
            // Events intentionally survive task deletion and therefore do not
            // have a foreign key to tasks.
            guard (row["task_id"] is NSNull || ((row["task_id"] as? Int64) ?? 0) > 0),
                  let kind = row["kind"] as? String,
                  (try? Validation.text(kind,name:"Тип события",limit:80,required:true)) == kind,
                  let details = row["details"] as? String,details.unicodeScalars.count <= 65_536,
                  !details.contains("\0"),let created = row["created_at"] as? String,
                  PlannerClock.timestampDate(created) != nil else {
                throw PlannerError.storage("В восстанавливаемой базе повреждено событие задачи.")
            }
        }

        return DatabaseSummary(
            sqliteVersion:Int(version),databaseID:databaseID,
            projects:try recoveryCount("projects"),tasks:try recoveryCount("tasks"),
            notes:try recoveryCount("project_notes"),materials:try recoveryCount("project_materials"),
            messages:try recoveryCount("messages")
        )
    }
    private func validateRecoveryCandidate() throws -> DatabaseSummary {
        try locked { try db.readTransaction { try validateRecoveryCandidateUnlocked() } }
    }
    private func decode<T:Decodable>(_ type: T.Type, row: [String:Any]) throws -> T {
        try decoder.decode(type,from:JSONSerialization.data(withJSONObject:row))
    }
    private func json<T:Encodable>(_ value:T) throws -> String { String(decoding:try encoder.encode(value),as:UTF8.self) }
    private func validID(_ id:Int64) throws {
        guard id > 0 else { throw PlannerError.invalid("Неверный идентификатор.") }
    }
    private func decodedTeamID(_ value:Any?,field:String) throws -> TeamEntityID {
        guard let raw = value as? String,let id = TeamEntityID(storageValue:raw),
              id.storageValue == raw else {
            throw PlannerError.storage("Поле \(field) содержит повреждённый UUID.")
        }
        return id
    }
    private func decodedTeamMetadata(_ row:[String:Any],context:String) throws -> VersionedRecordMetadata {
        guard let created = row["created_at"] as? String,
              let updated = row["updated_at"] as? String,
              let version = row["version"] as? Int64,
              row["archived_at"] is NSNull || row["archived_at"] is String else {
            throw PlannerError.storage("Повреждены метаданные \(context).")
        }
        do {
            return try VersionedRecordMetadata(
                createdAt:created,updatedAt:updated,version:version,
                archivedAt:row["archived_at"] as? String
            ).validated()
        } catch {
            throw PlannerError.storage("Повреждены метаданные \(context): \(error.localizedDescription)")
        }
    }
    private func decodedTeamWorkspace(_ row:[String:Any]) throws -> TeamWorkspace {
        guard let name = row["name"] as? String else {
            throw PlannerError.storage("Повреждена запись рабочего пространства.")
        }
        do {
            return try TeamWorkspace(
                id:decodedTeamID(row["id"],field:"team_workspaces.id"),name:name,
                metadata:decodedTeamMetadata(row,context:"рабочего пространства")
            ).validated()
        } catch let error as PlannerError { throw error }
        catch { throw PlannerError.storage("Повреждена запись рабочего пространства.") }
    }
    private func decodedTeamMember(_ row:[String:Any]) throws -> TeamMember {
        guard let name = row["display_name"] as? String,
              let title = row["job_title"] as? String,
              let email = row["email"] as? String,
              let phone = row["phone"] as? String,
              let contact = row["contact_note"] as? String,
              let accentRaw = row["accent"] as? String,
              let accent = ProjectAccent(rawValue:accentRaw),
              row["avatar_data"] is NSNull || row["avatar_data"] is Data else {
            throw PlannerError.storage("Повреждена запись участника.")
        }
        do {
            return try TeamMember(
                id:decodedTeamID(row["id"],field:"team_members.id"),
                workspaceID:decodedTeamID(row["workspace_id"],field:"team_members.workspace_id"),
                displayName:name,jobTitle:title,email:email,phone:phone,contactNote:contact,
                accent:accent,avatarData:row["avatar_data"] as? Data,
                metadata:decodedTeamMetadata(row,context:"участника")
            ).validated()
        } catch let error as PlannerError { throw error }
        catch { throw PlannerError.storage("Повреждена запись участника.") }
    }
    private func decodedProjectTeamScope(_ row:[String:Any]) throws -> ProjectTeamScope {
        guard let projectID = row["project_id"] as? Int64 else {
            throw PlannerError.storage("Повреждена командная область проекта.")
        }
        do {
            return try ProjectTeamScope(
                projectID:projectID,
                workspaceID:decodedTeamID(row["workspace_id"],field:"project_team_scopes.workspace_id"),
                metadata:decodedTeamMetadata(row,context:"командной области проекта")
            ).validated()
        } catch let error as PlannerError { throw error }
        catch { throw PlannerError.storage("Повреждена командная область проекта.") }
    }
    private func decodedProjectMembership(_ row:[String:Any]) throws -> ProjectMembership {
        guard let projectID = row["project_id"] as? Int64,
              let roleRaw = row["role"] as? String,
              let role = ProjectMembershipRole(rawValue:roleRaw) else {
            throw PlannerError.storage("Повреждена запись участия в проекте.")
        }
        do {
            return try ProjectMembership(
                id:decodedTeamID(row["id"],field:"project_memberships.id"),
                workspaceID:decodedTeamID(row["workspace_id"],field:"project_memberships.workspace_id"),
                projectID:projectID,
                memberID:decodedTeamID(row["member_id"],field:"project_memberships.member_id"),
                role:role,metadata:decodedTeamMetadata(row,context:"участия в проекте")
            ).validated()
        } catch let error as PlannerError { throw error }
        catch { throw PlannerError.storage("Повреждена запись участия в проекте.") }
    }
    private func decodedProjectTeamAssignment(_ row:[String:Any]) throws -> ProjectTeamAssignment {
        guard let projectID = row["project_id"] as? Int64,
              let targetRaw = row["target_kind"] as? String,
              let target = TeamAssignmentTargetKind(rawValue:targetRaw),
              let targetID = row["target_id"] as? Int64,
              let responsibilityRaw = row["responsibility"] as? String,
              let responsibility = TeamResponsibilityKind(rawValue:responsibilityRaw) else {
            throw PlannerError.storage("Повреждена запись командного назначения.")
        }
        do {
            return try ProjectTeamAssignment(
                id:decodedTeamID(row["id"],field:"project_team_assignments.id"),
                projectID:projectID,targetKind:target,targetID:targetID,
                memberID:decodedTeamID(row["member_id"],field:"project_team_assignments.member_id"),
                responsibility:responsibility,
                metadata:decodedTeamMetadata(row,context:"командного назначения")
            ).validated()
        } catch let error as PlannerError { throw error }
        catch { throw PlannerError.storage("Повреждена запись командного назначения.") }
    }
    private func decodedProjectAuditEvent(_ row:[String:Any]) throws -> ProjectAuditEvent {
        guard let rawActorKind = row["actor_kind"] as? String,
              let actorKind = ProjectAuditActorKind(rawValue:rawActorKind),
              let rawAction = row["action"] as? String,
              let action = ProjectAuthorizationAction(rawValue:rawAction),
              let targetKind = row["target_kind"] as? String,
              let occurredAt = row["occurred_at"] as? String,
              let detailsJSON = row["details_json"] as? String,
              row["project_id"] is NSNull || row["project_id"] is Int64,
              row["actor_member_id"] is NSNull || row["actor_member_id"] is String,
              row["target_id"] is NSNull || row["target_id"] is String else {
            throw PlannerError.storage("Повреждена запись журнала действий проекта.")
        }
        return ProjectAuditEvent(
            id:try decodedTeamID(row["id"],field:"project_audit_events.id"),
            workspaceID:try decodedTeamID(
                row["workspace_id"],field:"project_audit_events.workspace_id"
            ),projectID:row["project_id"] as? Int64,
            actorMemberID:try (row["actor_member_id"] as? String).map {
                guard let value = TeamEntityID(storageValue:$0),value.storageValue == $0 else {
                    throw PlannerError.storage("Повреждён участник в журнале действий проекта.")
                }
                return value
            },actorKind:actorKind,action:action,targetKind:targetKind,
            targetID:row["target_id"] as? String,occurredAt:occurredAt,
            detailsJSON:detailsJSON
        )
    }
    private func canonicalAuditDetails(_ details:[String:Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(details) else {
            throw PlannerError.invalid("Детали действия должны быть JSON-объектом.")
        }
        let data = try JSONSerialization.data(
            withJSONObject:details,options:[.sortedKeys,.withoutEscapingSlashes]
        )
        guard data.count <= 16_384 else {
            throw PlannerError.invalid("Детали действия слишком велики.")
        }
        return String(decoding:data,as:UTF8.self)
    }
    private func projectActivityChanges(
        before:ProjectInput,after:ProjectInput
    ) -> [String:ActivityFieldChange] {
        activityChangedFields([
            ("nameChanged",before.name != after.name),
            ("goalChanged",before.goal != after.goal),
            ("definitionOfDoneChanged",before.definition_of_done != after.definition_of_done),
            ("stateChanged",before.state != after.state),
            ("plannedStartDateChanged",before.planned_start_date != after.planned_start_date),
            ("plannedEndDateChanged",before.planned_end_date != after.planned_end_date),
            ("accentChanged",before.accent != after.accent),
            ("ownerChanged",before.owner != after.owner)
        ])
    }
    private func stageActivityChanges(
        before:ProjectStage,after:ProjectStage
    ) -> [String:ActivityFieldChange] {
        activityChangedFields([
            ("nameChanged",before.name != after.name),
            ("goalChanged",before.goal != after.goal),
            ("definitionOfDoneChanged",before.definition_of_done != after.definition_of_done),
            ("stateChanged",before.state != after.state),
            ("plannedStartDateChanged",before.planned_start_date != after.planned_start_date),
            ("plannedEndDateChanged",before.planned_end_date != after.planned_end_date),
            ("accentChanged",before.accent != after.accent),
            ("wipLimitChanged",before.wip_limit != after.wip_limit),
            ("ownerChanged",before.owner != after.owner),
            ("positionChanged",before.position != after.position)
        ])
    }
    private func noteActivityChanges(
        before:ProjectNote,after:ProjectNote
    ) -> [String:ActivityFieldChange] {
        activityChangedFields([
            ("titleChanged",before.title != after.title),
            ("bodyChanged",before.body != after.body),
            ("kindChanged",before.kind != after.kind),
            ("stageChanged",before.stage_id != after.stage_id),
            ("pinnedChanged",before.is_pinned != after.is_pinned),
            ("statusChanged",before.status != after.status),
            ("ownerChanged",before.owner != after.owner),
            ("tagsChanged",before.tags != after.tags),
            ("targetDateChanged",before.target_date != after.target_date),
            ("riskImpactChanged",before.risk_impact != after.risk_impact),
            ("riskProbabilityChanged",before.risk_probability != after.risk_probability),
            ("mitigationChanged",before.mitigation != after.mitigation),
            ("decisionRationaleChanged",before.decision_rationale != after.decision_rationale),
            ("decisionDateChanged",before.decision_date != after.decision_date),
            ("occurredDateChanged",before.occurred_date != after.occurred_date),
            ("participantsChanged",before.participants != after.participants),
            ("actionItemsChanged",before.action_items != after.action_items),
            ("positionChanged",before.position != after.position)
        ])
    }
    private func materialActivityChanges(
        before:ProjectMaterialInput,after:ProjectMaterialInput
    ) -> [String:ActivityFieldChange] {
        activityChangedFields([
            ("displayNameChanged",before.display_name != after.display_name),
            ("contentTypeChanged",before.content_type != after.content_type),
            ("byteSizeChanged",before.byte_size != after.byte_size),
            ("accessReferenceChanged",before.bookmark_data != after.bookmark_data),
            ("lastKnownLocationChanged",before.last_known_path != after.last_known_path),
            ("fileIdentityChanged",before.file_identity != after.file_identity)
        ])
    }
    private func planningActivityChanges(
        before:TaskPlanning,after:TaskPlanning,
        beforeTask:PlannerTask? = nil,afterTask:PlannerTask? = nil
    ) -> (changes:[String:ActivityFieldChange],action:ActivityLogAction) {
        var changes:[String:ActivityFieldChange] = [:]
        func add(_ key:String,_ old:String?,_ new:String?) {
            guard old != new else { return }
            changes[key] = ActivityFieldChange(oldValue:old,newValue:new)
        }
        add("stageID",before.stage_id.map(String.init),after.stage_id.map(String.init))
        add("startDate",before.start_date,after.start_date)
        add("dueDate",before.due_date,after.due_date)
        add("isBlocked",String(!before.manual_block_reason.isEmpty),
            String(!after.manual_block_reason.isEmpty))
        add("assignee",before.assignee,after.assignee)
        add("workItemKind",before.kind.rawValue,after.kind.rawValue)
        add("workflowState",before.state.rawValue,after.state.rawValue)
        add("storyPoints",String(before.story_points),String(after.story_points))
        add("scheduleMode",before.schedule_mode.rawValue,after.schedule_mode.rawValue)
        if before.labels != after.labels {
            changes["labelsChanged"] = ActivityFieldChange(oldValue:"false",newValue:"true")
        }
        if before.description != after.description {
            changes["descriptionChanged"] = ActivityFieldChange(oldValue:"false",newValue:"true")
        }
        add("predecessorIDs",before.predecessor_ids.map(String.init).joined(separator:","),
            after.predecessor_ids.map(String.init).joined(separator:","))
        if let beforeTask,let afterTask {
            if beforeTask.title != afterTask.title {
                changes["titleChanged"] = activityChangedMarker
            }
            if beforeTask.result != afterTask.result {
                changes["resultChanged"] = activityChangedMarker
            }
            add("priority",String(beforeTask.priority),String(afterTask.priority))
            add("remainingMinutes",String(beforeTask.minutes),String(afterTask.minutes))
            add("status",beforeTask.status,afterTask.status)
        }
        let action:ActivityLogAction
        if changes["assignee"] != nil { action = .assigneeChanged }
        else if changes["dueDate"] != nil || changes["startDate"] != nil { action = .deadlineChanged }
        else if changes["priority"] != nil { action = .priorityChanged }
        else if changes["stageID"] != nil { action = .stageChanged }
        else if changes["isBlocked"] != nil {
            action = after.manual_block_reason.isEmpty ? .unblocked : .blocked
        } else if changes["status"] != nil {
            if afterTask?.status == "archived" { action = .archived }
            else if beforeTask?.status == "archived",afterTask?.status != "archived" {
                action = .restored
            } else { action = .statusChanged }
        }
        else { action = .updated }
        return (changes,action)
    }
    private func recordDependencyActivityChangesUnlocked(
        taskID:Int64,projectID:Int64,before:[Int64],after:[Int64],
        correlationID:String,occurredAt:String
    ) throws {
        let oldSet = Set(before),newSet = Set(after)
        for predecessorID in newSet.subtracting(oldSet).sorted() {
            try recordProjectAuditUnlocked(
                action:.editTaskPlanning,projectID:projectID,targetKind:"taskDependency",
                targetID:"\(taskID):\(predecessorID)",details:[
                    "operation":"add","correlationID":correlationID
                ],occurredAt:occurredAt,activityAction:.dependencyAdded,
                changedFields:[
                    "predecessorID":ActivityFieldChange(
                        oldValue:nil,newValue:String(predecessorID)
                    )
                ]
            )
        }
        for predecessorID in oldSet.subtracting(newSet).sorted() {
            try recordProjectAuditUnlocked(
                action:.editTaskPlanning,projectID:projectID,targetKind:"taskDependency",
                targetID:"\(taskID):\(predecessorID)",details:[
                    "operation":"remove","correlationID":correlationID
                ],occurredAt:occurredAt,activityAction:.dependencyRemoved,
                changedFields:[
                    "predecessorID":ActivityFieldChange(
                        oldValue:String(predecessorID),newValue:nil
                    )
                ]
            )
        }
    }
    private func recordProjectAuditUnlocked(
        action:ProjectAuthorizationAction,projectID:Int64?,targetKind:String,targetID:String? = nil,
        details:[String:Any] = [:],occurredAt:String = PlannerClock.now(),
        workspaceID explicitWorkspaceID:TeamEntityID? = nil,
        activitySource explicitSource:ActivityLogSource? = nil,
        activityAction explicitActivityAction:ActivityLogAction? = nil,
        changedFields explicitChanges:[String:ActivityFieldChange]? = nil
    ) throws {
        let isWorkspaceAction = [
            ProjectAuthorizationAction.manageWorkspaceMembers,.manageWorkspaceData
        ].contains(action)
        guard isWorkspaceAction ? projectID == nil : projectID != nil else {
            throw PlannerError.storage("Действие аудита имеет несовместимую область проекта.")
        }
        let targetKind = try Validation.text(
            targetKind,name:"Тип объекта аудита",limit:80,required:true
        )
        let targetID = try targetID.map {
            try Validation.text($0,name:"Объект аудита",limit:120,required:true)
        }
        guard let occurredAt = PlannerClock.canonicalTimestamp(occurredAt) else {
            throw PlannerError.invalid("Некорректное время действия.")
        }
        let workspaceID:TeamEntityID
        if let projectID {
            guard let row = try db.rows(
                "SELECT workspace_id FROM project_team_scopes WHERE project_id=? LIMIT 1",
                [.int(projectID)]
            ).first else { throw PlannerError.storage("Для проекта не найдена командная область.") }
            let projectWorkspaceID = try decodedTeamID(
                row["workspace_id"],field:"project_team_scopes.workspace_id"
            )
            if let explicitWorkspaceID,explicitWorkspaceID != projectWorkspaceID {
                throw PlannerError.storage("Проект и событие активности относятся к разным рабочим пространствам.")
            }
            workspaceID = projectWorkspaceID
        } else if let explicitWorkspaceID {
            guard try !db.rows(
                "SELECT 1 AS found FROM team_workspaces WHERE id=? LIMIT 1",
                [.text(explicitWorkspaceID.storageValue)]
            ).isEmpty else {
                throw PlannerError.storage("Для события активности не найдено рабочее пространство.")
            }
            workspaceID = explicitWorkspaceID
        } else {
            workspaceID = try defaultWorkspaceIDUnlocked()
        }
        let actorKind:ProjectAuditActorKind
        let actorID:TeamEntityID?
        let actorDisplayName:String
        switch currentAuthorizationPrincipal {
        case .localAdministrator:
            actorKind = .localAdministrator
            actorID = nil
            actorDisplayName = "Локальный администратор"
        case .member(let memberID):
            let actor = try requireActiveTeamMember(memberID,workspaceID:workspaceID)
            actorKind = .member
            actorID = actor.id
            actorDisplayName = actor.displayName
        }
        try auditCheckpointForTesting?("projectAudit.beforeAppend")
        let entityKind = activityEntityKind(for:targetKind)
        let operation = details["operation"] as? String ?? "update"
        let activity = explicitActivityAction ?? activityAction(
            for:operation,entity:entityKind,details:details
        )
        let source = explicitSource ?? (operation == "importPortableProject" ? .importProcess : .localUser)
        let correlationID = (details["correlationID"] as? String).flatMap(TeamEntityID.init(storageValue:))
        let eventID = TeamEntityID()
        var persistedChanges = safeActivityChanges(from:details)
        if let explicitChanges {
            for (field,change) in explicitChanges { persistedChanges[field] = change }
        }
        try db.run("""
        INSERT INTO activity_log(
          id,workspace_id,project_id,actor_member_id,actor_display_name,actor_kind,
          authorization_action,entity_kind,entity_id,activity_action,source,
          occurred_at,changed_fields_json,correlation_id
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """,[
            .text(eventID.storageValue),.text(workspaceID.storageValue),
            projectID.map(SQLValue.int) ?? .null,actorID.map { .text($0.storageValue) } ?? .null,
            .text(actorDisplayName),.text(actorKind.rawValue),.text(action.rawValue),
            .text(entityKind.rawValue),targetID.map(SQLValue.text) ?? .null,
            .text(activity.rawValue),.text(source.rawValue),.text(occurredAt),
            .text(try canonicalActivityChanges(persistedChanges)),
            correlationID.map { .text($0.storageValue) } ?? .null
        ])
    }
    private func decodedActivityLogEntry(_ row:[String:Any]) throws -> ActivityLogEntry {
        guard let rawActorKind = row["actor_kind"] as? String,
              let actorKind = ProjectAuditActorKind(rawValue:rawActorKind),
              let actorDisplayName = row["actor_display_name"] as? String,
              let rawAuthorization = row["authorization_action"] as? String,
              let authorization = ProjectAuthorizationAction(rawValue:rawAuthorization),
              let rawEntity = row["entity_kind"] as? String,
              let entity = ActivityLogEntityKind(rawValue:rawEntity),
              let rawAction = row["activity_action"] as? String,
              let action = ActivityLogAction(rawValue:rawAction),
              let rawSource = row["source"] as? String,
              let source = ActivityLogSource(rawValue:rawSource),
              let occurredAt = row["occurred_at"] as? String,
              let changes = row["changed_fields_json"] as? String,
              row["project_id"] is NSNull || row["project_id"] is Int64,
              row["actor_member_id"] is NSNull || row["actor_member_id"] is String,
              row["entity_id"] is NSNull || row["entity_id"] is String,
              row["correlation_id"] is NSNull || row["correlation_id"] is String else {
            throw PlannerError.storage("Повреждена запись единого журнала активности.")
        }
        return ActivityLogEntry(
            id:try decodedTeamID(row["id"],field:"activity_log.id"),
            workspaceID:try decodedTeamID(row["workspace_id"],field:"activity_log.workspace_id"),
            projectID:row["project_id"] as? Int64,
            actorMemberID:try (row["actor_member_id"] as? String).map {
                guard let value = TeamEntityID(storageValue:$0),value.storageValue == $0 else {
                    throw PlannerError.storage("Повреждён автор события активности.")
                }
                return value
            },actorDisplayName:actorDisplayName,actorKind:actorKind,
            authorizationAction:authorization,entityKind:entity,
            entityID:row["entity_id"] as? String,action:action,source:source,
            occurredAt:occurredAt,changedFieldsJSON:changes,
            correlationID:try (row["correlation_id"] as? String).map {
                guard let value = TeamEntityID(storageValue:$0),value.storageValue == $0 else {
                    throw PlannerError.storage("Повреждена корреляция события активности.")
                }
                return value
            }
        )
    }
    public func activityLog(projectID:Int64? = nil,taskID:Int64? = nil,
                            filter:ActivityLogFilter = ActivityLogFilter(),
                            after cursor:ActivityLogCursor? = nil,
                            limit:Int = 50) throws -> ActivityLogPage {
        try locked {
            guard (1...200).contains(limit) else {
                throw PlannerError.invalid("Размер страницы журнала должен быть от 1 до 200.")
            }
            var resolvedProjectID = projectID
            if let taskID {
                try validID(taskID)
                let taskProjectID = try projectIDForTaskUnlocked(taskID)
                if let projectID,projectID != taskProjectID {
                    throw PlannerError.invalid("Задача не относится к выбранному проекту.")
                }
                resolvedProjectID = taskProjectID
            }
            if let resolvedProjectID {
                try validID(resolvedProjectID)
                try requireAuthorizationUnlocked(.viewProject,projectID:resolvedProjectID)
            } else {
                try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            }
            if let from = filter.fromOccurredAt,
               !PlannerClock.isCanonicalTimestamp(from) {
                throw PlannerError.invalid("Начало периода активности некорректно.")
            }
            if let through = filter.throughOccurredAt,
               !PlannerClock.isCanonicalTimestamp(through) {
                throw PlannerError.invalid("Конец периода активности некорректен.")
            }
            if let from = filter.fromOccurredAt,let through = filter.throughOccurredAt,
               from > through {
                throw PlannerError.invalid("Начало периода активности позже его окончания.")
            }
            if let cursor,!PlannerClock.isCanonicalTimestamp(cursor.occurredAt) {
                throw PlannerError.invalid("Курсор журнала активности повреждён.")
            }
            var clauses:[String] = [],values:[SQLValue] = []
            if let resolvedProjectID {
                clauses.append("project_id=?")
                values.append(.int(resolvedProjectID))
            }
            if let taskID {
                let identifier = String(taskID)
                clauses.append("((entity_kind='task' AND entity_id=?) OR " +
                    "(entity_kind='taskDependency' AND (entity_id LIKE ? OR entity_id LIKE ?)) OR " +
                    "(entity_kind='comment' AND " +
                    "(json_extract(changed_fields_json,'$.taskID.newValue')=? OR " +
                    "json_extract(changed_fields_json,'$.taskID.oldValue')=?)))")
                values += [
                    .text(identifier),.text(identifier + ":%"),.text("%:" + identifier),
                    .text(identifier),.text(identifier)
                ]
            }
            if let actorID = filter.actorMemberID {
                clauses.append("actor_member_id=?")
                values.append(.text(actorID.storageValue))
            }
            func appendSet<T:RawRepresentable>(_ column:String,_ set:Set<T>) where T.RawValue == String {
                guard !set.isEmpty else { return }
                let raw = set.map(\.rawValue).sorted()
                clauses.append("\(column) IN (\(Array(repeating:"?",count:raw.count).joined(separator:",")))")
                values += raw.map(SQLValue.text)
            }
            appendSet("activity_action",filter.actions)
            appendSet("entity_kind",filter.entityKinds)
            appendSet("source",filter.sources)
            if let from = filter.fromOccurredAt {
                clauses.append("occurred_at>=?")
                values.append(.text(from))
            }
            if let through = filter.throughOccurredAt {
                clauses.append("occurred_at<=?")
                values.append(.text(through))
            }
            if let cursor {
                // Ordering is defined by SQLite's insertion sequence, never by
                // the random UUID.  Resolve old sequence-less cursors against
                // the exact filtered result set; a cursor from another scope or
                // a missing row fails closed instead of silently skipping rows.
                var cursorClauses = clauses
                var cursorValues = values
                cursorClauses += ["id=?","occurred_at=?"]
                cursorValues += [.text(cursor.id.storageValue),.text(cursor.occurredAt)]
                if let sequence = cursor.sequence {
                    guard sequence > 0 else {
                        throw PlannerError.invalid("Курсор журнала активности повреждён.")
                    }
                    cursorClauses.append("rowid=?")
                    cursorValues.append(.int(sequence))
                }
                let cursorPredicate = cursorClauses.isEmpty
                    ? "" : " WHERE " + cursorClauses.joined(separator:" AND ")
                guard let cursorRow = try db.rows(
                    "SELECT rowid AS activity_sequence FROM activity_log\(cursorPredicate) LIMIT 1",
                    cursorValues
                ).first,let sequence = cursorRow["activity_sequence"] as? Int64,
                      sequence > 0 else {
                    throw PlannerError.invalid("Курсор журнала активности не относится к этой выборке.")
                }
                clauses.append("(occurred_at<? OR (occurred_at=? AND rowid<?))")
                values += [.text(cursor.occurredAt),.text(cursor.occurredAt),.int(sequence)]
            }
            let predicate = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator:" AND ")
            values.append(.int(Int64(limit + 1)))
            var rows = try db.rows(
                "SELECT rowid AS activity_sequence,* FROM activity_log\(predicate) " +
                "ORDER BY occurred_at DESC,rowid DESC LIMIT ?",
                values
            )
            let hasMore = rows.count > limit
            if hasMore { rows.removeLast() }
            let entries = try rows.map(decodedActivityLogEntry)
            let next:ActivityLogCursor?
            if hasMore,let entry = entries.last,
               let sequence = rows.last?["activity_sequence"] as? Int64 {
                next = ActivityLogCursor(
                    occurredAt:entry.occurredAt,id:entry.id,sequence:sequence
                )
            } else { next = nil }
            return ActivityLogPage(entries:entries,nextCursor:next)
        }
    }
    public func projectActivity(projectID:Int64,filter:ActivityLogFilter = ActivityLogFilter(),
                                after:ActivityLogCursor? = nil,limit:Int = 50) throws -> ActivityLogPage {
        try activityLog(projectID:projectID,filter:filter,after:after,limit:limit)
    }
    public func taskActivity(taskID:Int64,filter:ActivityLogFilter = ActivityLogFilter(),
                             after:ActivityLogCursor? = nil,limit:Int = 50) throws -> ActivityLogPage {
        try activityLog(taskID:taskID,filter:filter,after:after,limit:limit)
    }
    public func auditEvents(projectID:Int64? = nil,limit:Int = 200) throws -> [ProjectAuditEvent] {
        guard (1...1_000).contains(limit) else {
            throw PlannerError.invalid("Количество событий должно быть от 1 до 1000.")
        }
        var result:[ProjectAuditEvent] = [],cursor:ActivityLogCursor?
        repeat {
            let remaining = limit - result.count
            let page = try activityLog(
                projectID:projectID,after:cursor,limit:min(remaining,200)
            )
            result += try page.entries.map { entry in
                var details:[String:Any] = ["operation":entry.action.rawValue]
                for (key,change) in entry.changedFields {
                    guard let value = change.newValue else { continue }
                    if let number = Int64(value) { details[key] = NSNumber(value:number) }
                    else { details[key] = value }
                }
                if let correlationID = entry.correlationID {
                    details["correlationID"] = correlationID.storageValue
                }
                let targetKind:String
                switch entry.entityKind {
                case .stage: targetKind = "projectStage"
                case .stageCollection: targetKind = "projectStages"
                case .note: targetKind = "projectNote"
                case .noteCollection: targetKind = "projectNotes"
                case .material: targetKind = "projectMaterial"
                case .materialCollection: targetKind = "projectMaterials"
                case .projectMember: targetKind = "projectMember"
                default: targetKind = entry.entityKind.rawValue
                }
                return ProjectAuditEvent(
                    id:entry.id,workspaceID:entry.workspaceID,projectID:entry.projectID,
                    actorMemberID:entry.actorMemberID,actorKind:entry.actorKind,
                    action:entry.authorizationAction,targetKind:targetKind,
                    targetID:entry.entityID,occurredAt:entry.occurredAt,
                    detailsJSON:try canonicalAuditDetails(details)
                )
            }
            cursor = page.nextCursor
        } while cursor != nil && result.count < limit
        return result
    }
    private func teamDirectoryUnlocked() throws -> TeamDirectory {
        let directory = TeamDirectory(
            workspaces:try db.rows("SELECT * FROM team_workspaces ORDER BY archived_at IS NOT NULL,name,id")
                .map(decodedTeamWorkspace),
            members:try db.rows("SELECT * FROM team_members ORDER BY archived_at IS NOT NULL,display_name,id")
                .map(decodedTeamMember),
            projectScopes:try db.rows("SELECT * FROM project_team_scopes ORDER BY project_id")
                .map(decodedProjectTeamScope),
            memberships:try db.rows("SELECT * FROM project_memberships ORDER BY project_id,archived_at IS NOT NULL,role,id")
                .map(decodedProjectMembership),
            assignments:try db.rows("SELECT * FROM project_team_assignments ORDER BY project_id,target_kind,target_id,responsibility,created_at,id")
                .map(decodedProjectTeamAssignment)
        )
        guard case .member(let actorID) = currentAuthorizationPrincipal else { return directory }
        let visible = try readableProjectIDsUnlocked()
        guard let actor = directory.members.first(where:{ $0.id == actorID }) else {
            return TeamDirectory()
        }
        let memberships = directory.memberships.filter { visible.contains($0.projectID) }
        // The workspace directory remains available so a project manager can
        // add an existing colleague. Project graph data, on the other hand,
        // is restricted to projects the actor may actually view.
        let members = directory.members.filter { $0.workspaceID == actor.workspaceID }
        return TeamDirectory(
            workspaces:directory.workspaces.filter { $0.id == actor.workspaceID },
            members:members,
            projectScopes:directory.projectScopes.filter { visible.contains($0.projectID) },
            memberships:memberships,
            assignments:directory.assignments.filter { visible.contains($0.projectID) }
        )
    }
    public func teamDirectory() throws -> TeamDirectory {
        try locked { try teamDirectoryUnlocked() }
    }
    private func teamMemberRow(_ id:TeamEntityID) throws -> [String:Any]? {
        try db.rows("SELECT * FROM team_members WHERE id=? LIMIT 1",[.text(id.storageValue)]).first
    }
    private func membershipRow(projectID:Int64,memberID:TeamEntityID) throws -> [String:Any]? {
        try db.rows("""
        SELECT * FROM project_memberships WHERE project_id=? AND member_id=? LIMIT 1
        """,[.int(projectID),.text(memberID.storageValue)]).first
    }
    @discardableResult private func requireActiveTeamMember(
        _ id:TeamEntityID,workspaceID:TeamEntityID? = nil
    ) throws -> TeamMember {
        guard let row = try teamMemberRow(id) else { throw PlannerError.invalid("Участник не найден.") }
        let member = try decodedTeamMember(row)
        guard member.isActive else { throw PlannerError.invalid("Участник деактивирован.") }
        if let workspaceID,member.workspaceID != workspaceID {
            throw PlannerError.invalid("Участник относится к другому рабочему пространству.")
        }
        return member
    }
    private func createTeamMemberUnlocked(
        workspaceID:TeamEntityID,input:TeamMemberInput,stamp:String
    ) throws -> TeamMember {
        guard let row = try db.rows(
            "SELECT * FROM team_workspaces WHERE id=? LIMIT 1",[.text(workspaceID.storageValue)]
        ).first,!(try decodedTeamWorkspace(row)).metadata.isArchived else {
            throw PlannerError.invalid("Рабочее пространство недоступно.")
        }
        let id = TeamEntityID()
        try db.run("""
        INSERT INTO team_members(
          id,workspace_id,display_name,job_title,email,phone,contact_note,accent,avatar_data,
          created_at,updated_at,version,archived_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,1,NULL)
        """,[
            .text(id.storageValue),.text(workspaceID.storageValue),.text(input.displayName),
            .text(input.jobTitle),.text(input.email),.text(input.phone),.text(input.contactNote),
            .text(input.accent.rawValue),input.avatarData.map(SQLValue.blob) ?? .null,
            .text(stamp),.text(stamp)
        ])
        guard let saved = try teamMemberRow(id) else {
            throw PlannerError.storage("Не удалось прочитать созданного участника.")
        }
        return try decodedTeamMember(saved)
    }
    public func createTeamMember(
        workspaceID:TeamEntityID? = nil,input proposedInput:TeamMemberInput
    ) throws -> TeamMember {
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            let member = try createTeamMemberUnlocked(
                workspaceID:workspaceID ?? defaultWorkspaceIDUnlocked(),
                input:input,stamp:PlannerClock.now()
            )
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                targetID:member.id.storageValue,details:["operation":"create"],
                workspaceID:member.workspaceID
            )
            return member
        } }
    }
    @discardableResult public func updateTeamMember(
        id:TeamEntityID,input proposedInput:TeamMemberInput
    ) throws -> TeamMember {
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            let current = try requireActiveTeamMember(id)
            guard current.input != input else { return current }
            let stamp = PlannerClock.now()
            try db.run("""
            UPDATE team_members SET
              display_name=?,job_title=?,email=?,phone=?,contact_note=?,accent=?,avatar_data=?,
              updated_at=?,version=version+1
            WHERE id=?
            """,[
                .text(input.displayName),.text(input.jobTitle),.text(input.email),.text(input.phone),
                .text(input.contactNote),.text(input.accent.rawValue),
                input.avatarData.map(SQLValue.blob) ?? .null,.text(stamp),.text(id.storageValue)
            ])
            guard let saved = try teamMemberRow(id) else {
                throw PlannerError.storage("Не удалось прочитать участника после изменения.")
            }
            let member = try decodedTeamMember(saved)
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                targetID:id.storageValue,details:["operation":"update"],
                workspaceID:member.workspaceID
            )
            return member
        } }
    }
    private func teamMemberImpactUnlocked(_ memberID:TeamEntityID) throws -> TeamMemberImpact {
        guard try teamMemberRow(memberID) != nil else { throw PlannerError.invalid("Участник не найден.") }
        let projectIDs = try db.rows("""
        SELECT memberships.project_id
        FROM project_memberships memberships
        LEFT JOIN project_archive_states archive ON archive.project_id=memberships.project_id
        WHERE memberships.member_id=? AND memberships.archived_at IS NULL
          AND archive.project_id IS NULL
        ORDER BY memberships.project_id
        """,[.text(memberID.storageValue)]).compactMap { $0["project_id"] as? Int64 }
        var counts:[TeamResponsibilityKind:Int] = [:]
        for row in try db.rows("""
        SELECT assignments.responsibility,COUNT(*) AS count
        FROM project_team_assignments assignments
        LEFT JOIN project_archive_states archive ON archive.project_id=assignments.project_id
        WHERE assignments.member_id=? AND assignments.archived_at IS NULL
          AND archive.project_id IS NULL
        GROUP BY assignments.responsibility
        """,[.text(memberID.storageValue)]) {
            guard let raw = row["responsibility"] as? String,
                  let kind = TeamResponsibilityKind(rawValue:raw),
                  let count = row["count"] as? Int64,count >= 0,count <= Int64(Int.max) else {
                throw PlannerError.storage("Не удалось подсчитать назначения участника.")
            }
            counts[kind] = Int(count)
        }
        return TeamMemberImpact(
            memberID:memberID,activeProjectIDs:projectIDs,
            projectOwnerCount:counts[.projectOwner,default:0],
            stageOwnerCount:counts[.stageOwner,default:0],
            primaryAssigneeCount:counts[.primaryAssignee,default:0],
            collaboratorCount:counts[.collaborator,default:0],
            watcherCount:counts[.watcher,default:0],
            noteOwnerCount:counts[.noteOwner,default:0],
            meetingParticipantCount:counts[.meetingParticipant,default:0]
        )
    }
    public func teamMemberImpact(_ memberID:TeamEntityID) throws -> TeamMemberImpact {
        try locked {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            return try teamMemberImpactUnlocked(memberID)
        }
    }
    private func archiveTeamAssignmentsInArchivedProjectsUnlocked(
        memberID:TeamEntityID,stamp:String
    ) throws {
        // An archived project is read-only work history, not an active
        // obligation which must be transferred. Archive any remaining links
        // together with the member lifecycle transition so restoring the
        // project cannot expose an active assignment to an inactive member.
        try db.run("""
        UPDATE project_team_assignments
        SET archived_at=?,updated_at=?,version=version+1
        WHERE member_id=? AND archived_at IS NULL
          AND project_id IN (SELECT project_id FROM project_archive_states)
        """,[.text(stamp),.text(stamp),.text(memberID.storageValue)])
    }
    @discardableResult public func setTeamMemberActive(
        id:TeamEntityID,isActive:Bool
    ) throws -> TeamMember {
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            guard let row = try teamMemberRow(id) else { throw PlannerError.invalid("Участник не найден.") }
            let current = try decodedTeamMember(row)
            guard current.isActive != isActive else { return current }
            let stamp = PlannerClock.now()
            if isActive {
                guard let workspace = try db.rows(
                    "SELECT * FROM team_workspaces WHERE id=?",[.text(current.workspaceID.storageValue)]
                ).first,!(try decodedTeamWorkspace(workspace)).metadata.isArchived else {
                    throw PlannerError.invalid("Сначала восстанови рабочее пространство участника.")
                }
                try db.run("""
                UPDATE team_members SET archived_at=NULL,updated_at=?,version=version+1 WHERE id=?
                """,[.text(stamp),.text(id.storageValue)])
            } else {
                let impact = try teamMemberImpactUnlocked(id)
                guard impact.activeAssignmentCount == 0 else {
                    throw PlannerError.invalid(
                        "Сначала передай или сними активные назначения участника: \(impact.activeAssignmentCount)."
                    )
                }
                try archiveTeamAssignmentsInArchivedProjectsUnlocked(
                    memberID:id,stamp:stamp
                )
                try db.run("""
                UPDATE project_memberships
                SET archived_at=?,updated_at=?,version=version+1
                WHERE member_id=? AND archived_at IS NULL
                """,[.text(stamp),.text(stamp),.text(id.storageValue)])
                try db.run("""
                UPDATE team_members SET archived_at=?,updated_at=?,version=version+1 WHERE id=?
                """,[.text(stamp),.text(stamp),.text(id.storageValue)])
            }
            guard let saved = try teamMemberRow(id) else {
                throw PlannerError.storage("Не удалось прочитать участника после изменения состояния.")
            }
            let member = try decodedTeamMember(saved)
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                targetID:id.storageValue,
                details:["operation":isActive ? "activate" : "deactivate"],
                workspaceID:member.workspaceID
            )
            return member
        } }
    }
    @discardableResult public func removeTeamMember(id:TeamEntityID) throws -> TeamRemovalDecision {
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            guard let row = try teamMemberRow(id) else { throw PlannerError.invalid("Участник не найден.") }
            let hasReferences = !(try db.rows("""
            SELECT 1 AS found FROM project_memberships WHERE member_id=?
            UNION ALL
            SELECT 1 AS found FROM project_team_assignments WHERE member_id=? LIMIT 1
            """,[.text(id.storageValue),.text(id.storageValue)]).isEmpty)
            if hasReferences {
                let member = try decodedTeamMember(row)
                guard member.isActive else { return .archive }
                let impact = try teamMemberImpactUnlocked(id)
                guard impact.activeAssignmentCount == 0 else {
                    throw PlannerError.invalid(
                        "Сначала передай или сними активные назначения участника: \(impact.activeAssignmentCount)."
                    )
                }
                let stamp = PlannerClock.now()
                try archiveTeamAssignmentsInArchivedProjectsUnlocked(
                    memberID:id,stamp:stamp
                )
                try db.run("""
                UPDATE project_memberships
                SET archived_at=?,updated_at=?,version=version+1
                WHERE member_id=? AND archived_at IS NULL
                """,[.text(stamp),.text(stamp),.text(id.storageValue)])
                try db.run("""
                UPDATE team_members SET archived_at=?,updated_at=?,version=version+1 WHERE id=?
                """,[.text(stamp),.text(stamp),.text(id.storageValue)])
                try recordProjectAuditUnlocked(
                    action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                    targetID:id.storageValue,details:["operation":"archive"],
                    workspaceID:member.workspaceID
                )
                return .archive
            }
            try db.run("DELETE FROM team_members WHERE id=?",[.text(id.storageValue)])
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                targetID:id.storageValue,details:["operation":"deleteUnreferenced"],
                workspaceID:(try decodedTeamMember(row)).workspaceID
            )
            return .hardDelete
        } }
    }
    private func writeMembershipUnlocked(
        projectID:Int64,memberID:TeamEntityID,role:ProjectMembershipRole,stamp:String
    ) throws -> ProjectMembership {
        let scope = try ensureProjectTeamScopeUnlocked(projectID:projectID,stamp:stamp)
        _ = try requireActiveTeamMember(memberID,workspaceID:scope.workspaceID)
        if let row = try membershipRow(projectID:projectID,memberID:memberID) {
            let current = try decodedProjectMembership(row)
            if current.metadata.isArchived || current.role != role {
                try db.run("""
                UPDATE project_memberships
                SET role=?,archived_at=NULL,updated_at=?,version=version+1 WHERE id=?
                """,[.text(role.rawValue),.text(stamp),.text(current.id.storageValue)])
            }
        } else {
            try db.run("""
            INSERT INTO project_memberships(
              id,workspace_id,project_id,member_id,role,created_at,updated_at,version,archived_at
            ) VALUES(?,?,?,?,?,?,?,1,NULL)
            """,[
                .text(TeamEntityID().storageValue),.text(scope.workspaceID.storageValue),
                .int(projectID),.text(memberID.storageValue),.text(role.rawValue),
                .text(stamp),.text(stamp)
            ])
        }
        guard let saved = try membershipRow(projectID:projectID,memberID:memberID) else {
            throw PlannerError.storage("Не удалось сохранить участие в проекте.")
        }
        return try decodedProjectMembership(saved)
    }
    @discardableResult private func requireActiveMembershipUnlocked(
        projectID:Int64,memberID:TeamEntityID,for responsibility:TeamResponsibilityKind
    ) throws -> ProjectMembership {
        guard let row = try membershipRow(projectID:projectID,memberID:memberID) else {
            throw PlannerError.invalid("Сначала добавь участника в команду проекта.")
        }
        let membership = try decodedProjectMembership(row)
        guard !membership.metadata.isArchived else {
            throw PlannerError.invalid("Сначала восстанови участие человека в проекте.")
        }
        _ = try requireActiveTeamMember(memberID,workspaceID:membership.workspaceID)
        if membership.role == .viewer,
           ![TeamResponsibilityKind.watcher,.meetingParticipant].contains(responsibility) {
            throw PlannerError.invalid("Наблюдателю нельзя назначить исполнительскую ответственность.")
        }
        return membership
    }
    private func validateTeamTargetUnlocked(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind
    ) throws {
        _ = try ProjectTeamAssignment(
            projectID:projectID,targetKind:targetKind,targetID:targetID,
            memberID:TeamEntityID(),responsibility:responsibility
        ).validated()
        let exists:Bool
        switch targetKind {
        case .project:
            exists = targetID == projectID ? try projectRow(id:projectID) != nil : false
        case .stage:
            exists = !(try db.rows(
                "SELECT 1 AS found FROM project_stages WHERE id=? AND project_id=? LIMIT 1",
                [.int(targetID),.int(projectID)]
            ).isEmpty)
        case .task:
            exists = !(try db.rows("""
                SELECT 1 AS found FROM tasks
                JOIN projects ON projects.name=tasks.project
                WHERE tasks.id=? AND projects.id=? LIMIT 1
                """,[.int(targetID),.int(projectID)]).isEmpty)
        case .note:
            let kindFilter = responsibility == .meetingParticipant ? " AND kind='meeting'" : ""
            exists = !(try db.rows("""
                SELECT 1 AS found FROM project_notes
                WHERE id=? AND project_id=?\(kindFilter) LIMIT 1
                """,[.int(targetID),.int(projectID)]).isEmpty)
        }
        guard exists else {
            throw PlannerError.invalid("Объект назначения не найден в выбранном проекте.")
        }
    }
    private func clearLegacyTeamTextUnlocked(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind,stamp:String
    ) throws {
        switch (targetKind,responsibility) {
        case (.project,.projectOwner):
            try db.run("UPDATE project_details SET owner='',updated_at=? WHERE project_id=?",[
                .text(stamp),.int(projectID)
            ])
        case (.stage,.stageOwner):
            try db.run("UPDATE project_stage_controls SET owner='',updated_at=? WHERE stage_id=?",[
                .text(stamp),.int(targetID)
            ])
        case (.task,.primaryAssignee):
            try db.run("UPDATE task_planning_details SET assignee='',updated_at=? WHERE task_id=?",[
                .text(stamp),.int(targetID)
            ])
        case (.note,.noteOwner):
            try db.run("UPDATE project_note_details SET owner='',updated_at=? WHERE note_id=?",[
                .text(stamp),.int(targetID)
            ])
        case (.note,.meetingParticipant):
            try db.run("UPDATE project_note_details SET participants_json='[]',updated_at=? WHERE note_id=?",[
                .text(stamp),.int(targetID)
            ])
        default:
            break
        }
    }
    private func activeTeamAssignmentsUnlocked(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind
    ) throws -> [ProjectTeamAssignment] {
        try db.rows("""
        SELECT * FROM project_team_assignments
        WHERE project_id=? AND target_kind=? AND target_id=? AND responsibility=?
          AND archived_at IS NULL ORDER BY created_at,id
        """,[
            .int(projectID),.text(targetKind.rawValue),.int(targetID),
            .text(responsibility.rawValue)
        ]).map(decodedProjectTeamAssignment)
    }
    @discardableResult private func upsertTeamAssignmentUnlocked(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        memberID:TeamEntityID,responsibility:TeamResponsibilityKind,stamp:String,
        clearLegacyText:Bool = true
    ) throws -> ProjectTeamAssignment {
        try validateTeamTargetUnlocked(
            projectID:projectID,targetKind:targetKind,targetID:targetID,responsibility:responsibility
        )
        _ = try requireActiveMembershipUnlocked(
            projectID:projectID,memberID:memberID,for:responsibility
        )
        if responsibility.isAccountable {
            try db.run("""
            UPDATE project_team_assignments
            SET archived_at=?,updated_at=?,version=version+1
            WHERE target_kind=? AND target_id=? AND responsibility=?
              AND archived_at IS NULL AND member_id<>?
            """,[
                .text(stamp),.text(stamp),.text(targetKind.rawValue),.int(targetID),
                .text(responsibility.rawValue),.text(memberID.storageValue)
            ])
        }
        if targetKind == .task,responsibility == .primaryAssignee {
            try db.run("""
            UPDATE project_team_assignments
            SET archived_at=?,updated_at=?,version=version+1
            WHERE target_kind='task' AND target_id=? AND member_id=?
              AND responsibility='collaborator' AND archived_at IS NULL
            """,[.text(stamp),.text(stamp),.int(targetID),.text(memberID.storageValue)])
        }
        if targetKind == .task,responsibility == .collaborator {
            let duplicatesPrimary = !(try db.rows("""
            SELECT 1 AS found FROM project_team_assignments
            WHERE target_kind='task' AND target_id=? AND member_id=?
              AND responsibility='primaryAssignee' AND archived_at IS NULL LIMIT 1
            """,[.int(targetID),.text(memberID.storageValue)]).isEmpty)
            guard !duplicatesPrimary else {
                throw PlannerError.invalid("Основной исполнитель не должен повторяться среди соисполнителей.")
            }
        }
        let existing = try db.rows("""
        SELECT * FROM project_team_assignments
        WHERE target_kind=? AND target_id=? AND member_id=? AND responsibility=? LIMIT 1
        """,[
            .text(targetKind.rawValue),.int(targetID),.text(memberID.storageValue),
            .text(responsibility.rawValue)
        ]).first
        let assignmentID:TeamEntityID
        if let existing {
            let current = try decodedProjectTeamAssignment(existing)
            assignmentID = current.id
            if current.metadata.isArchived {
                try db.run("""
                UPDATE project_team_assignments
                SET project_id=?,archived_at=NULL,updated_at=?,version=version+1 WHERE id=?
                """,[.int(projectID),.text(stamp),.text(current.id.storageValue)])
            }
        } else {
            assignmentID = TeamEntityID()
            try db.run("""
            INSERT INTO project_team_assignments(
              id,project_id,target_kind,target_id,member_id,responsibility,
              created_at,updated_at,version,archived_at
            ) VALUES(?,?,?,?,?,?,?,?,1,NULL)
            """,[
                .text(assignmentID.storageValue),.int(projectID),.text(targetKind.rawValue),
                .int(targetID),.text(memberID.storageValue),.text(responsibility.rawValue),
                .text(stamp),.text(stamp)
            ])
        }
        if clearLegacyText {
            try clearLegacyTeamTextUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility,stamp:stamp
            )
        }
        guard let saved = try db.rows(
            "SELECT * FROM project_team_assignments WHERE id=?",[.text(assignmentID.storageValue)]
        ).first else { throw PlannerError.storage("Не удалось прочитать сохранённое назначение.") }
        return try decodedProjectTeamAssignment(saved)
    }
    private func setProjectOwnerUnlocked(
        projectID:Int64,memberID:TeamEntityID,stamp:String,
        clearLegacyText:Bool = true
    ) throws -> ProjectMembership {
        _ = try requireWritableProject(id:projectID)
        let scope = try ensureProjectTeamScopeUnlocked(projectID:projectID,stamp:stamp)
        _ = try requireActiveTeamMember(memberID,workspaceID:scope.workspaceID)
        if let row = try membershipRow(projectID:projectID,memberID:memberID) {
            let membership = try decodedProjectMembership(row)
            if membership.metadata.isArchived {
                _ = try writeMembershipUnlocked(
                    projectID:projectID,memberID:memberID,role:.member,stamp:stamp
                )
            }
        } else {
            _ = try writeMembershipUnlocked(
                projectID:projectID,memberID:memberID,role:.member,stamp:stamp
            )
        }
        try db.run("""
        UPDATE project_memberships
        SET role='manager',updated_at=?,version=version+1
        WHERE project_id=? AND role='owner' AND archived_at IS NULL AND member_id<>?
        """,[.text(stamp),.int(projectID),.text(memberID.storageValue)])
        try db.run("""
        UPDATE project_memberships
        SET role='owner',archived_at=NULL,updated_at=?,version=version+1
        WHERE project_id=? AND member_id=?
        """,[.text(stamp),.int(projectID),.text(memberID.storageValue)])
        _ = try upsertTeamAssignmentUnlocked(
            projectID:projectID,targetKind:.project,targetID:projectID,
            memberID:memberID,responsibility:.projectOwner,stamp:stamp,
            clearLegacyText:clearLegacyText
        )
        guard let saved = try membershipRow(projectID:projectID,memberID:memberID) else {
            throw PlannerError.storage("Не удалось назначить руководителя проекта.")
        }
        return try decodedProjectMembership(saved)
    }
    private func addProjectMemberUnlocked(
        projectID:Int64,memberID:TeamEntityID,role requestedRole:ProjectMembershipRole,
        stamp:String
    ) throws -> ProjectMembership {
        _ = try requireWritableProject(id:projectID)
        let activeCount = (try db.rows("""
        SELECT COUNT(*) AS count FROM project_memberships
        WHERE project_id=? AND archived_at IS NULL
        """,[.int(projectID)]).first?["count"] as? Int64) ?? 0
        if activeCount == 0 || requestedRole == .owner {
            if activeCount == 0 {
                _ = try writeMembershipUnlocked(
                    projectID:projectID,memberID:memberID,role:.owner,stamp:stamp
                )
            } else {
                _ = try writeMembershipUnlocked(
                    projectID:projectID,memberID:memberID,role:.member,stamp:stamp
                )
            }
            return try setProjectOwnerUnlocked(
                projectID:projectID,memberID:memberID,stamp:stamp
            )
        }
        return try writeMembershipUnlocked(
            projectID:projectID,memberID:memberID,role:requestedRole,stamp:stamp
        )
    }
    @discardableResult public func addProjectMember(
        projectID:Int64,memberID:TeamEntityID,role requestedRole:ProjectMembershipRole = .member
    ) throws -> ProjectMembership {
        try validID(projectID)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectTeam,projectID:projectID)
            let activeCount = (try db.rows("""
            SELECT COUNT(*) AS count FROM project_memberships
            WHERE project_id=? AND archived_at IS NULL
            """,[.int(projectID)]).first?["count"] as? Int64) ?? 0
            if activeCount == 0 || requestedRole == .owner {
                try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:projectID)
            }
            if let row = try membershipRow(projectID:projectID,memberID:memberID) {
                let current = try decodedProjectMembership(row)
                if !current.metadata.isArchived,current.role == requestedRole {
                    return current
                }
            }
            let membership = try addProjectMemberUnlocked(
                projectID:projectID,memberID:memberID,role:requestedRole,
                stamp:PlannerClock.now()
            )
            try recordProjectAuditUnlocked(
                action:membership.role == .owner ? .manageProjectOwnership : .manageProjectTeam,
                projectID:projectID,targetKind:"projectMember",targetID:memberID.storageValue,
                details:["operation":"add","role":membership.role.rawValue]
            )
            return membership
        } }
    }
    /// Creates a directory card and its project membership as one durable unit.
    /// If project validation, membership persistence, or owner setup fails, the
    /// newly inserted card is rolled back together with the membership.
    public func createProjectMember(
        projectID:Int64,input proposedInput:TeamMemberInput,
        role:ProjectMembershipRole = .member
    ) throws -> (member:TeamMember,membership:ProjectMembership) {
        try validID(projectID)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectTeam,projectID:projectID)
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            _ = try requireWritableProject(id:projectID)
            let activeCount = (try db.rows("""
            SELECT COUNT(*) AS count FROM project_memberships
            WHERE project_id=? AND archived_at IS NULL
            """,[.int(projectID)]).first?["count"] as? Int64) ?? 0
            if activeCount == 0 || role == .owner {
                try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:projectID)
            }
            let stamp = PlannerClock.now()
            let scope = try ensureProjectTeamScopeUnlocked(projectID:projectID,stamp:stamp)
            let member = try createTeamMemberUnlocked(
                workspaceID:scope.workspaceID,input:input,stamp:stamp
            )
            let membership = try addProjectMemberUnlocked(
                projectID:projectID,memberID:member.id,role:role,stamp:stamp
            )
            try recordProjectAuditUnlocked(
                action:membership.role == .owner ? .manageProjectOwnership : .manageProjectTeam,
                projectID:projectID,targetKind:"projectMember",targetID:member.id.storageValue,
                details:["operation":"createAndAdd","role":membership.role.rawValue]
            )
            return (member,membership)
        } }
    }
    @discardableResult public func setProjectOwner(
        projectID:Int64,memberID:TeamEntityID
    ) throws -> ProjectMembership {
        try validID(projectID)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:projectID)
            if let row = try membershipRow(projectID:projectID,memberID:memberID) {
                let current = try decodedProjectMembership(row)
                let owners = try activeTeamAssignmentsUnlocked(
                    projectID:projectID,targetKind:.project,targetID:projectID,
                    responsibility:.projectOwner
                )
                let project = try projectRow(id:projectID).map(decodedProject)
                if !current.metadata.isArchived,current.role == .owner,
                   owners.count == 1,owners.first?.memberID == memberID,
                   project?.owner.isEmpty == true {
                    return current
                }
            }
            let membership = try setProjectOwnerUnlocked(
                projectID:projectID,memberID:memberID,stamp:PlannerClock.now()
            )
            try recordProjectAuditUnlocked(
                action:.manageProjectOwnership,projectID:projectID,targetKind:"projectOwner",
                targetID:memberID.storageValue,details:["operation":"set"]
            )
            return membership
        } }
    }
    @discardableResult public func updateProjectMembershipRole(
        projectID:Int64,memberID:TeamEntityID,role:ProjectMembershipRole
    ) throws -> ProjectMembership {
        try validID(projectID)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectTeam,projectID:projectID)
            if role == .owner {
                try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:projectID)
            }
            _ = try requireWritableProject(id:projectID)
            guard let row = try membershipRow(projectID:projectID,memberID:memberID) else {
                throw PlannerError.invalid("Участник не входит в команду проекта.")
            }
            let current = try decodedProjectMembership(row)
            guard !current.metadata.isArchived else {
                throw PlannerError.invalid("Сначала восстанови участника в команде проекта.")
            }
            if current.role == .owner,role != .owner {
                try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:projectID)
            }
            guard current.role != role else { return current }
            let stamp = PlannerClock.now()
            if role == .owner {
                let membership = try setProjectOwnerUnlocked(
                    projectID:projectID,memberID:memberID,stamp:stamp
                )
                try recordProjectAuditUnlocked(
                    action:.manageProjectOwnership,projectID:projectID,targetKind:"projectMember",
                    targetID:memberID.storageValue,details:["operation":"changeRole","role":"owner"]
                )
                return membership
            }
            guard current.role != .owner else {
                throw PlannerError.invalid("Сначала назначь другого руководителя проекта.")
            }
            if role == .viewer {
                let activeWork = try db.rows("""
                SELECT 1 AS found FROM project_team_assignments
                WHERE project_id=? AND member_id=? AND archived_at IS NULL
                  AND responsibility NOT IN ('watcher','meetingParticipant') LIMIT 1
                """,[.int(projectID),.text(memberID.storageValue)])
                guard activeWork.isEmpty else {
                    throw PlannerError.invalid("Сначала передай исполнительские назначения участника.")
                }
            }
            let membership = try writeMembershipUnlocked(
                projectID:projectID,memberID:memberID,role:role,stamp:stamp
            )
            try recordProjectAuditUnlocked(
                action:.manageProjectTeam,projectID:projectID,targetKind:"projectMember",
                targetID:memberID.storageValue,
                details:["operation":"changeRole","from":current.role.rawValue,"to":role.rawValue]
            )
            return membership
        } }
    }
    @discardableResult public func removeProjectMember(
        projectID:Int64,memberID:TeamEntityID
    ) throws -> ProjectMembership {
        try validID(projectID)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectTeam,projectID:projectID)
            _ = try requireWritableProject(id:projectID)
            guard let row = try membershipRow(projectID:projectID,memberID:memberID) else {
                throw PlannerError.invalid("Участник не входит в команду проекта.")
            }
            let current = try decodedProjectMembership(row)
            guard !current.metadata.isArchived else { return current }
            if current.role == .owner {
                try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:projectID)
            }
            guard current.role != .owner else {
                throw PlannerError.invalid("Сначала назначь другого руководителя проекта.")
            }
            let assigned = try db.rows("""
            SELECT COUNT(*) AS count FROM project_team_assignments
            WHERE project_id=? AND member_id=? AND archived_at IS NULL
            """,[.int(projectID),.text(memberID.storageValue)]).first?["count"] as? Int64 ?? 0
            guard assigned == 0 else {
                throw PlannerError.invalid("Сначала передай или сними назначения участника: \(assigned).")
            }
            let stamp = PlannerClock.now()
            try db.run("""
            UPDATE project_memberships
            SET archived_at=?,updated_at=?,version=version+1 WHERE id=?
            """,[.text(stamp),.text(stamp),.text(current.id.storageValue)])
            guard let saved = try membershipRow(projectID:projectID,memberID:memberID) else {
                throw PlannerError.storage("Не удалось исключить участника из проекта.")
            }
            let membership = try decodedProjectMembership(saved)
            try recordProjectAuditUnlocked(
                action:.manageProjectTeam,projectID:projectID,targetKind:"projectMember",
                targetID:memberID.storageValue,details:["operation":"remove"]
            )
            return membership
        } }
    }
    @discardableResult private func replaceAccountableTeamAssignmentUnlocked(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind,memberID:TeamEntityID?,stamp:String,
        preserveLegacyWhenUnchanged:Bool = false
    ) throws -> ProjectTeamAssignment? {
        guard responsibility.isAccountable,responsibility != .projectOwner else {
            throw PlannerError.invalid("Эта составная операция не поддерживает выбранную роль.")
        }
        _ = try requireWritableProject(id:projectID)
        try validateTeamTargetUnlocked(
            projectID:projectID,targetKind:targetKind,targetID:targetID,
            responsibility:responsibility
        )
        if preserveLegacyWhenUnchanged {
            let active = try activeTeamAssignmentsUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility
            )
            if active.count <= 1,active.first?.memberID == memberID,
               (memberID == nil ? active.isEmpty : active.count == 1) {
                return active.first
            }
        }
        if let memberID {
            return try upsertTeamAssignmentUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                memberID:memberID,responsibility:responsibility,stamp:stamp
            )
        }
        try db.run("""
        UPDATE project_team_assignments
        SET archived_at=?,updated_at=?,version=version+1
        WHERE project_id=? AND target_kind=? AND target_id=? AND responsibility=?
          AND archived_at IS NULL
        """,[
            .text(stamp),.text(stamp),.int(projectID),.text(targetKind.rawValue),
            .int(targetID),.text(responsibility.rawValue)
        ])
        try clearLegacyTeamTextUnlocked(
            projectID:projectID,targetKind:targetKind,targetID:targetID,
            responsibility:responsibility,stamp:stamp
        )
        return nil
    }
    @discardableResult private func replaceTeamParticipantsUnlocked(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind,memberIDs:[TeamEntityID],stamp:String,
        preserveLegacyWhenUnchanged:Bool = false
    ) throws -> [ProjectTeamAssignment] {
        guard [.collaborator,.watcher,.meetingParticipant].contains(responsibility) else {
            throw PlannerError.invalid("Эта роль не поддерживает список участников.")
        }
        guard Set(memberIDs).count == memberIDs.count,memberIDs.count <= 100 else {
            throw PlannerError.invalid("Список участников содержит повторы или слишком велик.")
        }
        _ = try requireWritableProject(id:projectID)
        // Emptying historical meeting participants remains valid after the
        // note has changed kind. New participant links still require a meeting.
        let validationResponsibility:TeamResponsibilityKind =
            responsibility == .meetingParticipant && memberIDs.isEmpty ? .noteOwner : responsibility
        try validateTeamTargetUnlocked(
            projectID:projectID,targetKind:targetKind,targetID:targetID,
            responsibility:validationResponsibility
        )
        let desired = Set(memberIDs.map(\.storageValue))
        let active = try activeTeamAssignmentsUnlocked(
            projectID:projectID,targetKind:targetKind,targetID:targetID,
            responsibility:responsibility
        )
        if preserveLegacyWhenUnchanged,
           Set(active.map { $0.memberID.storageValue }) == desired,
           active.count == desired.count {
            return active
        }
        for assignment in active {
            if !desired.contains(assignment.memberID.storageValue) {
                try db.run("""
                UPDATE project_team_assignments
                SET archived_at=?,updated_at=?,version=version+1 WHERE id=?
                """,[.text(stamp),.text(stamp),.text(assignment.id.storageValue)])
            }
        }
        for memberID in memberIDs {
            _ = try upsertTeamAssignmentUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                memberID:memberID,responsibility:responsibility,stamp:stamp
            )
        }
        if responsibility == .meetingParticipant {
            try clearLegacyTeamTextUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility,stamp:stamp
            )
        }
        return try db.rows("""
        SELECT * FROM project_team_assignments
        WHERE project_id=? AND target_kind=? AND target_id=? AND responsibility=?
          AND archived_at IS NULL ORDER BY created_at,id
        """,[
            .int(projectID),.text(targetKind.rawValue),.int(targetID),
            .text(responsibility.rawValue)
        ]).map(decodedProjectTeamAssignment)
    }
    @discardableResult public func setTeamAssignment(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind,memberID:TeamEntityID?
    ) throws -> ProjectTeamAssignment? {
        try validID(projectID); try validID(targetID)
        guard responsibility.isAccountable else {
            throw PlannerError.invalid("Для множественной роли используй список участников.")
        }
        return try locked { try db.transaction {
            let action:ProjectAuthorizationAction = responsibility == .projectOwner
                ? .manageProjectOwnership : .manageTaskAssignments
            try requireAuthorizationUnlocked(action,projectID:projectID)
            _ = try requireWritableProject(id:projectID)
            try validateTeamTargetUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility
            )
            let before = try activeTeamAssignmentsUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility
            ).map(\.memberID)
            let stamp = PlannerClock.now()
            let result:ProjectTeamAssignment?
            if responsibility == .projectOwner {
                if let memberID {
                    _ = try setProjectOwnerUnlocked(
                        projectID:projectID,memberID:memberID,stamp:stamp
                    )
                    result = try db.rows("""
                    SELECT * FROM project_team_assignments
                    WHERE project_id=? AND target_kind='project' AND target_id=?
                      AND responsibility='projectOwner' AND archived_at IS NULL LIMIT 1
                    """,[.int(projectID),.int(projectID)]).first.map(decodedProjectTeamAssignment)
                } else {
                    let hasTeam = !(try db.rows("""
                    SELECT 1 AS found FROM project_memberships
                    WHERE project_id=? AND archived_at IS NULL LIMIT 1
                    """,[.int(projectID)]).isEmpty)
                    guard !hasTeam else {
                        throw PlannerError.invalid("У команды проекта должен оставаться руководитель.")
                    }
                    try db.run("""
                    UPDATE project_team_assignments
                    SET archived_at=?,updated_at=?,version=version+1
                    WHERE project_id=? AND target_kind='project' AND target_id=?
                      AND responsibility='projectOwner' AND archived_at IS NULL
                    """,[.text(stamp),.text(stamp),.int(projectID),.int(projectID)])
                    try clearLegacyTeamTextUnlocked(
                        projectID:projectID,targetKind:targetKind,targetID:targetID,
                        responsibility:responsibility,stamp:stamp
                    )
                    result = nil
                }
            } else if let memberID {
                result = try upsertTeamAssignmentUnlocked(
                    projectID:projectID,targetKind:targetKind,targetID:targetID,
                    memberID:memberID,responsibility:responsibility,stamp:stamp
                )
            } else {
                try db.run("""
                UPDATE project_team_assignments
                SET archived_at=?,updated_at=?,version=version+1
                WHERE project_id=? AND target_kind=? AND target_id=? AND responsibility=?
                  AND archived_at IS NULL
                """,[
                    .text(stamp),.text(stamp),.int(projectID),.text(targetKind.rawValue),
                    .int(targetID),.text(responsibility.rawValue)
                ])
                try clearLegacyTeamTextUnlocked(
                    projectID:projectID,targetKind:targetKind,targetID:targetID,
                    responsibility:responsibility,stamp:stamp
                )
                result = nil
            }
            let after = try activeTeamAssignmentsUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility
            ).map(\.memberID)
            if before != after {
                try recordProjectAuditUnlocked(
                    action:action,projectID:projectID,targetKind:targetKind.rawValue,
                    targetID:String(targetID),details:[
                        "operation":"setAssignment","responsibility":responsibility.rawValue
                    ],activityAction:responsibility == .projectOwner
                        ? .ownershipChanged : .assigneeChanged,
                    changedFields:["memberIDs":ActivityFieldChange(
                        oldValue:before.map(\.storageValue).sorted().joined(separator:","),
                        newValue:after.map(\.storageValue).sorted().joined(separator:",")
                    )]
                )
            }
            return result
        } }
    }
    @discardableResult public func setTeamParticipants(
        projectID:Int64,targetKind:TeamAssignmentTargetKind,targetID:Int64,
        responsibility:TeamResponsibilityKind,memberIDs:[TeamEntityID]
    ) throws -> [ProjectTeamAssignment] {
        try validID(projectID); try validID(targetID)
        guard [.collaborator,.watcher,.meetingParticipant].contains(responsibility) else {
            throw PlannerError.invalid("Эта роль не поддерживает список участников.")
        }
        guard Set(memberIDs).count == memberIDs.count,memberIDs.count <= 100 else {
            throw PlannerError.invalid("Список участников содержит повторы или слишком велик.")
        }
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            let before = try activeTeamAssignmentsUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility
            ).map(\.memberID)
            let assignments = try replaceTeamParticipantsUnlocked(
                projectID:projectID,targetKind:targetKind,targetID:targetID,
                responsibility:responsibility,memberIDs:memberIDs,stamp:PlannerClock.now()
            )
            if before != assignments.map(\.memberID) {
                try recordProjectAuditUnlocked(
                    action:.manageTaskAssignments,projectID:projectID,
                    targetKind:targetKind.rawValue,targetID:String(targetID),
                    details:["operation":"setParticipants","responsibility":responsibility.rawValue],
                    activityAction:.assigneeChanged,
                    changedFields:["memberIDs":ActivityFieldChange(
                        oldValue:before.map(\.storageValue).sorted().joined(separator:","),
                        newValue:assignments.map(\.memberID.storageValue).sorted().joined(separator:",")
                    )]
                )
            }
            return assignments
        } }
    }
    private func taskTeamAssignmentUnlocked(taskID:Int64) throws -> TaskTeamAssignment {
        let assignments = try db.rows("""
        SELECT * FROM project_team_assignments
        WHERE target_kind='task' AND target_id=? AND archived_at IS NULL
          AND responsibility IN ('primaryAssignee','collaborator','watcher')
        ORDER BY responsibility,created_at,id
        """,[.int(taskID)]).map(decodedProjectTeamAssignment)
        return try TaskTeamAssignment(
            primaryAssigneeID:assignments.first { $0.responsibility == .primaryAssignee }?.memberID,
            collaboratorIDs:assignments.filter { $0.responsibility == .collaborator }.map(\.memberID),
            watcherIDs:assignments.filter { $0.responsibility == .watcher }.map(\.memberID)
        ).validated()
    }
    private func replaceTaskTeamAssignmentUnlocked(
        projectID:Int64,taskID:Int64,assignment:TaskTeamAssignment,stamp:String,
        preserveLegacyWhenUnchanged:Bool = false
    ) throws {
        _ = try requireWritableProject(id:projectID)
        for responsibility in [TeamResponsibilityKind.primaryAssignee,.collaborator,.watcher] {
            try validateTeamTargetUnlocked(
                projectID:projectID,targetKind:.task,targetID:taskID,
                responsibility:responsibility
            )
        }
        _ = try replaceAccountableTeamAssignmentUnlocked(
            projectID:projectID,targetKind:.task,targetID:taskID,
            responsibility:.primaryAssignee,memberID:assignment.primaryAssigneeID,
            stamp:stamp,preserveLegacyWhenUnchanged:preserveLegacyWhenUnchanged
        )
        try replaceTeamParticipantsUnlocked(
            projectID:projectID,targetKind:.task,targetID:taskID,
            responsibility:.collaborator,memberIDs:assignment.collaboratorIDs,stamp:stamp,
            preserveLegacyWhenUnchanged:preserveLegacyWhenUnchanged
        )
        try replaceTeamParticipantsUnlocked(
            projectID:projectID,targetKind:.task,targetID:taskID,
            responsibility:.watcher,memberIDs:assignment.watcherIDs,stamp:stamp,
            preserveLegacyWhenUnchanged:preserveLegacyWhenUnchanged
        )
    }
    /// Replaces all task roles as one SQLite transaction. This prevents a
    /// half-saved editor from leaving the primary assignee and the two lists
    /// out of sync when validation or persistence fails midway.
    @discardableResult public func setTaskTeamAssignment(
        projectID:Int64,taskID:Int64,assignment proposed:TaskTeamAssignment
    ) throws -> TeamDirectory {
        try validID(projectID); try validID(taskID)
        let assignment = try proposed.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            let before = try taskTeamAssignmentUnlocked(taskID:taskID)
            try replaceTaskTeamAssignmentUnlocked(
                projectID:projectID,taskID:taskID,assignment:assignment,
                stamp:PlannerClock.now()
            )
            if before != assignment {
                try recordProjectAuditUnlocked(
                    action:.manageTaskAssignments,projectID:projectID,targetKind:"task",
                    targetID:String(taskID),details:["operation":"setTaskTeam"],
                    activityAction:.assigneeChanged,changedFields:[
                        "primaryAssigneeID":ActivityFieldChange(
                            oldValue:before.primaryAssigneeID?.storageValue,
                            newValue:assignment.primaryAssigneeID?.storageValue
                        ),
                        "collaboratorIDs":ActivityFieldChange(
                            oldValue:before.collaboratorIDs.map(\.storageValue).sorted().joined(separator:","),
                            newValue:assignment.collaboratorIDs.map(\.storageValue).sorted().joined(separator:",")
                        ),
                        "watcherIDs":ActivityFieldChange(
                            oldValue:before.watcherIDs.map(\.storageValue).sorted().joined(separator:","),
                            newValue:assignment.watcherIDs.map(\.storageValue).sorted().joined(separator:",")
                        )
                    ].filter { $0.value.oldValue != $0.value.newValue }
                )
            }
            return try teamDirectoryUnlocked()
        } }
    }
    private func validatedMergeMembersUnlocked(
        sourceID:TeamEntityID,survivorID:TeamEntityID
    ) throws -> (source:TeamMember,survivor:TeamMember) {
        guard sourceID != survivorID else {
            throw PlannerError.invalid("Нельзя объединить участника с самим собой.")
        }
        let source = try requireActiveTeamMember(sourceID)
        let survivor = try requireActiveTeamMember(survivorID,workspaceID:source.workspaceID)
        return (source,survivor)
    }
    private func teamMemberMergePreviewUnlocked(
        sourceID:TeamEntityID,survivorID:TeamEntityID
    ) throws -> TeamMemberMergePreview {
        _ = try validatedMergeMembersUnlocked(sourceID:sourceID,survivorID:survivorID)
        let projectIDs = try db.rows("""
        SELECT memberships.project_id FROM project_memberships memberships
        LEFT JOIN project_archive_states archive ON archive.project_id=memberships.project_id
        WHERE memberships.member_id=? AND memberships.archived_at IS NULL
          AND archive.project_id IS NULL ORDER BY memberships.project_id
        """,[.text(sourceID.storageValue)]).compactMap { $0["project_id"] as? Int64 }
        let assignmentRows = try db.rows("""
        SELECT assignments.responsibility FROM project_team_assignments assignments
        LEFT JOIN project_archive_states archive ON archive.project_id=assignments.project_id
        WHERE assignments.member_id=? AND assignments.archived_at IS NULL
          AND archive.project_id IS NULL
        """,[.text(sourceID.storageValue)])
        let ownerTransfers = assignmentRows.count {
            $0["responsibility"] as? String == TeamResponsibilityKind.projectOwner.rawValue
        }
        return TeamMemberMergePreview(
            sourceID:sourceID,survivorID:survivorID,
            activeProjectCount:Set(projectIDs).count,activeMembershipCount:projectIDs.count,
            activeAssignmentCount:assignmentRows.count,ownerTransferCount:ownerTransfers
        )
    }
    public func teamMemberMergePreview(
        from sourceID:TeamEntityID,into survivorID:TeamEntityID
    ) throws -> TeamMemberMergePreview {
        try locked {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            return try teamMemberMergePreviewUnlocked(sourceID:sourceID,survivorID:survivorID)
        }
    }

    private func assignmentActivitySnapshotUnlocked(
        targets:Set<TeamAssignmentActivityTarget>
    ) throws -> [TeamAssignmentActivityKey:[TeamEntityID]] {
        var snapshot:[TeamAssignmentActivityKey:[TeamEntityID]] = [:]
        for target in targets.sorted(by:{ lhs,rhs in
            if lhs.projectID != rhs.projectID { return lhs.projectID < rhs.projectID }
            if lhs.targetKind.rawValue != rhs.targetKind.rawValue {
                return lhs.targetKind.rawValue < rhs.targetKind.rawValue
            }
            return lhs.targetID < rhs.targetID
        }) {
            let assignments = try db.rows("""
            SELECT * FROM project_team_assignments
            WHERE project_id=? AND target_kind=? AND target_id=? AND archived_at IS NULL
            ORDER BY responsibility,member_id,id
            """,[
                .int(target.projectID),.text(target.targetKind.rawValue),.int(target.targetID)
            ]).map(decodedProjectTeamAssignment)
            for assignment in assignments {
                let key = TeamAssignmentActivityKey(
                    target:target,responsibility:assignment.responsibility
                )
                snapshot[key,default:[]].append(assignment.memberID)
            }
        }
        return snapshot.mapValues { $0.sorted() }
    }

    private func recordTransferredAssignmentActivityUnlocked(
        _ deltas:[TeamAssignmentActivityDelta],operation:String,
        correlationID:String,occurredAt:String
    ) throws {
        for delta in deltas.sorted(by:{ lhs,rhs in
            let first = lhs.key,second = rhs.key
            if first.target.projectID != second.target.projectID {
                return first.target.projectID < second.target.projectID
            }
            if first.target.targetKind.rawValue != second.target.targetKind.rawValue {
                return first.target.targetKind.rawValue < second.target.targetKind.rawValue
            }
            if first.target.targetID != second.target.targetID {
                return first.target.targetID < second.target.targetID
            }
            return first.responsibility.rawValue < second.responsibility.rawValue
        }) {
            let isOwner = delta.key.responsibility == .projectOwner
            try recordProjectAuditUnlocked(
                action:isOwner ? .manageProjectOwnership : .manageTaskAssignments,
                projectID:delta.key.target.projectID,
                targetKind:delta.key.target.targetKind.rawValue,
                targetID:String(delta.key.target.targetID),details:[
                    "operation":operation,
                    "responsibility":delta.key.responsibility.rawValue,
                    "correlationID":correlationID
                ],occurredAt:occurredAt,
                activityAction:isOwner ? .ownershipChanged : .assigneeChanged,
                changedFields:[
                    "memberIDs":ActivityFieldChange(
                        oldValue:delta.before.map(\.storageValue).joined(separator:","),
                        newValue:delta.after.map(\.storageValue).joined(separator:",")
                    )
                ]
            )
        }
    }

    private func transferTeamMemberAssignmentsUnlocked(
        source:TeamMember,destination:TeamMember,stamp:String,
        clearLegacyText:Bool = true
    ) throws -> [TeamAssignmentActivityDelta] {
        let rows = try db.rows("""
            SELECT assignments.* FROM project_team_assignments assignments
            LEFT JOIN project_archive_states archive ON archive.project_id=assignments.project_id
            WHERE assignments.member_id=? AND assignments.archived_at IS NULL
              AND archive.project_id IS NULL
            ORDER BY assignments.project_id,assignments.target_kind,assignments.target_id,
                     assignments.responsibility,assignments.id
            """,[.text(source.id.storageValue)])
        let assignments = try rows.map(decodedProjectTeamAssignment)
        let targets = Set(assignments.map {
            TeamAssignmentActivityTarget(
                projectID:$0.projectID,targetKind:$0.targetKind,targetID:$0.targetID
            )
        })
        let before = try assignmentActivitySnapshotUnlocked(targets:targets)
        for assignment in assignments {
                let destinationMembership = try membershipRow(
                    projectID:assignment.projectID,memberID:destination.id
                ).map(decodedProjectMembership)
                if destinationMembership.map({ !$0.metadata.isArchived }) != true {
                    _ = try writeMembershipUnlocked(
                        projectID:assignment.projectID,memberID:destination.id,
                        role:.member,stamp:stamp
                    )
                } else if destinationMembership?.role == .viewer,
                          ![TeamResponsibilityKind.watcher,.meetingParticipant]
                            .contains(assignment.responsibility) {
                    // A viewer may receive informed roles, but transfer of any
                    // accountable/executing work must first grant a working role.
                    // This happens inside the same transaction as the assignment.
                    _ = try writeMembershipUnlocked(
                        projectID:assignment.projectID,memberID:destination.id,
                        role:.member,stamp:stamp
                    )
                }
                if assignment.responsibility == .projectOwner {
                    _ = try setProjectOwnerUnlocked(
                        projectID:assignment.projectID,memberID:destination.id,stamp:stamp,
                        clearLegacyText:clearLegacyText
                    )
                } else if assignment.responsibility == .collaborator {
                    let isPrimary = !(try db.rows("""
                    SELECT 1 AS found FROM project_team_assignments
                    WHERE target_kind='task' AND target_id=? AND member_id=?
                      AND responsibility='primaryAssignee' AND archived_at IS NULL LIMIT 1
                    """,[.int(assignment.targetID),.text(destination.id.storageValue)]).isEmpty)
                    if !isPrimary {
                        _ = try upsertTeamAssignmentUnlocked(
                            projectID:assignment.projectID,targetKind:assignment.targetKind,
                            targetID:assignment.targetID,memberID:destination.id,
                            responsibility:assignment.responsibility,stamp:stamp,
                            clearLegacyText:clearLegacyText
                        )
                    }
                } else {
                    _ = try upsertTeamAssignmentUnlocked(
                        projectID:assignment.projectID,targetKind:assignment.targetKind,
                        targetID:assignment.targetID,memberID:destination.id,
                        responsibility:assignment.responsibility,stamp:stamp,
                        clearLegacyText:clearLegacyText
                    )
                }
                try db.run("""
                UPDATE project_team_assignments
                SET archived_at=?,updated_at=?,version=version+1
                WHERE id=? AND archived_at IS NULL
                """,[.text(stamp),.text(stamp),.text(assignment.id.storageValue)])
        }
        let after = try assignmentActivitySnapshotUnlocked(targets:targets)
        return Set(before.keys).union(after.keys).compactMap { key in
            let old = before[key,default:[]],new = after[key,default:[]]
            return old == new ? nil : TeamAssignmentActivityDelta(
                key:key,before:old,after:new
            )
        }
    }
    @discardableResult public func transferTeamMemberAssignments(
        from sourceID:TeamEntityID,to destinationID:TeamEntityID
    ) throws -> TeamDirectory {
        guard sourceID != destinationID else {
            throw PlannerError.invalid("Выбери другого участника для передачи назначений.")
        }
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            let source = try requireActiveTeamMember(sourceID)
            let destination = try requireActiveTeamMember(
                destinationID,workspaceID:source.workspaceID
            )
            let impact = try teamMemberImpactUnlocked(sourceID)
            let stamp = PlannerClock.now()
            let correlationID = TeamEntityID().storageValue
            let deltas = try transferTeamMemberAssignmentsUnlocked(
                source:source,destination:destination,stamp:stamp
            )
            if !deltas.isEmpty {
                try recordTransferredAssignmentActivityUnlocked(
                    deltas,operation:"transferAssignments",
                    correlationID:correlationID,occurredAt:stamp
                )
                try recordProjectAuditUnlocked(
                    action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                    targetID:sourceID.storageValue,details:[
                        "operation":"transferAssignments","destination":destinationID.storageValue,
                        "assignmentCount":impact.activeAssignmentCount,
                        "correlationID":correlationID
                    ],occurredAt:stamp,workspaceID:source.workspaceID
                )
            }
            return try teamDirectoryUnlocked()
        } }
    }
    @discardableResult public func mergeTeamMembers(
        from sourceID:TeamEntityID,into survivorID:TeamEntityID
    ) throws -> TeamMemberMergeResult {
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceMembers)
            let pair = try validatedMergeMembersUnlocked(
                sourceID:sourceID,survivorID:survivorID
            )
            let preview = try teamMemberMergePreviewUnlocked(
                sourceID:sourceID,survivorID:survivorID
            )
            let sourceMemberships = try db.rows("""
            SELECT memberships.* FROM project_memberships memberships
            LEFT JOIN project_archive_states archive ON archive.project_id=memberships.project_id
            WHERE memberships.member_id=? AND memberships.archived_at IS NULL
              AND archive.project_id IS NULL
            ORDER BY memberships.project_id,memberships.id
            """,[.text(sourceID.storageValue)]).map(decodedProjectMembership)
            let stamp = PlannerClock.now()
            // Archive the source memberships before assigning the survivor.
            // In particular, this preserves an owner's original role on the
            // historical membership instead of first demoting it to manager.
            // The whole transition is transactional, so no caller can observe
            // the short-lived state between this update and the reassignment.
            try db.run("""
            UPDATE project_memberships
            SET archived_at=?,updated_at=?,version=version+1
            WHERE member_id=? AND archived_at IS NULL
            """,[.text(stamp),.text(stamp),.text(sourceID.storageValue)])
            let correlationID = TeamEntityID().storageValue
            let assignmentDeltas = try transferTeamMemberAssignmentsUnlocked(
                source:pair.source,destination:pair.survivor,stamp:stamp,
                clearLegacyText:false
            )

            func roleRank(_ role:ProjectMembershipRole) -> Int {
                switch role {
                case .viewer:return 0
                case .member:return 1
                case .manager:return 2
                case .owner:return 3
                }
            }
            for sourceMembership in sourceMemberships {
                if sourceMembership.role == .owner {
                    _ = try setProjectOwnerUnlocked(
                        projectID:sourceMembership.projectID,
                        memberID:pair.survivor.id,stamp:stamp,
                        clearLegacyText:false
                    )
                } else {
                    let current = try membershipRow(
                        projectID:sourceMembership.projectID,memberID:pair.survivor.id
                    ).map(decodedProjectMembership)
                    let currentRole = current.flatMap { $0.metadata.isArchived ? nil : $0.role }
                    let combined = currentRole.map {
                        roleRank($0) >= roleRank(sourceMembership.role) ? $0 : sourceMembership.role
                    } ?? sourceMembership.role
                    if currentRole != combined {
                        _ = try writeMembershipUnlocked(
                            projectID:sourceMembership.projectID,memberID:pair.survivor.id,
                            role:combined,stamp:stamp
                        )
                    }
                }
            }

            try teamMergeCheckpointForTesting?("teamMerge.beforeArchiveSource")
            try archiveTeamAssignmentsInArchivedProjectsUnlocked(
                memberID:sourceID,stamp:stamp
            )
            try db.run("""
            UPDATE team_members SET archived_at=?,updated_at=?,version=version+1
            WHERE id=? AND archived_at IS NULL
            """,[.text(stamp),.text(stamp),.text(sourceID.storageValue)])
            try db.validateTeamData(version:plannerSchemaVersion)
            try db.validateProjectAuditData(version:plannerSchemaVersion)
            try recordTransferredAssignmentActivityUnlocked(
                assignmentDeltas,operation:"mergeAssignments",
                correlationID:correlationID,occurredAt:stamp
            )
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceMembers,projectID:nil,targetKind:"teamMember",
                targetID:sourceID.storageValue,details:[
                    "operation":"merge","survivor":survivorID.storageValue,
                    "correlationID":correlationID
                ],occurredAt:stamp,workspaceID:pair.source.workspaceID
            )
            return TeamMemberMergeResult(
                preview:preview,directory:try teamDirectoryUnlocked()
            )
        } }
    }
    private func decodedProject(_ row:[String:Any]) throws -> PlannerProject {
        guard let id = row["id"] as? Int64,let name = row["name"] as? String,
              let goal = row["goal"] as? String,
              let definition = row["definition_of_done"] as? String,
              let rawState = row["project_state"] as? String,
              let state = ProjectState(rawValue:rawState),
              let plannedStart = row["planned_start_date"] as? String,
              let plannedEnd = row["planned_end_date"] as? String,
              let rawAccent = row["project_accent"] as? String,
              let accent = ProjectAccent(rawValue:rawAccent),
              let owner = row["project_owner"] as? String,
              let archiveValue = row["archived_at"],
              archiveValue is NSNull || archiveValue is String,
              let createdAt = row["created_at"] as? String,let updatedAt = row["updated_at"] as? String else {
            throw PlannerError.storage("Повреждена запись проекта.")
        }
        let raw = ProjectInput(
            name:name,goal:goal,definition_of_done:definition,state:state,
            planned_start_date:plannedStart,planned_end_date:plannedEnd,accent:accent,owner:owner
        )
        let input:ProjectInput
        do { input = try raw.validated() }
        catch { throw PlannerError.storage("Повреждена запись проекта: \(error.localizedDescription)") }
        let archivedAt = archiveValue as? String
        guard input == raw,
              archivedAt.map({ PlannerClock.timestampDate($0) != nil }) ?? true else {
            throw PlannerError.storage("Повреждена запись проекта.")
        }
        return PlannerProject(
            id:id,name:input.name,goal:input.goal,definition_of_done:input.definition_of_done,
            state:input.state,planned_start_date:input.planned_start_date,
            planned_end_date:input.planned_end_date,accent:input.accent,owner:input.owner,
            archived_at:archivedAt,
            created_at:createdAt,updated_at:updatedAt
        )
    }
    private func decodedProjectMaterial(_ row:[String:Any]) throws -> ProjectMaterial {
        guard let id = row["id"] as? Int64,let projectID = row["project_id"] as? Int64,
              let displayName = row["display_name"] as? String,let contentType = row["content_type"] as? String,
              let byteSize = row["byte_size"] as? Int64,let bookmark = row["bookmark_data"] as? Data,
              let path = row["last_known_path"] as? String,let identity = row["file_identity"] as? String,
              let position = row["position"] as? Int64,let createdAt = row["created_at"] as? String,
              let updatedAt = row["updated_at"] as? String else {
            throw PlannerError.storage("Повреждена запись материала проекта.")
        }
        let input:ProjectMaterialInput
        do {
            input = try ProjectMaterialInput(
                display_name:displayName,content_type:contentType,byte_size:byteSize,
                bookmark_data:bookmark,last_known_path:path,file_identity:identity
            ).validated()
        } catch {
            throw PlannerError.storage("Повреждена запись материала проекта: \(error.localizedDescription)")
        }
        guard input.display_name == displayName,input.content_type == contentType,
              input.file_identity == identity else {
            throw PlannerError.storage("Повреждена запись материала проекта: текстовые поля не являются каноническими.")
        }
        guard position >= 0 else { throw PlannerError.storage("Повреждён порядок материалов проекта.") }
        return ProjectMaterial(id:id,project_id:projectID,input:input,position:position,
                               created_at:createdAt,updated_at:updatedAt)
    }
    private func decodedProjectStage(_ row:[String:Any]) throws -> ProjectStage {
        guard let id = row["id"] as? Int64,let projectID = row["project_id"] as? Int64,
              let rawName = row["name"] as? String,let position = row["position"] as? Int64,
              let createdAt = row["created_at"] as? String,let updatedAt = row["updated_at"] as? String,
              let rawState = row["control_state"] as? String,
              let state = ProjectStageState(rawValue:rawState),
              let plannedStart = row["planned_start_date"] as? String,
              let plannedEnd = row["planned_end_date"] as? String,
              let rawAccent = row["accent"] as? String,
              let accent = ProjectStageAccent(rawValue:rawAccent),
              let rawWIPLimit = row["wip_limit"] as? Int64,
              let owner = row["owner"] as? String else {
            throw PlannerError.storage("Повреждена запись этапа проекта.")
        }
        let raw = ProjectStageInput(
            name:rawName,goal:row["goal"] as? String ?? "",
            definition_of_done:row["definition_of_done"] as? String ?? "",
            state:state,planned_start_date:plannedStart,planned_end_date:plannedEnd,
            accent:accent,wip_limit:Int(rawWIPLimit),owner:owner
        )
        let input:ProjectStageInput
        do { input = try raw.validated() }
        catch { throw PlannerError.storage("Повреждена запись этапа проекта: \(error.localizedDescription)") }
        guard input == raw,position >= 0 else {
            throw PlannerError.storage("Повреждена запись этапа проекта.")
        }
        return ProjectStage(id:id,project_id:projectID,name:input.name,position:position,
                            goal:input.goal,definition_of_done:input.definition_of_done,
                            state:input.state,planned_start_date:input.planned_start_date,
                            planned_end_date:input.planned_end_date,accent:input.accent,
                            wip_limit:input.wip_limit,owner:input.owner,
                            created_at:createdAt,updated_at:updatedAt)
    }
    private func decodedProjectNote(_ row:[String:Any]) throws -> ProjectNote {
        guard let id = row["id"] as? Int64,let projectID = row["project_id"] as? Int64,
              let title = row["title"] as? String,let body = row["body"] as? String,
              let rawKind = row["kind"] as? String,let kind = ProjectNoteKind(rawValue:rawKind),
              let pinned = row["is_pinned"] as? Int64,let position = row["position"] as? Int64,
              let createdAt = row["created_at"] as? String,let updatedAt = row["updated_at"] as? String,
              let rawStatus = row["note_status"] as? String,
              let status = ProjectNoteStatus(rawValue:rawStatus),
              let owner = row["note_owner"] as? String,
              let tagsJSON = row["note_tags_json"] as? String,
              let targetDate = row["note_target_date"] as? String,
              let rawImpact = row["note_risk_impact"] as? String,
              let impact = ProjectRiskLevel(rawValue:rawImpact),
              let rawProbability = row["note_risk_probability"] as? String,
              let probability = ProjectRiskLevel(rawValue:rawProbability),
              let mitigation = row["note_mitigation"] as? String,
              let rationale = row["note_decision_rationale"] as? String,
              let decisionDate = row["note_decision_date"] as? String,
              let occurredDate = row["note_occurred_date"] as? String,
              let participantsJSON = row["note_participants_json"] as? String,
              let actionsJSON = row["note_action_items_json"] as? String,
              pinned == 0 || pinned == 1,position >= 0 else {
            throw PlannerError.storage("Повреждена запись заметки проекта.")
        }
        let stageID:Int64?
        if row["stage_id"] is NSNull { stageID = nil }
        else if let value = row["stage_id"] as? Int64 { stageID = value }
        else { throw PlannerError.storage("Повреждена связь заметки с этапом.") }
        let input:ProjectNoteInput
        let raw:ProjectNoteInput
        do {
            let tags = try decoder.decode([String].self,from:Data(tagsJSON.utf8))
            let participants = try decoder.decode([String].self,from:Data(participantsJSON.utf8))
            let actions = try decoder.decode([String].self,from:Data(actionsJSON.utf8))
            guard try json(tags) == tagsJSON,try json(participants) == participantsJSON,
                  try json(actions) == actionsJSON else {
                throw PlannerError.storage("Списки заметки проекта не являются каноническими.")
            }
            raw = ProjectNoteInput(
                title:title,body:body,kind:kind,stage_id:stageID,is_pinned:pinned == 1,
                status:status,owner:owner,tags:tags,target_date:targetDate,
                risk_impact:impact,risk_probability:probability,mitigation:mitigation,
                decision_rationale:rationale,decision_date:decisionDate,
                occurred_date:occurredDate,participants:participants,action_items:actions
            )
            input = try raw.validated()
        }
        catch { throw PlannerError.storage("Повреждена запись заметки проекта: \(error.localizedDescription)") }
        guard input == raw else { throw PlannerError.storage("Повреждена запись заметки проекта.") }
        return ProjectNote(id:id,project_id:projectID,input:input,position:position,
                           created_at:createdAt,updated_at:updatedAt)
    }
    private func validatedPlanningValues(startDate:String,dueDate:String,
                                         manualBlockReason:String) throws -> (String,String,String) {
        let start = try Validation.day(startDate,optional:true)
        let due = try Validation.day(dueDate,optional:true)
        let reason = try Validation.text(
            manualBlockReason,name:"Причина блокировки",limit:600
        )
        guard start.isEmpty || !due.isEmpty else {
            throw PlannerError.invalid("Для даты начала укажи дату окончания.")
        }
        guard start.isEmpty || start <= due else {
            throw PlannerError.invalid("Дата начала не может быть позже даты окончания.")
        }
        return (start,due,reason)
    }
    private var projectSelectSQL:String { """
        SELECT projects.id,projects.name,
               COALESCE(details.goal,'') AS goal,
               COALESCE(details.definition_of_done,'') AS definition_of_done,
               COALESCE(details.state,'active') AS project_state,
               COALESCE(details.planned_start_date,'') AS planned_start_date,
               COALESCE(details.planned_end_date,'') AS planned_end_date,
               COALESCE(details.accent,'automatic') AS project_accent,
               COALESCE(details.owner,'') AS project_owner,
               archive.archived_at AS archived_at,
               projects.created_at AS created_at,projects.updated_at AS updated_at
        FROM projects LEFT JOIN project_details details ON details.project_id=projects.id
        LEFT JOIN project_archive_states archive ON archive.project_id=projects.id
        """ }
    private func projectRow(id:Int64) throws -> [String:Any]? {
        try db.rows(projectSelectSQL+" WHERE projects.id=?",[.int(id)]).first
    }
    private func projectRow(named name:String) throws -> [String:Any]? {
        try db.rows(projectSelectSQL+" WHERE projects.name=?",[.text(name)]).first
    }
    @discardableResult private func requireWritableProject(id:Int64) throws -> PlannerProject {
        guard let row = try projectRow(id:id) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        let project = try decodedProject(row)
        guard !project.isArchived else {
            throw PlannerError.invalid("Проект в архиве доступен только для чтения. Сначала восстанови проект.")
        }
        return project
    }
    @discardableResult private func requireWritableProject(named name:String) throws -> PlannerProject {
        guard let row = try projectRow(named:name) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        let project = try decodedProject(row)
        guard !project.isArchived else {
            throw PlannerError.invalid("Проект в архиве доступен только для чтения. Сначала восстанови проект.")
        }
        return project
    }
    @discardableResult private func requireWritableProjectForTask(_ taskID:Int64) throws -> PlannerProject {
        guard let name = try db.rows(
            "SELECT project FROM tasks WHERE id=? LIMIT 1",[.int(taskID)]
        ).first?["project"] as? String else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        return try requireWritableProject(named:name)
    }
    private func projectIDForTaskUnlocked(_ taskID:Int64) throws -> Int64 {
        guard let projectID = try db.rows("""
        SELECT projects.id AS project_id
        FROM tasks JOIN projects ON projects.name=tasks.project
        WHERE tasks.id=? LIMIT 1
        """,[.int(taskID)]).first?["project_id"] as? Int64 else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        return projectID
    }
    private func caseInsensitiveProjectMatches(_ name:String,
                                               excluding excludedID:Int64? = nil) throws -> [(id:Int64,name:String)] {
        try db.rows("SELECT id,name FROM projects ORDER BY id").compactMap { row in
            guard let id = row["id"] as? Int64,let existing = row["name"] as? String,
                  id != excludedID,existing.caseInsensitiveCompare(name) == .orderedSame else {
                return nil
            }
            return (id,existing)
        }
    }
    private func defaultWorkspaceIDUnlocked() throws -> TeamEntityID {
        guard let row = try db.rows("""
        SELECT id FROM team_workspaces
        WHERE archived_at IS NULL ORDER BY created_at,id LIMIT 1
        """).first else {
            throw PlannerError.storage("Не найдено активное рабочее пространство.")
        }
        return try decodedTeamID(row["id"],field:"team_workspaces.id")
    }
    @discardableResult private func ensureProjectTeamScopeUnlocked(
        projectID:Int64,workspaceID:TeamEntityID? = nil,stamp:String? = nil
    ) throws -> ProjectTeamScope {
        if let row = try db.rows(
            "SELECT * FROM project_team_scopes WHERE project_id=? LIMIT 1",[.int(projectID)]
        ).first {
            let scope = try decodedProjectTeamScope(row)
            if let workspaceID,scope.workspaceID != workspaceID {
                throw PlannerError.invalid("Проект уже относится к другому рабочему пространству.")
            }
            return scope
        }
        guard try projectRow(id:projectID) != nil else {
            throw PlannerError.invalid("Проект не найден.")
        }
        let workspaceID = try workspaceID ?? defaultWorkspaceIDUnlocked()
        guard let workspaceRow = try db.rows(
            "SELECT * FROM team_workspaces WHERE id=? LIMIT 1",[.text(workspaceID.storageValue)]
        ).first,!(try decodedTeamWorkspace(workspaceRow)).metadata.isArchived else {
            throw PlannerError.invalid("Рабочее пространство недоступно.")
        }
        let stamp = stamp ?? PlannerClock.now()
        try db.run("""
        INSERT INTO project_team_scopes(
          project_id,workspace_id,created_at,updated_at,version,archived_at
        ) VALUES(?,?,?,?,1,NULL)
        """,[.int(projectID),.text(workspaceID.storageValue),.text(stamp),.text(stamp)])
        guard let row = try db.rows(
            "SELECT * FROM project_team_scopes WHERE project_id=?",[.int(projectID)]
        ).first else { throw PlannerError.storage("Не удалось создать командную область проекта.") }
        return try decodedProjectTeamScope(row)
    }
    private func ensureProject(named name:String,stamp:String? = nil) throws -> PlannerProject {
        let name = try Validation.text(name,name:"Проект",limit:60,required:true)
        if let row = try projectRow(named:name) { return try decodedProject(row) }
        let matches = try caseInsensitiveProjectMatches(name)
        if matches.count == 1,let row = try projectRow(id:matches[0].id) {
            // Task input remains free-form for fast capture. Reuse the sole
            // case-insensitive match and let the caller persist its canonical
            // spelling instead of manufacturing a visually duplicate project.
            return try decodedProject(row)
        }
        guard matches.isEmpty else {
            // Old databases may legitimately contain names which differ only
            // by case. An exact spelling above is safe; a third spelling is
            // ambiguous and must not choose one of those legacy projects.
            throw PlannerError.invalid("Несколько проектов отличаются только регистром. Выбери точное название проекта.")
        }
        try requireAuthorizationUnlocked(.createProject)
        let stamp = stamp ?? PlannerClock.now()
        try db.run("INSERT INTO projects(name,created_at,updated_at) VALUES(?,?,?)",
                   [.text(name),.text(stamp),.text(stamp)])
        let projectID = db.lastID
        _ = try ensureProjectTeamScopeUnlocked(projectID:projectID,stamp:stamp)
        guard let row = try projectRow(id:projectID) else {
            throw PlannerError.storage("Не удалось прочитать созданный проект.")
        }
        let project = try decodedProject(row)
        try recordProjectAuditUnlocked(
            action:.createProject,projectID:projectID,targetKind:"project",
            targetID:String(projectID),details:["operation":"implicitCreate"]
        )
        return project
    }
    public func projects(includeArchived:Bool = true) throws -> [PlannerProject] {
        try locked {
            let filter = includeArchived ? "" : " WHERE archive.project_id IS NULL"
            let visible = try readableProjectIDsUnlocked()
            return try db.rows(projectSelectSQL+filter+" ORDER BY projects.name,projects.id")
                .map(decodedProject).filter { visible.contains($0.id) }
        }
    }
    public func project(named name:String) throws -> PlannerProject? {
        let name = try Validation.text(name,name:"Проект",limit:60,required:true)
        return try locked {
            guard let project = try projectRow(named:name).map(decodedProject) else { return nil }
            try requireAuthorizationUnlocked(.viewProject,projectID:project.id)
            return project
        }
    }
    private func projectNameExists(_ name:String,excluding excludedID:Int64? = nil) throws -> Bool {
        !(try caseInsensitiveProjectMatches(name,excluding:excludedID).isEmpty)
    }
    private func writeProjectDetails(projectID:Int64,input:ProjectInput,stamp:String) throws {
        if input.goal.isEmpty,input.definition_of_done.isEmpty,input.state == .active,
           input.planned_start_date.isEmpty,input.planned_end_date.isEmpty,
           input.accent == .automatic,input.owner.isEmpty {
            try db.run("DELETE FROM project_details WHERE project_id=?",[.int(projectID)])
        } else {
            try db.run("""
            INSERT INTO project_details(
              project_id,goal,definition_of_done,state,planned_start_date,planned_end_date,
              accent,owner,created_at,updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(project_id) DO UPDATE SET
              goal=excluded.goal,definition_of_done=excluded.definition_of_done,
              state=excluded.state,planned_start_date=excluded.planned_start_date,
              planned_end_date=excluded.planned_end_date,accent=excluded.accent,
              owner=excluded.owner,updated_at=excluded.updated_at
            """,[
                .int(projectID),.text(input.goal),.text(input.definition_of_done),
                .text(input.state.rawValue),.text(input.planned_start_date),
                .text(input.planned_end_date),.text(input.accent.rawValue),.text(input.owner),
                .text(stamp),.text(stamp)
            ])
        }
    }
    @discardableResult public func createProject(
        input proposedInput:ProjectInput,initialStages proposedStages:[ProjectStageInput] = []
    ) throws -> ProjectPlanning {
        let input = try proposedInput.validated()
        guard proposedStages.count <= 50 else {
            throw PlannerError.invalid("В новом проекте можно создать не более 50 этапов.")
        }
        let stages = try proposedStages.map { try $0.validated() }
        var stageNames:[String] = []
        for stage in stages {
            guard !stageNames.contains(where:{ $0.caseInsensitiveCompare(stage.name) == .orderedSame }) else {
                throw PlannerError.invalid("Названия этапов в шаблоне не должны повторяться.")
            }
            stageNames.append(stage.name)
        }
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.createProject)
            guard !(try projectNameExists(input.name)) else {
                throw PlannerError.invalid("Проект с таким названием уже существует.")
            }
            let stamp = PlannerClock.now()
            try db.run("INSERT INTO projects(name,created_at,updated_at) VALUES(?,?,?)",[
                .text(input.name),.text(stamp),.text(stamp)
            ])
            let projectID = db.lastID
            _ = try ensureProjectTeamScopeUnlocked(projectID:projectID,stamp:stamp)
            try writeProjectDetails(projectID:projectID,input:input,stamp:stamp)
            for (position,stage) in stages.enumerated() {
                try db.run("""
                INSERT INTO project_stages(project_id,name,position,created_at,updated_at)
                VALUES(?,?,?,?,?)
                """,[
                    .int(projectID),.text(stage.name),.int(Int64(position)),.text(stamp),.text(stamp)
                ])
                let stageID = db.lastID
                try writeProjectStageDetails(stageID:stageID,input:stage,stamp:stamp)
                try writeProjectStageControls(stageID:stageID,input:stage,stamp:stamp)
            }
            let planning = try projectPlanningUnlocked(projectID:projectID)
            try recordProjectAuditUnlocked(
                action:.createProject,projectID:projectID,targetKind:"project",
                targetID:String(projectID),details:[
                    "operation":"create","initialStageCount":stages.count
                ]
            )
            return planning
        } }
    }
    private func updateProjectUnlocked(id:Int64,input:ProjectInput) throws -> ProjectPlanning {
        guard let row = try projectRow(id:id),let oldName = row["name"] as? String else {
            throw PlannerError.invalid("Проект не найден.")
        }
        let oldProject = try decodedProject(row)
        guard !oldProject.isArchived else {
            throw PlannerError.invalid("Проект в архиве доступен только для чтения. Сначала восстанови проект.")
        }
        let typedOwners = try activeTeamAssignmentsUnlocked(
            projectID:id,targetKind:.project,targetID:id,responsibility:.projectOwner
        )
        guard typedOwners.isEmpty || oldProject.owner == input.owner else {
            throw PlannerError.invalid(
                "Ответственный проекта уже связан с карточкой участника. Измени руководителя в настройках команды."
            )
        }
        guard oldProject.input != input else { return try projectPlanningUnlocked(projectID:id) }
        if oldName != input.name {
            guard !(try projectNameExists(input.name,excluding:id)) else {
                throw PlannerError.invalid("Проект с таким названием уже существует.")
            }
        }
        let taskIDs = Set(try db.rows(
            "SELECT id FROM tasks WHERE project=? ORDER BY id",[.text(oldName)]
        ).compactMap { $0["id"] as? Int64 })
        let stamp = PlannerClock.now()
        if oldName != input.name {
            try db.run("UPDATE projects SET name=?,updated_at=? WHERE id=?",[
                .text(input.name),.text(stamp),.int(id)
            ])
            try db.run("UPDATE tasks SET project=?,updated_at=? WHERE project=?",[
                .text(input.name),.text(stamp),.text(oldName)
            ])
        } else {
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(id)])
        }
        try writeProjectDetails(projectID:id,input:input,stamp:stamp)
        if oldName != input.name || oldProject.state != input.state {
            // Preserve plans scoped to unrelated projects. All-project plans,
            // plans scoped to either spelling, and plans containing one of this
            // project's tasks embed state which has just become stale.
            try invalidateProjectPlans(
                projectNames:Set([oldName,input.name]),taskIDs:taskIDs
            )
        }
        return try projectPlanningUnlocked(projectID:id)
    }
    @discardableResult public func updateProject(id:Int64,input proposedInput:ProjectInput) throws -> ProjectPlanning {
        try validID(id)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            guard let row = try projectRow(id:id) else {
                throw PlannerError.invalid("Проект не найден.")
            }
            let before = try decodedProject(row)
            try requireAuthorizationUnlocked(.editProjectSettings,projectID:id)
            if before.state != input.state {
                try requireAuthorizationUnlocked(.manageProjectLifecycle,projectID:id)
            }
            if before.owner != input.owner {
                try requireAuthorizationUnlocked(.manageProjectOwnership,projectID:id)
            }
            guard before.input != input else { return try projectPlanningUnlocked(projectID:id) }
            let planning = try updateProjectUnlocked(id:id,input:input)
            let action:ProjectAuthorizationAction = before.state != input.state
                ? .manageProjectLifecycle : (before.owner != input.owner
                    ? .manageProjectOwnership : .editProjectSettings)
            try recordProjectAuditUnlocked(
                action:action,projectID:id,targetKind:"project",targetID:String(id),
                details:["operation":"update"],
                changedFields:projectActivityChanges(before:before.input,after:input)
            )
            return planning
        } }
    }
    /// Archives or restores a project without rewriting its editable state or
    /// any project-owned data. The transition is idempotent and invalidates
    /// only plans whose eligibility may have changed.
    @discardableResult public func setProjectArchived(
        id:Int64,isArchived:Bool
    ) throws -> ProjectPlanning {
        try validID(id)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectLifecycle,projectID:id)
            guard let row = try projectRow(id:id),let name = row["name"] as? String else {
                throw PlannerError.invalid("Проект не найден.")
            }
            let current = try decodedProject(row)
            guard current.isArchived != isArchived else {
                return try projectPlanningUnlocked(projectID:id)
            }
            let taskIDs = Set(try db.rows(
                "SELECT id FROM tasks WHERE project=? ORDER BY id",[.text(name)]
            ).compactMap { $0["id"] as? Int64 })
            let stamp = PlannerClock.now()
            if isArchived {
                try db.run("""
                INSERT INTO project_archive_states(project_id,archived_at) VALUES(?,?)
                """,[.int(id),.text(stamp)])
            } else {
                try db.run("DELETE FROM project_archive_states WHERE project_id=?",[.int(id)])
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(id)])
            try invalidateProjectPlans(projectNames:[name],taskIDs:taskIDs)
            let planning = try projectPlanningUnlocked(projectID:id)
            try recordProjectAuditUnlocked(
                action:.manageProjectLifecycle,projectID:id,targetKind:"project",
                targetID:String(id),details:["operation":isArchived ? "archive" : "restore"]
            )
            return planning
        } }
    }
    public func allProjectMaterials() throws -> [ProjectMaterial] {
        try locked {
            let visible = try readableProjectIDsUnlocked()
            return try db.rows("SELECT * FROM project_materials ORDER BY project_id,position,id")
                .map(decodedProjectMaterial).filter { visible.contains($0.project_id) }
        }
    }
    public func materials(projectID:Int64) throws -> [ProjectMaterial] {
        try validID(projectID)
        return try locked {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try db.rows(
                "SELECT * FROM project_materials WHERE project_id=? ORDER BY position,id",[.int(projectID)]
            ).map(decodedProjectMaterial)
        }
    }
    @discardableResult public func addProjectMaterials(_ inputs:[ProjectMaterialInput],
                                                        to projectID:Int64) throws -> [ProjectMaterial] {
        try validID(projectID)
        guard inputs.count <= 500 else { throw PlannerError.invalid("За один раз можно добавить не более 500 файлов.") }
        let inputs = try inputs.map { try $0.validated() }
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            var nextPosition = (try db.rows(
                "SELECT COALESCE(MAX(position),-1)+1 AS next_position FROM project_materials WHERE project_id=?",
                [.int(projectID)]
            ).first?["next_position"] as? Int64) ?? 0
            var result:[ProjectMaterial] = []
            var changedCount = 0
            var addedCount = 0
            var refreshed:[(before:ProjectMaterial,after:ProjectMaterial)] = []
            for input in inputs {
                let stamp = PlannerClock.now()
                if let existingRow = try db.rows(
                    "SELECT * FROM project_materials WHERE project_id=? AND file_identity=?",
                    [.int(projectID),.text(input.file_identity)]
                ).first {
                    let existing = try decodedProjectMaterial(existingRow)
                    if existing.input == input {
                        result.append(existing)
                        continue
                    }
                    try db.run("""
                    UPDATE project_materials
                    SET display_name=?,content_type=?,byte_size=?,bookmark_data=?,last_known_path=?,updated_at=?
                    WHERE id=?
                    """,[.text(input.display_name),.text(input.content_type),.int(input.byte_size),
                           .blob(input.bookmark_data),.text(input.last_known_path),.text(stamp),.int(existing.id)])
                    guard let row = try db.rows("SELECT * FROM project_materials WHERE id=?",[.int(existing.id)]).first else {
                        throw PlannerError.storage("Не удалось прочитать обновлённый материал проекта.")
                    }
                    let updated = try decodedProjectMaterial(row)
                    result.append(updated)
                    refreshed.append((existing,updated))
                    changedCount += 1
                } else {
                    try db.run("""
                    INSERT INTO project_materials(
                      project_id,display_name,content_type,byte_size,bookmark_data,last_known_path,
                      file_identity,position,created_at,updated_at
                    ) VALUES(?,?,?,?,?,?,?,?,?,?)
                    """,[.int(projectID),.text(input.display_name),.text(input.content_type),.int(input.byte_size),
                           .blob(input.bookmark_data),.text(input.last_known_path),.text(input.file_identity),
                           .int(nextPosition),.text(stamp),.text(stamp)])
                    let id = db.lastID
                    nextPosition += 1
                    guard let row = try db.rows("SELECT * FROM project_materials WHERE id=?",[.int(id)]).first else {
                        throw PlannerError.storage("Не удалось прочитать добавленный материал проекта.")
                    }
                    result.append(try decodedProjectMaterial(row))
                    changedCount += 1
                    addedCount += 1
                }
            }
            if changedCount > 0 {
                try db.run("UPDATE projects SET updated_at=? WHERE id=?",
                           [.text(PlannerClock.now()),.int(projectID)])
                if addedCount > 0 {
                    try recordProjectAuditUnlocked(
                        action:.editProjectContent,projectID:projectID,targetKind:"projectMaterials",
                        targetID:String(projectID),details:["operation":"addOrRefresh","count":addedCount]
                    )
                }
                for item in refreshed {
                    try recordProjectAuditUnlocked(
                        action:.editProjectContent,projectID:projectID,targetKind:"projectMaterial",
                        targetID:String(item.after.id),details:["operation":"refresh"],
                        changedFields:materialActivityChanges(
                            before:item.before.input,after:item.after.input
                        )
                    )
                }
            }
            return result
        } }
    }
    @discardableResult public func refreshProjectMaterial(id:Int64,input:ProjectMaterialInput) throws -> ProjectMaterial {
        try validID(id)
        let input = try input.validated()
        return try locked { try db.transaction {
            guard let beforeRow = try db.rows(
                "SELECT * FROM project_materials WHERE id=?",[.int(id)]
            ).first else {
                throw PlannerError.invalid("Материал проекта не найден.")
            }
            let before = try decodedProjectMaterial(beforeRow)
            let projectID = before.project_id
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            let duplicate = try db.rows(
                "SELECT id FROM project_materials WHERE project_id=? AND file_identity=? AND id<>? LIMIT 1",
                [.int(projectID),.text(input.file_identity),.int(id)]
            )
            guard duplicate.isEmpty else { throw PlannerError.invalid("Этот файл уже добавлен в проект.") }
            guard before.input != input else { return before }
            try db.run("""
            UPDATE project_materials
            SET display_name=?,content_type=?,byte_size=?,bookmark_data=?,last_known_path=?,file_identity=?,updated_at=?
            WHERE id=?
            """,[.text(input.display_name),.text(input.content_type),.int(input.byte_size),
                   .blob(input.bookmark_data),.text(input.last_known_path),.text(input.file_identity),
                   .text(PlannerClock.now()),.int(id)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",
                       [.text(PlannerClock.now()),.int(projectID)])
            guard let row = try db.rows("SELECT * FROM project_materials WHERE id=?",[.int(id)]).first else {
                throw PlannerError.storage("Не удалось прочитать обновлённый материал проекта.")
            }
            let material = try decodedProjectMaterial(row)
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectMaterial",
                targetID:String(id),details:["operation":"refresh"],
                changedFields:materialActivityChanges(before:before.input,after:material.input)
            )
            return material
        } }
    }
    public func reorderProjectMaterials(projectID:Int64,orderedIDs:[Int64]) throws {
        try validID(projectID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список материалов содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            let current = try db.rows(
                "SELECT id FROM project_materials WHERE project_id=? ORDER BY position,id",[.int(projectID)]
            ).compactMap { $0["id"] as? Int64 }
            guard current.count == orderedIDs.count,Set(current) == Set(orderedIDs) else {
                throw PlannerError.invalid("Для изменения порядка передай все материалы проекта ровно по одному разу.")
            }
            guard current != orderedIDs else { return }
            let offset = Int64(current.count) + 1
            try db.run("UPDATE project_materials SET position=position+? WHERE project_id=?",
                       [.int(offset),.int(projectID)])
            for (position,id) in orderedIDs.enumerated() {
                try db.run("UPDATE project_materials SET position=?,updated_at=? WHERE id=? AND project_id=?",
                           [.int(Int64(position)),.text(PlannerClock.now()),.int(id),.int(projectID)])
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",
                       [.text(PlannerClock.now()),.int(projectID)])
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectMaterials",
                targetID:String(projectID),details:["operation":"reorder"]
            )
        } }
    }
    public func removeProjectMaterial(id:Int64) throws {
        try validID(id)
        try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT project_id,position FROM project_materials WHERE id=?",[.int(id)]
            ).first,let projectID = row["project_id"] as? Int64,
                  let position = row["position"] as? Int64 else {
                throw PlannerError.invalid("Материал проекта не найден.")
            }
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            let stamp = PlannerClock.now(),correlationID = TeamEntityID().storageValue
            _ = try removeNumericCommentLinkUnlocked(
                projectID:projectID,field:"material_links_json",id:id,stamp:stamp,
                authorizationAction:.editProjectContent,correlationID:correlationID
            )
            // This deliberately removes only the relationship metadata. The
            // user-owned file referenced by the bookmark is never touched.
            try db.run("DELETE FROM project_materials WHERE id=?",[.int(id)])
            let following = try db.rows("""
            SELECT id FROM project_materials WHERE project_id=? AND position>?
            ORDER BY position,id
            """,[.int(projectID),.int(position)]).compactMap { $0["id"] as? Int64 }
            if !following.isEmpty {
                let offset = Int64(following.count) + 1
                try db.run("""
                UPDATE project_materials SET position=position+?
                WHERE project_id=? AND position>?
                """,[.int(offset),.int(projectID),.int(position)])
                for (index,materialID) in following.enumerated() {
                    try db.run("UPDATE project_materials SET position=?,updated_at=? WHERE id=?",
                               [.int(position + Int64(index)),.text(stamp),.int(materialID)])
                }
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",
                       [.text(stamp),.int(projectID)])
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectMaterial",
                targetID:String(id),details:[
                    "operation":"removeLink","correlationID":correlationID
                ],occurredAt:stamp
            )
        } }
    }
    @discardableResult public func renameProject(id:Int64,to proposedName:String) throws -> PlannerProject {
        try validID(id)
        let name = try Validation.text(proposedName,name:"Проект",limit:60,required:true)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectSettings,projectID:id)
            guard let row = try projectRow(id:id) else { throw PlannerError.invalid("Проект не найден.") }
            let before = try decodedProject(row)
            guard before.name != name else { return before }
            var input = before.input
            input.name = name
            // Read and write remain under one SQLite write reservation so a
            // concurrent metadata edit cannot be overwritten by stale input.
            let project = try updateProjectUnlocked(id:id,input:input).project
            try recordProjectAuditUnlocked(
                action:.editProjectSettings,projectID:id,targetKind:"project",targetID:String(id),
                details:["operation":"rename"],
                changedFields:activityChangedFields([("nameChanged",true)])
            )
            return project
        } }
    }
    private func projectStagesUnlocked(projectID:Int64) throws -> [ProjectStage] {
        try db.rows("""
        SELECT stages.*,COALESCE(details.goal,'') AS goal,
               COALESCE(details.definition_of_done,'') AS definition_of_done,
               COALESCE(controls.state,'automatic') AS control_state,
               COALESCE(controls.planned_start_date,'') AS planned_start_date,
               COALESCE(controls.planned_end_date,'') AS planned_end_date,
               COALESCE(controls.accent,'automatic') AS accent,
               COALESCE(controls.wip_limit,0) AS wip_limit,
               COALESCE(controls.owner,'') AS owner
        FROM project_stages stages
        LEFT JOIN project_stage_details details ON details.stage_id=stages.id
        LEFT JOIN project_stage_controls controls ON controls.stage_id=stages.id
        WHERE stages.project_id=? ORDER BY stages.position,stages.id
        """,[.int(projectID)]).map(decodedProjectStage)
    }
    public func projectStages(projectID:Int64) throws -> [ProjectStage] {
        try validID(projectID)
        return try locked {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try projectStagesUnlocked(projectID:projectID)
        }
    }
    private func taskPlanningUnlocked(taskID:Int64) throws -> TaskPlanning {
        guard let row = try db.rows("""
        SELECT tasks.id AS task_id,projects.id AS project_id,task_planning.stage_id,
               COALESCE(task_planning.start_date,'') AS start_date,tasks.due_date,
               COALESCE(task_planning.manual_block_reason,'') AS manual_block_reason,
               COALESCE(task_planning_details.kind,'task') AS work_item_kind,
               COALESCE(task_planning_details.state,'automatic') AS workflow_state,
               COALESCE(task_planning_details.assignee,'') AS assignee,
               COALESCE(task_planning_details.story_points,0) AS story_points,
               COALESCE(task_planning_details.labels_json,'[]') AS labels_json,
               COALESCE(task_planning_details.description,'') AS work_description,
               COALESCE(task_planning_details.schedule_mode,'automatic') AS schedule_mode,
               COALESCE(task_planning.created_at,task_planning_details.created_at,'') AS planning_created_at,
               CASE
                 WHEN COALESCE(task_planning.updated_at,'')>=COALESCE(task_planning_details.updated_at,'')
                 THEN COALESCE(task_planning.updated_at,'')
                 ELSE COALESCE(task_planning_details.updated_at,'')
               END AS planning_updated_at
        FROM tasks
        JOIN projects ON projects.name=tasks.project
        LEFT JOIN task_planning ON task_planning.task_id=tasks.id
        LEFT JOIN task_planning_details ON task_planning_details.task_id=tasks.id
        WHERE tasks.id=? LIMIT 1
        """,[.int(taskID)]).first,
              let decodedTaskID = row["task_id"] as? Int64,
              let projectID = row["project_id"] as? Int64,
              let start = row["start_date"] as? String,
              let due = row["due_date"] as? String,
              let reason = row["manual_block_reason"] as? String,
              let rawKind = row["work_item_kind"] as? String,
              let kind = ProjectWorkItemKind(rawValue:rawKind),
              let rawState = row["workflow_state"] as? String,
              let state = ProjectWorkflowState(rawValue:rawState),
              let assignee = row["assignee"] as? String,
              let storyPoints = row["story_points"] as? Int64,
              let labelsJSON = row["labels_json"] as? String,
              let workDescription = row["work_description"] as? String,
              let rawScheduleMode = row["schedule_mode"] as? String,
              let scheduleMode = ProjectScheduleMode(rawValue:rawScheduleMode),
              let createdAt = row["planning_created_at"] as? String,
              let updatedAt = row["planning_updated_at"] as? String else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        readCheckpointForTesting?("taskPlanning.base")
        let stageID:Int64?
        if row["stage_id"] is NSNull { stageID = nil }
        else if let value = row["stage_id"] as? Int64 { stageID = value }
        else { throw PlannerError.storage("Повреждена принадлежность задачи этапу.") }
        do {
            let values = try validatedPlanningValues(
                startDate:start,dueDate:due,manualBlockReason:reason
            )
            guard values == (start,due,reason) else {
                throw PlannerError.storage("Текстовые поля планирования не являются каноническими.")
            }
        } catch let error as PlannerError {
            if case .storage = error { throw error }
            throw PlannerError.storage("Повреждена запись планирования задачи: \(error.localizedDescription)")
        } catch {
            throw PlannerError.storage("Повреждена запись планирования задачи.")
        }
        let labels:[String]
        do {
            labels = try decoder.decode([String].self,from:Data(labelsJSON.utf8))
            let details = TaskPlanningDetailsInput(
                kind:kind,state:state,assignee:assignee,story_points:Int(storyPoints),labels:labels,
                description:workDescription,schedule_mode:scheduleMode
            )
            guard try details.validated() == details,
                  String(decoding:try encoder.encode(labels),as:UTF8.self) == labelsJSON else {
                throw PlannerError.storage("Дополнительные настройки задачи не являются каноническими.")
            }
        } catch let error as PlannerError {
            if case .storage = error { throw error }
            throw PlannerError.storage("Повреждены дополнительные настройки задачи: \(error.localizedDescription)")
        } catch {
            throw PlannerError.storage("Повреждены дополнительные настройки задачи.")
        }
        let predecessorIDs = try db.rows("""
        SELECT predecessor_task_id FROM task_dependencies
        WHERE task_id=? ORDER BY predecessor_task_id
        """,[.int(taskID)]).map { dependency -> Int64 in
            guard let id = dependency["predecessor_task_id"] as? Int64 else {
                throw PlannerError.storage("Повреждена зависимость задачи.")
            }
            return id
        }
        return TaskPlanning(
            task_id:decodedTaskID,project_id:projectID,stage_id:stageID,
            start_date:start,due_date:due,manual_block_reason:reason,
            predecessor_ids:predecessorIDs,kind:kind,state:state,assignee:assignee,
            story_points:Int(storyPoints),labels:labels,description:workDescription,
            schedule_mode:scheduleMode,created_at:createdAt,updated_at:updatedAt
        )
    }
    public func taskPlanning(taskID:Int64) throws -> TaskPlanning {
        try validID(taskID)
        return try locked {
            try db.readTransaction {
                let projectID = try projectIDForTaskUnlocked(taskID)
                try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
                return try taskPlanningUnlocked(taskID:taskID)
            }
        }
    }
    private func dependencyRowsUnlocked(projectName:String) throws -> [TaskDependency] {
        try db.rows("""
        SELECT dependency.task_id,dependency.predecessor_task_id,dependency.created_at
        FROM task_dependencies dependency
        JOIN tasks ON tasks.id=dependency.task_id
        WHERE tasks.project=?
        ORDER BY dependency.task_id,dependency.predecessor_task_id
        """,[.text(projectName)]).map { row in
            guard let taskID = row["task_id"] as? Int64,
                  let predecessorID = row["predecessor_task_id"] as? Int64,
                  let createdAt = row["created_at"] as? String else {
                throw PlannerError.storage("Повреждена зависимость задачи.")
            }
            return TaskDependency(task_id:taskID,predecessor_task_id:predecessorID,
                                  created_at:createdAt)
        }
    }
    private func projectNotesUnlocked(projectID:Int64) throws -> [ProjectNote] {
        try db.rows("""
        SELECT notes.*,
               COALESCE(details.status,'active') AS note_status,
               COALESCE(details.owner,'') AS note_owner,
               COALESCE(details.tags_json,'[]') AS note_tags_json,
               COALESCE(details.target_date,'') AS note_target_date,
               COALESCE(details.risk_impact,'unspecified') AS note_risk_impact,
               COALESCE(details.risk_probability,'unspecified') AS note_risk_probability,
               COALESCE(details.mitigation,'') AS note_mitigation,
               COALESCE(details.decision_rationale,'') AS note_decision_rationale,
               COALESCE(details.decision_date,'') AS note_decision_date,
               COALESCE(details.occurred_date,'') AS note_occurred_date,
               COALESCE(details.participants_json,'[]') AS note_participants_json,
               COALESCE(details.action_items_json,'[]') AS note_action_items_json
        FROM project_notes notes
        LEFT JOIN project_note_details details ON details.note_id=notes.id
        WHERE notes.project_id=? ORDER BY notes.position,notes.id
        """,[.int(projectID)]).map(decodedProjectNote)
    }
    public func projectNotes(projectID:Int64) throws -> [ProjectNote] {
        try validID(projectID)
        return try locked {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try projectNotesUnlocked(projectID:projectID)
        }
    }
    private func projectPlanningUnlocked(projectID:Int64) throws -> ProjectPlanning {
        guard let projectRow = try projectRow(id:projectID) else {
            throw PlannerError.invalid("Проект не найден.")
        }
        let project = try decodedProject(projectRow)
        let projectTasks = try decodedTasks().filter { $0.project == project.name }
        let planning = try projectTasks.map { try taskPlanningUnlocked(taskID:$0.id) }
        return ProjectPlanning(
            project:project,stages:try projectStagesUnlocked(projectID:projectID),
            tasks:projectTasks,task_planning:planning,
            dependencies:try dependencyRowsUnlocked(projectName:project.name),
            notes:try projectNotesUnlocked(projectID:projectID)
        )
    }
    public func projectPlanning(projectID:Int64) throws -> ProjectPlanning {
        try validID(projectID)
        return try locked { try db.readTransaction {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try projectPlanningUnlocked(projectID:projectID)
        } }
    }
    private func allProjectPlanningUnlocked() throws -> [ProjectPlanning] {
        try db.rows("SELECT id FROM projects ORDER BY name,id").map { row in
            guard let id = row["id"] as? Int64 else {
                throw PlannerError.storage("Повреждён идентификатор проекта.")
            }
            return try projectPlanningUnlocked(projectID:id)
        }
    }
    public func allProjectPlanning() throws -> [ProjectPlanning] {
        try locked { try db.readTransaction {
            let visible = try readableProjectIDsUnlocked()
            return try allProjectPlanningUnlocked().filter { visible.contains($0.project.id) }
        } }
    }
    private func portableProjectExportUnlocked(projectID:Int64) throws -> PortableProjectExport {
        let planning = try projectPlanningUnlocked(projectID:projectID)
        let storedMaterials = try db.rows(
            "SELECT * FROM project_materials WHERE project_id=? ORDER BY position,id",
            [.int(projectID)]
        ).map(decodedProjectMaterial)

        let orderedStages = planning.stages.sorted { ($0.position,$0.id) < ($1.position,$1.id) }
        let stageRefByID = Dictionary(uniqueKeysWithValues:
            orderedStages.enumerated().map { ($0.element.id,$0.offset + 1) }
        )
        let stages = orderedStages.enumerated().map { index,stage in
            PortableProjectStage(
                ref:index + 1,input:stage.input,position:index,
                created_at:stage.created_at,updated_at:stage.updated_at
            )
        }

        let orderedTasks = planning.tasks.sorted { $0.id < $1.id }
        let taskRefByID = Dictionary(uniqueKeysWithValues:
            orderedTasks.enumerated().map { ($0.element.id,$0.offset + 1) }
        )
        let planningByTask = Dictionary(uniqueKeysWithValues:
            planning.task_planning.map { ($0.task_id,$0) }
        )
        let tasks = try orderedTasks.enumerated().map { index,task -> PortableProjectTask in
            guard let status = PortableProjectTaskStatus(rawValue:task.status),
                  let taskPlanning = planningByTask[task.id] else {
                throw PlannerError.storage("Не удалось подготовить задачу к экспорту проекта.")
            }
            let parentRef = try task.parent_task_id.map { parentID -> Int in
                guard let ref = taskRefByID[parentID] else {
                    throw PlannerError.storage("Не удалось подготовить иерархию задач к экспорту проекта.")
                }
                return ref
            }
            let stageRef = try taskPlanning.stage_id.map { stageID -> Int in
                guard let ref = stageRefByID[stageID] else {
                    throw PlannerError.storage("Не удалось подготовить этап задачи к экспорту проекта.")
                }
                return ref
            }
            return PortableProjectTask(
                ref:index + 1,parent_ref:parentRef,
                subtask_position:task.subtask_position.map(Int.init),input:task.input,
                status:status,
                planning:PortableTaskPlanning(
                    stage_ref:stageRef,start_date:taskPlanning.start_date,
                    manual_block_reason:taskPlanning.manual_block_reason,
                    details:taskPlanning.detailsInput,
                    created_at:taskPlanning.created_at,updated_at:taskPlanning.updated_at
                ),
                created_at:task.created_at,updated_at:task.updated_at,
                completed_at:task.completed_at
            )
        }

        let dependencies = try planning.dependencies.map { dependency -> PortableProjectDependency in
            guard let taskRef = taskRefByID[dependency.task_id],
                  let predecessorRef = taskRefByID[dependency.predecessor_task_id] else {
                throw PlannerError.storage("Не удалось подготовить зависимости к экспорту проекта.")
            }
            return PortableProjectDependency(
                task_ref:taskRef,predecessor_ref:predecessorRef,
                created_at:dependency.created_at
            )
        }.sorted { ($0.task_ref,$0.predecessor_ref) < ($1.task_ref,$1.predecessor_ref) }

        let orderedNotes = planning.notes.sorted { ($0.position,$0.id) < ($1.position,$1.id) }
        let noteRefByID = Dictionary(uniqueKeysWithValues:
            orderedNotes.enumerated().map { ($0.element.id,$0.offset + 1) }
        )
        let notes = try orderedNotes.enumerated().map { index,note -> PortableProjectNote in
            let stageRef = try note.stage_id.map { stageID -> Int in
                guard let ref = stageRefByID[stageID] else {
                    throw PlannerError.storage("Не удалось подготовить этап заметки к экспорту проекта.")
                }
                return ref
            }
            var input = note.input
            input.stage_id = nil
            var restoreStatus:ProjectNoteStatus?
            var archivedAt:String?
            if note.status == .archived {
                guard let archive = try db.rows("""
                SELECT previous_status,archived_at
                FROM project_note_archive_states WHERE note_id=? LIMIT 1
                """,[.int(note.id)]).first,
                      let rawStatus = archive["previous_status"] as? String,
                      let previous = ProjectNoteStatus(rawValue:rawStatus),
                      previous != .archived,
                      let archived = archive["archived_at"] as? String else {
                    throw PlannerError.storage("Повреждена история архивной заметки проекта.")
                }
                restoreStatus = previous
                archivedAt = archived
            }
            return PortableProjectNote(
                ref:index + 1,stage_ref:stageRef,input:input,
                archive_previous_status:restoreStatus,archived_at:archivedAt,position:index,
                created_at:note.created_at,updated_at:note.updated_at
            )
        }

        let orderedSprints = try projectSprintsUnlocked(projectID:projectID)
        let sprintRefByID = Dictionary(uniqueKeysWithValues:
            orderedSprints.enumerated().map { ($0.element.id,$0.offset + 1) }
        )
        let portableSprints = orderedSprints.enumerated().map { index,sprint in
            PortableProjectSprint(
                ref:index + 1,input:sprint.input,
                archived_previous_state:sprint.archivedPreviousState,position:index,
                created_at:sprint.createdAt,updated_at:sprint.updatedAt,version:sprint.version
            )
        }
        let portableSprintAssignments = try db.rows("""
        SELECT assignments.* FROM task_sprint_assignments assignments
        JOIN tasks ON tasks.id=assignments.task_id
        JOIN projects ON projects.name=tasks.project
        WHERE projects.id=? ORDER BY assignments.task_id
        """,[.int(projectID)]).map { row -> PortableTaskSprintAssignment in
            guard let taskID = row["task_id"] as? Int64,
                  let taskRef = taskRefByID[taskID],
                  let rawSprintID = row["sprint_id"] as? String,
                  let sprintID = TeamEntityID(storageValue:rawSprintID),
                  let sprintRef = sprintRefByID[sprintID],
                  let createdAt = row["created_at"] as? String,
                  let updatedAt = row["updated_at"] as? String else {
                throw PlannerError.storage("Не удалось подготовить назначение спринта к экспорту.")
            }
            return PortableTaskSprintAssignment(
                task_ref:taskRef,sprint_ref:sprintRef,
                created_at:createdAt,updated_at:updatedAt
            )
        }

        let membershipPairs = try db.rows("""
        SELECT * FROM project_memberships
        WHERE project_id=?
        ORDER BY archived_at IS NOT NULL,member_id
        """,[.int(projectID)]).map { row -> (ProjectMembership,TeamMember) in
            let membership = try decodedProjectMembership(row)
            guard let memberRow = try teamMemberRow(membership.memberID) else {
                throw PlannerError.storage("Команда проекта ссылается на неизвестного участника.")
            }
            let member = try decodedTeamMember(memberRow)
            guard member.workspaceID == membership.workspaceID,
                  membership.metadata.isArchived || member.isActive else {
                throw PlannerError.storage("Участник команды проекта недоступен для экспорта.")
            }
            return (membership,member)
        }.sorted { lhs,rhs in
            func rank(_ role:ProjectMembershipRole) -> Int {
                switch role {
                case .owner: return 0
                case .manager: return 1
                case .member: return 2
                case .viewer: return 3
                }
            }
            let left = rank(lhs.0.role),right = rank(rhs.0.role)
            if left != right { return left < right }
            if lhs.1.displayName != rhs.1.displayName {
                return lhs.1.displayName < rhs.1.displayName
            }
            return lhs.1.id < rhs.1.id
        }
        let memberRefByID = Dictionary(uniqueKeysWithValues:
            membershipPairs.enumerated().map { ($0.element.1.id,$0.offset + 1) }
        )
        let portableMembers = membershipPairs.enumerated().map { index,pair in
            let former = pair.0.metadata.isArchived
            return PortableProjectTeamMember(
                ref:index + 1,source_member_id:pair.1.id,
                display_name:pair.1.displayName,accent:pair.1.accent,
                source_role:former ? .viewer : pair.0.role,
                is_former_member:former
            )
        }
        let storedAssignments = try db.rows("""
        SELECT * FROM project_team_assignments
        WHERE project_id=? AND archived_at IS NULL
        """,[.int(projectID)]).map(decodedProjectTeamAssignment)
        let portableAssignments = try storedAssignments.map { assignment in
            guard let memberRef = memberRefByID[assignment.memberID] else {
                throw PlannerError.storage("Назначение проекта не связано с активной командой.")
            }
            let targetRef:Int?
            switch assignment.targetKind {
            case .project:
                guard assignment.targetID == projectID else {
                    throw PlannerError.storage("Повреждено назначение руководителя проекта.")
                }
                targetRef = nil
            case .stage:
                guard let ref = stageRefByID[assignment.targetID] else {
                    throw PlannerError.storage("Назначение ссылается на неизвестный этап проекта.")
                }
                targetRef = ref
            case .task:
                guard let ref = taskRefByID[assignment.targetID] else {
                    throw PlannerError.storage("Назначение ссылается на неизвестную задачу проекта.")
                }
                targetRef = ref
            case .note:
                guard let ref = noteRefByID[assignment.targetID] else {
                    throw PlannerError.storage("Назначение ссылается на неизвестную заметку проекта.")
                }
                targetRef = ref
            }
            return PortableProjectTeamAssignment(
                target_kind:assignment.targetKind,target_ref:targetRef,
                member_ref:memberRef,responsibility:assignment.responsibility
            )
        }.sorted { lhs,rhs in
            func targetRank(_ value:TeamAssignmentTargetKind) -> Int {
                switch value {
                case .project: return 0
                case .stage: return 1
                case .task: return 2
                case .note: return 3
                }
            }
            func responsibilityRank(_ value:TeamResponsibilityKind) -> Int {
                switch value {
                case .projectOwner: return 0
                case .stageOwner: return 1
                case .primaryAssignee: return 2
                case .collaborator: return 3
                case .watcher: return 4
                case .noteOwner: return 5
                case .meetingParticipant: return 6
                }
            }
            let left = [targetRank(lhs.target_kind),lhs.target_ref ?? 0,
                        responsibilityRank(lhs.responsibility),lhs.member_ref]
            let right = [targetRank(rhs.target_kind),rhs.target_ref ?? 0,
                         responsibilityRank(rhs.responsibility),rhs.member_ref]
            return left.lexicographicallyPrecedes(right)
        }
        guard portableMembers.isEmpty == portableAssignments.isEmpty || !portableMembers.isEmpty else {
            throw PlannerError.storage("Назначения проекта не имеют активной команды.")
        }
        guard let scopeRow = try db.rows(
            "SELECT * FROM project_team_scopes WHERE project_id=? LIMIT 1",[.int(projectID)]
        ).first else {
            throw PlannerError.storage("Для проекта не найдено рабочее пространство.")
        }
        let scope = try decodedProjectTeamScope(scopeRow)
        guard membershipPairs.allSatisfy({ $0.0.workspaceID == scope.workspaceID }) else {
            throw PlannerError.storage("Команда проекта относится к разным рабочим пространствам.")
        }
        // `team != nil` is the v2 provenance marker even for an intentionally
        // empty team. `nil` remains reserved for legacy v1 archives whose text
        // responsibilities still need conversion during import.
        let team:PortableProjectTeam? = PortableProjectTeam(
            source_workspace_id:scope.workspaceID,members:portableMembers,
            assignments:portableAssignments
        )

        let orderedComments = try db.rows("""
        SELECT * FROM project_comments WHERE project_id=? ORDER BY created_at,rowid
        """,[.int(projectID)]).map { try decodedProjectComment($0,redactDeletedBody:false) }
        let commentRefByID = Dictionary(uniqueKeysWithValues:
            orderedComments.enumerated().map { ($0.element.id,$0.offset + 1) }
        )
        let materialRefByID = Dictionary(uniqueKeysWithValues:
            storedMaterials.enumerated().map { ($0.element.id,$0.offset + 1) }
        )
        let portableComments = try orderedComments.enumerated().map { index,comment in
            let taskRef = try comment.taskID.map { taskID -> Int in
                guard let ref = taskRefByID[taskID] else {
                    throw PlannerError.storage("Комментарий связан с неизвестной задачей проекта.")
                }
                return ref
            }
            func requiredRefs<Key:Hashable>(
                _ values:[Key],using mapping:[Key:Int],message:String
            ) throws -> [Int] {
                try values.map { value in
                    guard let ref = mapping[value] else { throw PlannerError.storage(message) }
                    return ref
                }
            }
            let parentRef = try comment.parentCommentID.map { id -> Int in
                guard let ref = commentRefByID[id] else {
                    throw PlannerError.storage("Ответ связан с неизвестным комментарием проекта.")
                }
                return ref
            }
            let authorRef = try comment.authorMemberID.map { id -> Int in
                guard let ref = memberRefByID[id] else {
                    throw PlannerError.storage("Автор комментария отсутствует в переносимой команде.")
                }
                return ref
            }
            return PortableProjectComment(
                ref:index + 1,task_ref:taskRef,
                parent_ref:parentRef,author_member_ref:authorRef,
                author_display_name:comment.authorDisplayName,body:comment.body,
                mentioned_member_refs:try requiredRefs(
                    comment.mentionedMemberIDs,using:memberRefByID,
                    message:"Упомянутый участник отсутствует в переносимой команде."
                ),
                member_link_refs:try requiredRefs(
                    comment.memberLinkIDs,using:memberRefByID,
                    message:"Связанный участник отсутствует в переносимой команде."
                ),
                task_link_refs:try requiredRefs(
                    comment.taskLinkIDs,using:taskRefByID,
                    message:"Комментарий ссылается на неизвестную задачу проекта."
                ),
                stage_link_refs:try requiredRefs(
                    comment.stageLinkIDs,using:stageRefByID,
                    message:"Комментарий ссылается на неизвестный этап проекта."
                ),
                material_link_refs:try requiredRefs(
                    comment.materialLinkIDs,using:materialRefByID,
                    message:"Комментарий ссылается на неизвестный материал проекта."
                ),
                created_at:comment.createdAt,updated_at:comment.updatedAt,
                edited_at:comment.editedAt,deleted_at:comment.deletedAt,
                version:comment.version
            )
        }

        let materials = storedMaterials.enumerated().map { index,material in
            PortableProjectMaterial(
                ref:index + 1,display_name:material.display_name,
                content_type:material.content_type,byte_size:material.byte_size,
                position:index,created_at:material.created_at,updated_at:material.updated_at
            )
        }
        let activityRows = try db.rows(
            "SELECT * FROM activity_log WHERE project_id=? ORDER BY occurred_at,rowid",
            [.int(projectID)]
        ).map(decodedActivityLogEntry)
        func portableChanges(_ entry:ActivityLogEntry) throws -> String {
            var result = entry.changedFields
            func mappedRef(_ value:String?,using map:[Int64:Int],prefix:String,
                           missing:String) -> String? {
                guard let value else { return nil }
                guard let id = Int64(value),let ref = map[id] else { return missing }
                return "\(prefix)-ref:\(ref)"
            }
            func rewrite(_ key:String,_ transform:(String?) -> String?) {
                guard let value = result[key] else { return }
                result[key] = ActivityFieldChange(
                    oldValue:transform(value.oldValue),newValue:transform(value.newValue)
                )
            }
            func projectValue(_ raw:String?) -> String? {
                guard let raw else { return nil }
                return raw == String(projectID) ? "this-project" : "[external-project]"
            }
            func memberValue(_ raw:String?) -> String? {
                guard let raw else { return nil }
                guard let id = TeamEntityID(storageValue:raw),let ref = memberRefByID[id] else {
                    return "[former-member]"
                }
                return "member-ref:\(ref)"
            }
            func mappedList(_ raw:String?,transform:(String?) -> String?) -> String? {
                guard let raw else { return nil }
                if raw.isEmpty { return "" }
                return raw.split(separator:",",omittingEmptySubsequences:false)
                    .compactMap { transform(String($0)) }.joined(separator:",")
            }
            for key in ["projectID","sourceProjectID","destinationProjectID"] {
                rewrite(key,projectValue)
            }
            for key in ["stageID","releaseID"] {
                rewrite(key) {
                    mappedRef($0,using:stageRefByID,prefix:"stage",
                              missing:"[external-or-deleted-stage]")
                }
            }
            rewrite("sprintID") {
                guard let raw = $0,let id = TeamEntityID(storageValue:raw),
                      let ref = sprintRefByID[id] else {
                    return $0 == nil ? nil : "[former-sprint]"
                }
                return "sprint-ref:\(ref)"
            }
            rewrite("taskID") {
                mappedRef($0,using:taskRefByID,prefix:"task",
                          missing:"[external-or-deleted-task]")
            }
            rewrite("parentID") {
                mappedRef($0,using:taskRefByID,prefix:"task",
                          missing:"[external-or-deleted-task]")
            }
            rewrite("predecessorIDs") {
                mappedList($0) {
                    mappedRef($0,using:taskRefByID,prefix:"task",
                              missing:"[external-or-deleted-task]")
                }
            }
            for key in ["primaryAssigneeID","assigneeID","destination","survivor"] {
                rewrite(key,memberValue)
            }
            for key in ["memberIDs","collaboratorIDs","watcherIDs"] {
                rewrite(key) { mappedList($0,transform:memberValue) }
            }
            // Future ID-bearing fields must not silently export local primary
            // keys or UUIDs. Unknown identifiers are retained only as a safe
            // tombstone until the portable format explicitly learns them.
            let knownIDKeys:Set<String> = [
                "projectID","sourceProjectID","destinationProjectID","stageID",
                "releaseID","sprintID","taskID","parentID","predecessorIDs",
                "primaryAssigneeID","assigneeID","destination","survivor",
                "memberIDs","collaboratorIDs","watcherIDs"
            ]
            for (key,value) in result where !knownIDKeys.contains(key) {
                let isIdentifierKey = activityFieldKeyLooksLikeIdentifier(key)
                func redact(_ raw:String?) -> String? {
                    guard let raw else { return nil }
                    if isIdentifierKey || TeamEntityID(storageValue:raw) != nil {
                        return "[non-portable-identifier]"
                    }
                    return raw
                }
                result[key] = ActivityFieldChange(
                    oldValue:redact(value.oldValue),newValue:redact(value.newValue)
                )
            }
            return try canonicalActivityChanges(result)
        }
        let normalizedActivity = try activityRows.map {
            event -> (event:ActivityLogEntry,entityRef:Int?,relatedRef:Int?,entityKey:String?,
                      changes:String) in
            var entityRef:Int?,relatedRef:Int?,entityKey:String?
            switch event.entityKind {
            case .project,.stageCollection,.noteCollection,.materialCollection:
                break
            case .stage:
                entityRef = event.entityID.flatMap(Int64.init).flatMap { stageRefByID[$0] }
                if entityRef == nil { entityKey = "deleted" }
            case .task:
                entityRef = event.entityID.flatMap(Int64.init).flatMap { taskRefByID[$0] }
                if entityRef == nil { entityKey = "deleted" }
            case .taskDependency:
                let pair = event.entityID?.split(
                    separator:":",omittingEmptySubsequences:false
                ).map(String.init) ?? []
                if pair.count == 2 {
                    entityRef = Int64(pair[0]).flatMap { taskRefByID[$0] }
                    relatedRef = Int64(pair[1]).flatMap { taskRefByID[$0] }
                }
                if entityRef == relatedRef,entityRef != nil {
                    // A current store cannot create this relation, but a
                    // recovered historical event must still be exportable
                    // without turning it into a valid live self-dependency.
                    entityRef = nil; relatedRef = nil
                }
                switch (entityRef,relatedRef) {
                case (.some,.some): break
                case (nil,.some):
                    entityKey = PortableActivityDependencyTombstone.entityDeleted.rawValue
                case (.some,nil):
                    entityKey = PortableActivityDependencyTombstone.relatedDeleted.rawValue
                case (nil,nil):
                    entityKey = PortableActivityDependencyTombstone.bothDeleted.rawValue
                }
            case .note:
                entityRef = event.entityID.flatMap(Int64.init).flatMap { noteRefByID[$0] }
                if entityRef == nil { entityKey = "deleted" }
            case .material:
                entityRef = event.entityID.flatMap(Int64.init).flatMap { materialRefByID[$0] }
                if entityRef == nil { entityKey = "deleted" }
            case .projectMember:
                entityRef = event.entityID.flatMap(TeamEntityID.init(storageValue:))
                    .flatMap { memberRefByID[$0] }
                if entityRef == nil { entityKey = "former-member" }
            case .sprint:
                entityRef = event.entityID.flatMap(TeamEntityID.init(storageValue:))
                    .flatMap { sprintRefByID[$0] }
                if entityRef == nil { entityKey = "deleted" }
            case .comment:
                entityRef = event.entityID.flatMap(TeamEntityID.init(storageValue:))
                    .flatMap { commentRefByID[$0] }
                if entityRef == nil { entityKey = "deleted" }
            case .dayPlan:
                entityKey = event.entityID
            case .workspace,.teamMember,.release,.message,.draft:
                entityKey = "historical"
            }
            return (event,entityRef,relatedRef,entityKey,try portableChanges(event))
        }
        // Correlation refs are an archive-local identity space. Build it only
        // from the final normalized event set so no ref can point at a group
        // removed by future export filtering.
        var correlationRefByID:[TeamEntityID:Int] = [:]
        for correlation in normalizedActivity.compactMap({ $0.event.correlationID }) {
            if correlationRefByID[correlation] == nil {
                correlationRefByID[correlation] = correlationRefByID.count + 1
            }
        }
        let activity = normalizedActivity.enumerated().map { index,normalized in
            let event = normalized.event
            return PortableProjectActivityEvent(
                ref:index + 1,actor_member_ref:event.actorMemberID.flatMap { memberRefByID[$0] },
                actor_display_name:event.actorDisplayName,actor_kind:event.actorKind,
                authorization_action:event.authorizationAction,entity_kind:event.entityKind,
                entity_ref:normalized.entityRef,related_entity_ref:normalized.relatedRef,
                entity_key:normalized.entityKey,
                action:event.action,source:event.source,occurred_at:event.occurredAt,
                changed_fields_json:normalized.changes,
                correlation_ref:event.correlationID.flatMap { correlationRefByID[$0] }
            )
        }
        let record = try PortableProjectRecord(
            project:PortableProject(
                input:planning.project.input,created_at:planning.project.created_at,
                updated_at:planning.project.updated_at
            ),
            stages:stages,tasks:tasks,dependencies:dependencies,
            notes:notes,materials:materials,comments:portableComments,
            sprints:portableSprints,sprint_assignments:portableSprintAssignments,
            team:team,activity:activity
        ).validated()
        return PortableProjectExport(record:record,sourceMaterials:storedMaterials)
    }
    /// Builds a project-scoped snapshot under one SQLite read transaction.
    /// Material bytes and security-scoped bookmark data remain App concerns.
    public func portableProjectRecord(projectID:Int64) throws -> PortableProjectRecord {
        try validID(projectID)
        return try locked {
            // A portable record contains recoverable history, including the
            // original body of soft-deleted comments. Treat exporting it as
            // project duplication/data extraction rather than a read-only
            // screen operation so a viewer cannot recover deleted content.
            try requireAuthorizationUnlocked(.duplicateProject,projectID:projectID)
            return try db.readTransaction { try portableProjectExportUnlocked(projectID:projectID).record }
        }
    }
    /// Returns the safe manifest record and its local material handles from
    /// the same SQLite snapshot, preventing a metadata/bookmark race.
    public func portableProjectExport(projectID:Int64) throws -> PortableProjectExport {
        try validID(projectID)
        return try locked {
            try requireAuthorizationUnlocked(.duplicateProject,projectID:projectID)
            return try db.readTransaction { try portableProjectExportUnlocked(projectID:projectID) }
        }
    }
    /// Creates an independent, editable project from a consistent snapshot of
    /// the source. Relationships are remapped to fresh identifiers while file
    /// bookmarks continue to reference the same user-owned material files.
    /// The source project (including an archived source) is never modified.
    @discardableResult public func duplicateProject(
        projectID:Int64,proposedName:String? = nil
    ) throws -> PortableProjectImportResult {
        try locked {
        try requireAuthorizationUnlocked(.duplicateProject,projectID:projectID)
        let export = try portableProjectExport(projectID:projectID)
        guard export.record.materials.count == export.sourceMaterials.count else {
            throw PlannerError.storage("Не удалось сопоставить материалы копируемого проекта.")
        }
        let materialInputs = Dictionary(uniqueKeysWithValues:
            zip(export.record.materials,export.sourceMaterials).map { metadata,material in
                (metadata.ref,material.input)
            }
        )
        let requestedName = proposedName ?? defaultProjectCopyName(export.record.project.input.name)
        var record = export.record
        // Duplication creates a new project identity rather than replaying the
        // source's evidence trail. Explicit portable import, by contrast,
        // transports the history as required by archive format v3.
        record.activity = []
        let stamp = PlannerClock.now()
        record.project.created_at = stamp
        record.project.updated_at = stamp
        record.comments = record.comments?.map { value in
            var copy = value
            copy.created_at = stamp
            copy.updated_at = stamp
            copy.edited_at = value.edited_at == nil ? nil : stamp
            copy.deleted_at = value.deleted_at == nil ? nil : stamp
            copy.version = 1
            return copy
        }
        record.sprints = record.sprints?.map { value in
            var copy = value
            copy.created_at = stamp
            copy.updated_at = stamp
            copy.version = 1
            return copy
        }
        record.sprint_assignments = record.sprint_assignments?.map { value in
            var copy = value
            copy.created_at = stamp
            copy.updated_at = stamp
            return copy
        }
        let localTeamResolution:PortableProjectTeamImportResolution?
        if let team = record.team,!team.members.isEmpty {
            guard let workspaceID = team.source_workspace_id else {
                throw PlannerError.storage("Локальная копия проекта потеряла рабочее пространство команды.")
            }
            let choices = try Dictionary(uniqueKeysWithValues:team.members.map { member in
                guard let memberID = member.source_member_id else {
                    throw PlannerError.storage("Локальная копия проекта потеряла UUID участника.")
                }
                return (member.ref,PortableProjectTeamMemberImportChoice.existing(memberID))
            })
            localTeamResolution = PortableProjectTeamImportResolution(
                destination_workspace_id:workspaceID,member_choices:choices
            )
        } else {
            localTeamResolution = nil
        }
        duplicateImportSourceProjectID = projectID
        defer { duplicateImportSourceProjectID = nil }
        return try importPortableProject(
            record,materialInputs:materialInputs,proposedName:requestedName,
            teamResolution:localTeamResolution
        )
        }
    }
    private func defaultProjectCopyName(_ original:String) -> String {
        let suffix = " — копия"
        var stem = original
        while stem.unicodeScalars.count + suffix.unicodeScalars.count > 60,!stem.isEmpty {
            stem.removeLast()
        }
        return stem + suffix
    }
    private func uniquePortableProjectName(_ proposed:String) throws -> String {
        let base = try Validation.text(proposed,name:"Проект",limit:60,required:true)
        if try !projectNameExists(base) { return base }
        for number in 2...100_000 {
            let suffix = " (\(number))"
            var stem = base
            while stem.unicodeScalars.count + suffix.unicodeScalars.count > 60,!stem.isEmpty {
                stem.removeLast()
            }
            let candidate = stem + suffix
            if try !projectNameExists(candidate) { return candidate }
        }
        throw PlannerError.invalid("Не удалось подобрать свободное название импортируемого проекта.")
    }
    /// Imports a validated portable record as an entirely new project. All
    /// local references receive fresh SQLite identifiers within one write
    /// transaction; global messages, plans and events are never imported.
    @discardableResult public func importPortableProject(
        _ proposedRecord:PortableProjectRecord,
        materialInputs proposedMaterialInputs:[Int:ProjectMaterialInput],
        proposedName:String? = nil,
        teamResolution proposedTeamResolution:PortableProjectTeamImportResolution? = nil
    ) throws -> PortableProjectImportResult {
        let record = try proposedRecord.validated()
        if let resolution = proposedTeamResolution {
            guard let team = record.team,
                  Set(resolution.member_choices.keys) == Set(team.members.map(\.ref)) else {
                throw PlannerError.invalid(
                    "Решение по участникам не совпадает с командой импортируемого проекта."
                )
            }
        }
        guard Set(proposedMaterialInputs.keys) == Set(record.materials.map(\.ref)) else {
            throw PlannerError.invalid("Количество подготовленных файлов не совпадает с архивом проекта.")
        }
        let materialInputs = try record.materials.map { metadata -> ProjectMaterialInput in
            guard let input = proposedMaterialInputs[metadata.ref] else {
                throw PlannerError.invalid("Для материала проекта не подготовлен локальный файл.")
            }
            return try input.validated()
        }
        var materialIdentities:Set<String> = []
        for (metadata,input) in zip(record.materials,materialInputs) {
            guard metadata.display_name == input.display_name,
                  metadata.content_type == input.content_type,
                  metadata.byte_size == input.byte_size else {
                throw PlannerError.invalid("Подготовленный файл не совпадает с описанием архива проекта.")
            }
            guard materialIdentities.insert(input.file_identity).inserted else {
                throw PlannerError.invalid("Архив проекта содержит повторяющиеся файлы.")
            }
        }
        let requestedName = try proposedName.map {
            try Validation.text($0,name:"Проект",limit:60,required:true)
        } ?? record.project.input.name

        return try locked { try db.transaction {
            let duplicateSourceID = duplicateImportSourceProjectID
            if let duplicateSourceID {
                try requireAuthorizationUnlocked(.duplicateProject,projectID:duplicateSourceID)
            } else {
                try requireAuthorizationUnlocked(.createProject)
            }
            var destinationWorkspaceID:TeamEntityID?
            var existingTeamMemberIDsByRef:[Int:TeamEntityID] = [:]
            var newTeamMemberRefs:Set<Int> = []
            if let team = record.team {
                let choices:[Int:PortableProjectTeamMemberImportChoice]
                if let resolution = proposedTeamResolution {
                    destinationWorkspaceID = resolution.destination_workspace_id
                    choices = resolution.member_choices
                } else if team.members.isEmpty {
                    if let sourceWorkspaceID = team.source_workspace_id,
                       let row = try db.rows(
                        "SELECT * FROM team_workspaces WHERE id=? LIMIT 1",
                        [.text(sourceWorkspaceID.storageValue)]
                       ).first,!(try decodedTeamWorkspace(row)).metadata.isArchived {
                        destinationWorkspaceID = sourceWorkspaceID
                    } else {
                        destinationWorkspaceID = try defaultWorkspaceIDUnlocked()
                    }
                    choices = [:]
                } else {
                    throw PlannerError.invalid(
                        "Для команды проекта требуется явное сопоставление участников по UUID."
                    )
                }

                guard let workspaceID = destinationWorkspaceID,
                      let workspaceRow = try db.rows(
                        "SELECT * FROM team_workspaces WHERE id=? LIMIT 1",
                        [.text(workspaceID.storageValue)]
                      ).first,!(try decodedTeamWorkspace(workspaceRow)).metadata.isArchived else {
                    throw PlannerError.invalid("Рабочее пространство для импорта недоступно.")
                }
                guard Set(choices.keys) == Set(team.members.map(\.ref)) else {
                    throw PlannerError.invalid(
                        "Для каждого участника команды требуется решение по импорту."
                    )
                }
                var selectedExistingIDs:Set<TeamEntityID> = []
                for member in team.members {
                    guard let choice = choices[member.ref] else {
                        throw PlannerError.invalid(
                            "Для каждого участника команды требуется решение по импорту."
                        )
                    }
                    switch choice {
                    case .existing(let memberID):
                        guard selectedExistingIDs.insert(memberID).inserted,
                              let row = try teamMemberRow(memberID) else {
                            throw PlannerError.invalid(
                                "Сопоставление участников команды содержит повтор или неизвестный UUID."
                            )
                        }
                        let localMember = try decodedTeamMember(row)
                        guard localMember.workspaceID == workspaceID,
                              member.is_former_member == true || localMember.isActive else {
                            throw PlannerError.invalid(
                                "Сопоставленный участник недоступен в выбранном рабочем пространстве."
                            )
                        }
                        existingTeamMemberIDsByRef[member.ref] = memberID
                    case .createNew:
                        newTeamMemberRefs.insert(member.ref)
                    }
                }
            } else if proposedTeamResolution != nil {
                throw PlannerError.invalid("Архив проекта не содержит команды для сопоставления.")
            }

            let importedName = try uniquePortableProjectName(requestedName)
            var projectInput = record.project.input
            projectInput.name = importedName
            projectInput = try projectInput.validated()
            try db.run("INSERT INTO projects(name,created_at,updated_at) VALUES(?,?,?)",[
                .text(importedName),.text(record.project.created_at),.text(record.project.updated_at)
            ])
            let projectID = db.lastID
            try writeProjectDetails(
                projectID:projectID,input:projectInput,stamp:record.project.updated_at
            )
            try recoveryCheckpointForTesting?("portableImport.afterProject")

            var stageIDByRef:[Int:Int64] = [:]
            for stage in record.stages {
                try db.run("""
                INSERT INTO project_stages(project_id,name,position,created_at,updated_at)
                VALUES(?,?,?,?,?)
                """,[
                    .int(projectID),.text(stage.input.name),.int(Int64(stage.position)),
                    .text(stage.created_at),.text(stage.updated_at)
                ])
                let stageID = db.lastID
                stageIDByRef[stage.ref] = stageID
                try writeProjectStageDetails(
                    stageID:stageID,input:stage.input,stamp:stage.updated_at
                )
                try writeProjectStageControls(
                    stageID:stageID,input:stage.input,stamp:stage.updated_at
                )
            }

            var taskIDByRef:[Int:Int64] = [:]
            for task in record.tasks {
                var taskInput = task.input
                taskInput.project = importedName
                taskInput = try taskInput.validated()
                try db.run("""
                INSERT INTO tasks(
                  title,project,result,minutes,priority,due_date,status,
                  created_at,updated_at,completed_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?)
                """,[
                    .text(taskInput.title),.text(importedName),.text(taskInput.result),
                    .int(Int64(taskInput.minutes)),.int(Int64(taskInput.priority)),
                    .text(taskInput.due_date),.text(task.status.rawValue),
                    .text(task.created_at),.text(task.updated_at),
                    task.completed_at.map(SQLValue.text) ?? .null
                ])
                taskIDByRef[task.ref] = db.lastID
            }
            for task in record.tasks where task.parent_ref != nil {
                guard let taskID = taskIDByRef[task.ref],let parentRef = task.parent_ref,
                      let parentID = taskIDByRef[parentRef],let position = task.subtask_position else {
                    throw PlannerError.storage("Не удалось восстановить иерархию задач проекта.")
                }
                try db.run("""
                INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(?,?,?)
                """,[.int(taskID),.int(parentID),.int(Int64(position))])
            }
            var sprintIDByRef:[Int:TeamEntityID] = [:]
            for sprint in record.sprints ?? [] {
                let sprintID = TeamEntityID()
                sprintIDByRef[sprint.ref] = sprintID
                try db.run("""
                INSERT INTO project_sprints(
                  id,project_id,name,goal,state,archived_previous_state,start_date,end_date,position,
                  created_at,updated_at,version
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                """,[
                    .text(sprintID.storageValue),.int(projectID),.text(sprint.input.name),
                    .text(sprint.input.goal),.text(sprint.input.state.rawValue),
                    sprint.archived_previous_state.map { .text($0.rawValue) } ?? .null,
                    .text(sprint.input.startDate),.text(sprint.input.endDate),
                    .int(Int64(sprint.position)),.text(sprint.created_at),
                    .text(sprint.updated_at),.int(sprint.version)
                ])
            }
            for assignment in record.sprint_assignments ?? [] {
                guard let taskID = taskIDByRef[assignment.task_ref],
                      let sprintID = sprintIDByRef[assignment.sprint_ref] else {
                    throw PlannerError.storage("Не удалось восстановить назначение задачи в спринт.")
                }
                try db.run("""
                INSERT INTO task_sprint_assignments(task_id,sprint_id,created_at,updated_at)
                VALUES(?,?,?,?)
                """,[
                    .int(taskID),.text(sprintID.storageValue),
                    .text(assignment.created_at),.text(assignment.updated_at)
                ])
            }
            for task in record.tasks {
                guard let taskID = taskIDByRef[task.ref] else {
                    throw PlannerError.storage("Не удалось восстановить задачу проекта.")
                }
                let taskPlanning = task.planning
                let stageID = try taskPlanning.stage_ref.map { ref -> Int64 in
                    guard let id = stageIDByRef[ref] else {
                        throw PlannerError.storage("Не удалось восстановить этап задачи проекта.")
                    }
                    return id
                }
                let created = taskPlanning.created_at.isEmpty
                    ? task.created_at : taskPlanning.created_at
                let updated = taskPlanning.updated_at.isEmpty
                    ? task.updated_at : taskPlanning.updated_at
                if stageID != nil || !taskPlanning.start_date.isEmpty ||
                   !taskPlanning.manual_block_reason.isEmpty {
                    try db.run("""
                    INSERT INTO task_planning(
                      task_id,stage_id,start_date,manual_block_reason,created_at,updated_at
                    ) VALUES(?,?,?,?,?,?)
                    """,[
                        .int(taskID),stageID.map(SQLValue.int) ?? .null,
                        .text(taskPlanning.start_date),.text(taskPlanning.manual_block_reason),
                        .text(created),.text(updated)
                    ])
                }
                let details = taskPlanning.details
                let hasDetails = details.kind != .task || details.state != .automatic ||
                    !details.assignee.isEmpty || details.story_points != 0 ||
                    !details.labels.isEmpty || !details.description.isEmpty ||
                    details.schedule_mode != .automatic
                if hasDetails {
                    try db.run("""
                    INSERT INTO task_planning_details(
                      task_id,kind,state,assignee,story_points,labels_json,description,
                      schedule_mode,created_at,updated_at
                    ) VALUES(?,?,?,?,?,?,?,?,?,?)
                    """,[
                        .int(taskID),.text(details.kind.rawValue),.text(details.state.rawValue),
                        .text(details.assignee),.int(Int64(details.story_points)),
                        .text(try json(details.labels)),.text(details.description),
                        .text(details.schedule_mode.rawValue),.text(created),.text(updated)
                    ])
                }
            }
            for dependency in record.dependencies {
                guard let taskID = taskIDByRef[dependency.task_ref],
                      let predecessorID = taskIDByRef[dependency.predecessor_ref] else {
                    throw PlannerError.storage("Не удалось восстановить зависимости задач проекта.")
                }
                try db.run("""
                INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at)
                VALUES(?,?,?)
                """,[.int(taskID),.int(predecessorID),.text(dependency.created_at)])
            }

            var noteIDByRef:[Int:Int64] = [:]
            for note in record.notes {
                var input = note.input
                input.stage_id = try note.stage_ref.map { ref -> Int64 in
                    guard let id = stageIDByRef[ref] else {
                        throw PlannerError.storage("Не удалось восстановить этап заметки проекта.")
                    }
                    return id
                }
                input = try input.validated()
                try db.run("""
                INSERT INTO project_notes(
                  project_id,stage_id,title,body,kind,is_pinned,position,created_at,updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?)
                """,[
                    .int(projectID),input.stage_id.map(SQLValue.int) ?? .null,
                    .text(input.title),.text(input.body),.text(input.kind.rawValue),
                    .int(input.is_pinned ? 1 : 0),.int(Int64(note.position)),
                    .text(note.created_at),.text(note.updated_at)
                ])
                let noteID = db.lastID
                noteIDByRef[note.ref] = noteID
                try replaceProjectNoteDetails(noteID:noteID,input:input,stamp:note.updated_at)
                if input.status == .archived {
                    let restoreStatus = note.archive_previous_status ??
                        (input.body.isEmpty ? .draft : .active)
                    let archivedAt = note.archived_at ?? note.updated_at
                    try db.run("""
                    INSERT INTO project_note_archive_states(note_id,previous_status,archived_at)
                    VALUES(?,?,?)
                    """,[.int(noteID),.text(restoreStatus.rawValue),.text(archivedAt)])
                }
            }

            var importedTeamMemberIDsByRef = existingTeamMemberIDsByRef
            let teamStamp = PlannerClock.now()
            if let team = record.team {
                let workspaceID = try destinationWorkspaceID ?? defaultWorkspaceIDUnlocked()
                _ = try ensureProjectTeamScopeUnlocked(
                    projectID:projectID,workspaceID:workspaceID,stamp:teamStamp
                )
                for member in team.members where newTeamMemberRefs.contains(member.ref) {
                    let input = try TeamMemberInput(
                        displayName:member.display_name,accent:member.accent
                    ).validated()
                    let memberID = TeamEntityID()
                    try db.run("""
                    INSERT INTO team_members(
                      id,workspace_id,display_name,job_title,email,phone,contact_note,
                      accent,avatar_data,created_at,updated_at,version,archived_at
                    ) VALUES(?,?,?,?,?,?,?,?,?,?,?,1,?)
                    """,[
                        .text(memberID.storageValue),.text(workspaceID.storageValue),
                        .text(input.displayName),.text(input.jobTitle),.text(input.email),
                        .text(input.phone),.text(input.contactNote),.text(input.accent.rawValue),
                        .null,.text(teamStamp),.text(teamStamp),
                        member.is_former_member == true ? .text(teamStamp) : .null
                    ])
                    importedTeamMemberIDsByRef[member.ref] = memberID
                }
                guard Set(importedTeamMemberIDsByRef.keys) == Set(team.members.map(\.ref)),
                      Set(importedTeamMemberIDsByRef.values).count == team.members.count else {
                    throw PlannerError.storage("Не удалось однозначно сопоставить команду проекта.")
                }
                for member in team.members {
                    guard let memberID = importedTeamMemberIDsByRef[member.ref] else {
                        throw PlannerError.storage("Не удалось восстановить участника проекта.")
                    }
                    if member.is_former_member == true {
                        try db.run("""
                        INSERT INTO project_memberships(
                          id,workspace_id,project_id,member_id,role,
                          created_at,updated_at,version,archived_at
                        ) VALUES(?,?,?,?,?,?,?,1,?)
                        """,[
                            .text(TeamEntityID().storageValue),.text(workspaceID.storageValue),
                            .int(projectID),.text(memberID.storageValue),
                            .text(ProjectMembershipRole.viewer.rawValue),
                            .text(teamStamp),.text(teamStamp),.text(teamStamp)
                        ])
                    } else {
                        _ = try writeMembershipUnlocked(
                            projectID:projectID,memberID:memberID,
                            role:member.source_role,stamp:teamStamp
                        )
                    }
                }
                for assignment in team.assignments {
                    guard let memberID = importedTeamMemberIDsByRef[assignment.member_ref] else {
                        throw PlannerError.storage("Не удалось восстановить назначение команды.")
                    }
                    let targetID:Int64
                    switch assignment.target_kind {
                    case .project:
                        targetID = projectID
                    case .stage:
                        guard let ref = assignment.target_ref,
                              let id = stageIDByRef[ref] else {
                            throw PlannerError.storage("Не удалось восстановить владельца этапа.")
                        }
                        targetID = id
                    case .task:
                        guard let ref = assignment.target_ref,
                              let id = taskIDByRef[ref] else {
                            throw PlannerError.storage("Не удалось восстановить команду задачи.")
                        }
                        targetID = id
                    case .note:
                        guard let ref = assignment.target_ref,
                              let id = noteIDByRef[ref] else {
                            throw PlannerError.storage("Не удалось восстановить участников заметки.")
                        }
                        targetID = id
                    }
                    _ = try upsertTeamAssignmentUnlocked(
                        projectID:projectID,targetKind:assignment.target_kind,targetID:targetID,
                        memberID:memberID,responsibility:assignment.responsibility,
                        stamp:teamStamp,clearLegacyText:false
                    )
                }
            } else {
                _ = try ensureProjectTeamScopeUnlocked(
                    projectID:projectID,stamp:record.project.updated_at
                )
                guard let databaseID = try db.rows(
                    "SELECT value FROM app_metadata WHERE key='database_id' LIMIT 1"
                ).first?["value"] as? String,isValidDatabaseID(databaseID) else {
                    throw PlannerError.storage("Не удалось определить идентификатор базы импорта.")
                }
                try db.migrateLegacyTeamResponsibilitiesToV12(
                    identityNamespace:"\(databaseID):portable-legacy:\(projectID)",
                    projectID:projectID
                )
            }

            for (metadata,input) in zip(record.materials,materialInputs) {
                try db.run("""
                INSERT INTO project_materials(
                  project_id,display_name,content_type,byte_size,bookmark_data,last_known_path,
                  file_identity,position,created_at,updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?)
                """,[
                    .int(projectID),.text(metadata.display_name),.text(metadata.content_type),
                    .int(metadata.byte_size),.blob(input.bookmark_data),
                    .text(input.last_known_path),.text(input.file_identity),
                    .int(Int64(metadata.position)),.text(metadata.created_at),
                    .text(metadata.updated_at)
                ])
            }
            let importedMaterialIDs = try db.rows(
                "SELECT id FROM project_materials WHERE project_id=? ORDER BY position,id",
                [.int(projectID)]
            ).compactMap { $0["id"] as? Int64 }
            let materialIDByRef = Dictionary(uniqueKeysWithValues:
                importedMaterialIDs.enumerated().map { ($0.offset + 1,$0.element) }
            )
            let portableComments = record.comments ?? []
            let commentIDByRef = Dictionary(uniqueKeysWithValues:
                portableComments.map { ($0.ref,TeamEntityID()) }
            )
            for comment in portableComments {
                guard let commentID = commentIDByRef[comment.ref] else {
                    throw PlannerError.storage("Не удалось создать идентификатор комментария.")
                }
                let taskID = try comment.task_ref.map { ref -> Int64 in
                    guard let value = taskIDByRef[ref] else {
                        throw PlannerError.storage("Не удалось восстановить задачу комментария.")
                    }
                    return value
                }
                let authorID = comment.author_member_ref.flatMap { importedTeamMemberIDsByRef[$0] }
                func mappedMembers(_ refs:[Int]?) throws -> [String] {
                    try (refs ?? []).map { ref in
                        guard let id = importedTeamMemberIDsByRef[ref] else {
                            throw PlannerError.storage("Не удалось восстановить ссылку на участника.")
                        }
                        return id.storageValue
                    }
                }
                func mappedIDs(_ refs:[Int]?,map:[Int:Int64],name:String) throws -> [Int64] {
                    try (refs ?? []).map { ref in
                        guard let id = map[ref] else {
                            throw PlannerError.storage("Не удалось восстановить ссылку на \(name).")
                        }
                        return id
                    }
                }
                try db.run("""
                INSERT INTO project_comments(
                  id,project_id,task_id,parent_comment_id,author_member_id,author_display_name,
                  body,mentions_json,member_links_json,task_links_json,stage_links_json,
                  material_links_json,created_at,updated_at,edited_at,deleted_at,version
                ) VALUES(?,?,?,NULL,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,[
                    .text(commentID.storageValue),.int(projectID),taskID.map(SQLValue.int) ?? .null,
                    authorID.map { .text($0.storageValue) } ?? .null,
                    .text(comment.author_display_name),.text(comment.body),
                    .text(try encodedCommentArray(try mappedMembers(comment.mentioned_member_refs))),
                    .text(try encodedCommentArray(try mappedMembers(comment.member_link_refs))),
                    .text(try encodedCommentArray(try mappedIDs(
                        comment.task_link_refs,map:taskIDByRef,name:"задачу"
                    ))),
                    .text(try encodedCommentArray(try mappedIDs(
                        comment.stage_link_refs,map:stageIDByRef,name:"этап"
                    ))),
                    .text(try encodedCommentArray(try mappedIDs(
                        comment.material_link_refs,map:materialIDByRef,name:"материал"
                    ))),
                    .text(comment.created_at),.text(comment.updated_at),
                    comment.edited_at.map(SQLValue.text) ?? .null,
                    comment.deleted_at.map(SQLValue.text) ?? .null,.int(comment.version)
                ])
            }
            for comment in portableComments where comment.parent_ref != nil {
                guard let commentID = commentIDByRef[comment.ref],
                      let parentRef = comment.parent_ref,
                      let parentID = commentIDByRef[parentRef] else {
                    throw PlannerError.storage("Не удалось восстановить цепочку ответов.")
                }
                try db.run(
                    "UPDATE project_comments SET parent_comment_id=? WHERE id=?",
                    [.text(parentID.storageValue),.text(commentID.storageValue)]
                )
            }
            if let portableActivity = record.activity {
                let correlationIDs = Dictionary(uniqueKeysWithValues:Set(
                    portableActivity.compactMap(\.correlation_ref)
                ).map { ($0,TeamEntityID()) })
                let activityWorkspaceID = try destinationWorkspaceID ?? defaultWorkspaceIDUnlocked()
                func importedChanges(_ json:String) throws -> String {
                    let decoder = JSONDecoder()
                    guard var changes = try? decoder.decode(
                        [String:ActivityFieldChange].self,from:Data(json.utf8)
                    ) else { throw PlannerError.storage("Не удалось восстановить изменения активности.") }
                    func rewrite(_ raw:String?) -> String? {
                        guard let raw else { return nil }
                        if raw == "this-project" { return String(projectID) }
                        if raw.hasPrefix("stage-ref:"),
                           let ref = Int(raw.dropFirst("stage-ref:".count)),
                           let id = stageIDByRef[ref] { return String(id) }
                        if raw.hasPrefix("task-ref:"),
                           let ref = Int(raw.dropFirst("task-ref:".count)),
                           let id = taskIDByRef[ref] { return String(id) }
                        if raw.hasPrefix("sprint-ref:"),
                           let ref = Int(raw.dropFirst("sprint-ref:".count)),
                           let id = sprintIDByRef[ref] { return id.storageValue }
                        if raw.hasPrefix("member-ref:"),
                           let ref = Int(raw.dropFirst("member-ref:".count)),
                           let id = importedTeamMemberIDsByRef[ref] { return id.storageValue }
                        if raw.contains(",") {
                            return raw.split(separator:",",omittingEmptySubsequences:false)
                                .map { rewrite(String($0)) ?? "" }.joined(separator:",")
                        }
                        return raw
                    }
                    for key in changes.keys {
                        guard let value = changes[key] else { continue }
                        changes[key] = ActivityFieldChange(
                            oldValue:rewrite(value.oldValue),newValue:rewrite(value.newValue)
                        )
                    }
                    return try canonicalActivityChanges(changes)
                }
                for event in portableActivity {
                    let entityID:String?
                    switch event.entity_kind {
                    case .project,.stageCollection,.noteCollection,.materialCollection:
                        entityID = String(projectID)
                    case .stage:
                        entityID = event.entity_ref.flatMap { stageIDByRef[$0] }.map(String.init)
                            ?? event.entity_key
                    case .task:
                        entityID = event.entity_ref.flatMap { taskIDByRef[$0] }.map(String.init)
                            ?? event.entity_key
                    case .taskDependency:
                        let marker = event.entity_key.flatMap(
                            PortableActivityDependencyTombstone.init(rawValue:)
                        )
                        let first = event.entity_ref.flatMap { taskIDByRef[$0] }.map(String.init)
                        let second = event.related_entity_ref.flatMap { taskIDByRef[$0] }.map(String.init)
                        switch marker {
                        case nil:
                            guard first != nil,second != nil else {
                                throw PlannerError.storage(
                                    "Не удалось восстановить историю зависимости задач."
                                )
                            }
                        case .entityDeleted:
                            guard first == nil,second != nil else {
                                throw PlannerError.storage(
                                    "Повреждён маркер удалённой задачи в истории зависимости."
                                )
                            }
                        case .relatedDeleted:
                            guard first != nil,second == nil else {
                                throw PlannerError.storage(
                                    "Повреждён маркер удалённой задачи в истории зависимости."
                                )
                            }
                        case .bothDeleted:
                            guard first == nil,second == nil else {
                                throw PlannerError.storage(
                                    "Повреждён маркер удалённых задач в истории зависимости."
                                )
                            }
                        }
                        entityID = "\(first ?? "deleted-task"):\(second ?? "deleted-task")"
                    case .note:
                        entityID = event.entity_ref.flatMap { noteIDByRef[$0] }.map(String.init)
                            ?? event.entity_key
                    case .material:
                        entityID = event.entity_ref.flatMap { materialIDByRef[$0] }.map(String.init)
                            ?? event.entity_key
                    case .projectMember:
                        entityID = event.entity_ref.flatMap { importedTeamMemberIDsByRef[$0] }?
                            .storageValue ?? event.entity_key
                    case .sprint:
                        entityID = event.entity_ref.flatMap { sprintIDByRef[$0] }?
                            .storageValue ?? event.entity_key
                    case .comment:
                        entityID = event.entity_ref.flatMap { commentIDByRef[$0] }?
                            .storageValue ?? event.entity_key
                    case .dayPlan:
                        entityID = event.entity_key
                    case .workspace,.teamMember,.release,.message,.draft:
                        entityID = event.entity_key
                    }
                    let mappedActorID = event.actor_member_ref.flatMap {
                        importedTeamMemberIDsByRef[$0]
                    }
                    guard event.actor_kind != .member || mappedActorID != nil else {
                        throw PlannerError.storage(
                            "Не удалось восстановить участника — автора события активности."
                        )
                    }
                    let actorKind = event.actor_kind
                    try db.run("""
                    INSERT INTO activity_log(
                      id,workspace_id,project_id,actor_member_id,actor_display_name,actor_kind,
                      authorization_action,entity_kind,entity_id,activity_action,source,
                      occurred_at,changed_fields_json,correlation_id
                    ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """,[
                        .text(TeamEntityID().storageValue),
                        .text(activityWorkspaceID.storageValue),
                        .int(projectID),mappedActorID.map { .text($0.storageValue) } ?? .null,
                        .text(event.actor_display_name),.text(actorKind.rawValue),
                        .text(event.authorization_action.rawValue),.text(event.entity_kind.rawValue),
                        entityID.map(SQLValue.text) ?? .null,.text(event.action.rawValue),
                        .text(event.source.rawValue),.text(event.occurred_at),
                        .text(try importedChanges(event.changed_fields_json)),
                        event.correlation_ref.flatMap { correlationIDs[$0] }
                            .map { .text($0.storageValue) } ?? .null
                    ])
                }
            }
            try recoveryCheckpointForTesting?("portableImport.beforeCommit")
            let planning = try projectPlanningUnlocked(projectID:projectID)
            let importedMaterials = try db.rows(
                "SELECT * FROM project_materials WHERE project_id=? ORDER BY position,id",
                [.int(projectID)]
            ).map(decodedProjectMaterial)
            let auditAction:ProjectAuthorizationAction = duplicateSourceID == nil
                ? .createProject : .duplicateProject
            var auditDetails:[String:Any] = [
                "operation":duplicateSourceID == nil ? "importPortableProject" : "duplicate"
            ]
            if let duplicateSourceID { auditDetails["sourceProjectID"] = duplicateSourceID }
            try recordProjectAuditUnlocked(
                action:auditAction,projectID:projectID,targetKind:"project",
                targetID:String(projectID),details:auditDetails
            )
            return PortableProjectImportResult(
                planning:planning,materials:importedMaterials,
                team_member_ids_by_ref:importedTeamMemberIDsByRef
            )
        } }
    }
    private func replaceProjectStages(projectID:Int64,orderedIDs:[Int64],stamp:String) throws {
        guard !orderedIDs.isEmpty else { return }
        let offset = Int64(orderedIDs.count) + 1
        try db.run("UPDATE project_stages SET position=position+? WHERE project_id=?",
                   [.int(offset),.int(projectID)])
        for (position,id) in orderedIDs.enumerated() {
            try db.run("UPDATE project_stages SET position=?,updated_at=? WHERE id=? AND project_id=?",
                       [.int(Int64(position)),.text(stamp),.int(id),.int(projectID)])
        }
    }
    private func stageNameExists(projectID:Int64,name:String,excluding excludedID:Int64? = nil) throws -> Bool {
        try projectStagesUnlocked(projectID:projectID).contains { stage in
            stage.id != excludedID && stage.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }
    private func writeProjectStageDetails(stageID:Int64,input:ProjectStageInput,stamp:String) throws {
        if input.goal.isEmpty,input.definition_of_done.isEmpty {
            try db.run("DELETE FROM project_stage_details WHERE stage_id=?",[.int(stageID)])
        } else {
            try db.run("""
            INSERT INTO project_stage_details(stage_id,goal,definition_of_done,created_at,updated_at)
            VALUES(?,?,?,?,?)
            ON CONFLICT(stage_id) DO UPDATE SET
              goal=excluded.goal,definition_of_done=excluded.definition_of_done,
              updated_at=excluded.updated_at
            """,[.int(stageID),.text(input.goal),.text(input.definition_of_done),.text(stamp),.text(stamp)])
        }
    }
    private func writeProjectStageControls(stageID:Int64,input:ProjectStageInput,stamp:String) throws {
        if input.state == .automatic,input.planned_start_date.isEmpty,input.planned_end_date.isEmpty,
           input.accent == .automatic,input.wip_limit == 0,input.owner.isEmpty {
            try db.run("DELETE FROM project_stage_controls WHERE stage_id=?",[.int(stageID)])
        } else {
            try db.run("""
            INSERT INTO project_stage_controls(
              stage_id,state,planned_start_date,planned_end_date,accent,wip_limit,owner,created_at,updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(stage_id) DO UPDATE SET
              state=excluded.state,planned_start_date=excluded.planned_start_date,
              planned_end_date=excluded.planned_end_date,accent=excluded.accent,
              wip_limit=excluded.wip_limit,owner=excluded.owner,updated_at=excluded.updated_at
            """,[.int(stageID),.text(input.state.rawValue),.text(input.planned_start_date),
                    .text(input.planned_end_date),.text(input.accent.rawValue),
                    .int(Int64(input.wip_limit)),.text(input.owner),.text(stamp),.text(stamp)])
        }
    }
    private func createProjectStageUnlocked(
        input:ProjectStageInput,projectID:Int64,position requestedPosition:Int?
    ) throws -> ProjectStage {
        try requireWritableProject(id:projectID)
        guard try !stageNameExists(projectID:projectID,name:input.name) else {
            throw PlannerError.invalid("Этап с таким названием уже существует.")
        }
        var current = try projectStagesUnlocked(projectID:projectID).map(\.id)
        let position = requestedPosition ?? current.count
        guard (0...current.count).contains(position) else {
            throw PlannerError.invalid("Позиция этапа выходит за границы списка.")
        }
        let stamp = PlannerClock.now()
        try db.run("""
        INSERT INTO project_stages(project_id,name,position,created_at,updated_at)
        VALUES(?,?,?,?,?)
        """,[.int(projectID),.text(input.name),.int(Int64(current.count)),.text(stamp),.text(stamp)])
        let id = db.lastID
        try writeProjectStageDetails(stageID:id,input:input,stamp:stamp)
        try writeProjectStageControls(stageID:id,input:input,stamp:stamp)
        current.insert(id,at:position)
        try replaceProjectStages(projectID:projectID,orderedIDs:current,stamp:stamp)
        try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
        guard let stage = try projectStagesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
            throw PlannerError.storage("Не удалось прочитать созданный этап.")
        }
        return stage
    }
    private func updateProjectStageUnlocked(
        id:Int64,input:ProjectStageInput,position requestedPosition:Int?
    ) throws -> ProjectStage {
        guard let originalRow = try db.rows(
            "SELECT project_id,position FROM project_stages WHERE id=?",[.int(id)]
        ).first,let projectID = originalRow["project_id"] as? Int64,
              let originalPosition = originalRow["position"] as? Int64,
              let original = try projectStagesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
            throw PlannerError.invalid("Этап проекта не найден.")
        }
        try requireWritableProject(id:projectID)
        guard try !stageNameExists(projectID:projectID,name:input.name,excluding:id) else {
            throw PlannerError.invalid("Этап с таким названием уже существует.")
        }
        var ordered = try projectStagesUnlocked(projectID:projectID).map(\.id)
        let targetPosition = requestedPosition ?? Int(originalPosition)
        guard ordered.indices.contains(targetPosition) else {
            throw PlannerError.invalid("Позиция этапа выходит за границы списка.")
        }
        let moved = targetPosition != Int(originalPosition)
        guard original.input != input || moved else { return original }
        let stamp = PlannerClock.now()
        try db.run("UPDATE project_stages SET name=?,updated_at=? WHERE id=?",
                   [.text(input.name),.text(stamp),.int(id)])
        try writeProjectStageDetails(stageID:id,input:input,stamp:stamp)
        try writeProjectStageControls(stageID:id,input:input,stamp:stamp)
        if original.state != input.state {
            let affected = try db.rows(
                "SELECT task_id FROM task_planning WHERE stage_id=? ORDER BY task_id",[.int(id)]
            ).compactMap { $0["task_id"] as? Int64 }
            try invalidateEligibilityPlans(Set(affected))
        }
        if moved {
            ordered.removeAll { $0 == id }
            ordered.insert(id,at:targetPosition)
            try replaceProjectStages(projectID:projectID,orderedIDs:ordered,stamp:stamp)
        }
        try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
        guard let updated = try projectStagesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
            throw PlannerError.storage("Не удалось прочитать изменённый этап.")
        }
        return updated
    }
    @discardableResult public func createProjectStage(
        input proposedInput:ProjectStageInput,to projectID:Int64,at requestedPosition:Int? = nil
    ) throws -> ProjectStage {
        try validID(projectID)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            let stage = try createProjectStageUnlocked(
                input:input,projectID:projectID,position:requestedPosition
            )
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:projectID,targetKind:"projectStage",
                targetID:String(stage.id),details:["operation":"create"]
            )
            return stage
        } }
    }
    @discardableResult public func addProjectStage(name proposedName:String,to projectID:Int64,
                                                    at requestedPosition:Int? = nil) throws -> ProjectStage {
        try createProjectStage(
            input:ProjectStageInput(name:proposedName),to:projectID,at:requestedPosition
        )
    }
    @discardableResult public func updateProjectStage(
        id:Int64,input proposedInput:ProjectStageInput,position requestedPosition:Int? = nil
    ) throws -> ProjectStage {
        try validID(id)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT project_id FROM project_stages WHERE id=? LIMIT 1",[.int(id)]
            ).first,let projectID = row["project_id"] as? Int64,
                  let before = try projectStagesUnlocked(projectID:projectID)
                    .first(where:{ $0.id == id }) else {
                throw PlannerError.invalid("Этап проекта не найден.")
            }
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            let stage = try updateProjectStageUnlocked(id:id,input:input,position:requestedPosition)
            if before != stage {
                try recordProjectAuditUnlocked(
                    action:.manageProjectStages,projectID:projectID,targetKind:"projectStage",
                    targetID:String(id),details:["operation":"update"],
                    changedFields:stageActivityChanges(before:before,after:stage)
                )
            }
            return stage
        } }
    }
    /// Saves the stage row and its typed accountable owner as one durable unit.
    /// An unchanged typed selection preserves the migration-era string fallback;
    /// selecting another member (or clearing an existing link) consumes it.
    /// `stageID == nil` creates the stage and assigns its generated identifier
    /// before the surrounding transaction can commit.
    @discardableResult public func saveProjectStageAndTeam(
        projectID:Int64,stageID:Int64?,input proposedInput:ProjectStageInput,
        position requestedPosition:Int? = nil,ownerID:TeamEntityID?
    ) throws -> ProjectTeamEditorMutation {
        try validID(projectID)
        if let stageID { try validID(stageID) }
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            var storedInput = input
            var preserveLegacyOwner = false
            var originalOwnerID:TeamEntityID?
            let original:ProjectStage?
            if let stageID {
                guard let value = try projectStagesUnlocked(projectID:projectID)
                    .first(where:{ $0.id == stageID }) else {
                    throw PlannerError.invalid("Этап проекта не найден.")
                }
                original = value
                let active = try activeTeamAssignmentsUnlocked(
                    projectID:projectID,targetKind:.stage,targetID:stageID,
                    responsibility:.stageOwner
                )
                originalOwnerID = active.first?.memberID
                preserveLegacyOwner = active.count <= 1 && active.first?.memberID == ownerID &&
                    (ownerID == nil ? active.isEmpty : active.count == 1)
                if preserveLegacyOwner { storedInput.owner = value.owner }
            } else {
                original = nil
            }
            if originalOwnerID != ownerID || stageID == nil && !input.owner.isEmpty {
                try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            }
            let stage:ProjectStage
            if let stageID {
                stage = try updateProjectStageUnlocked(
                    id:stageID,input:storedInput,position:requestedPosition
                )
                guard stage.project_id == projectID else {
                    throw PlannerError.invalid("Этап относится к другому проекту.")
                }
            } else {
                stage = try createProjectStageUnlocked(
                    input:storedInput,projectID:projectID,position:requestedPosition
                )
            }
            try compoundEditorCheckpointForTesting?("stage.afterRecord")
            let savedOwner = try replaceAccountableTeamAssignmentUnlocked(
                projectID:projectID,targetKind:.stage,targetID:stage.id,
                responsibility:.stageOwner,memberID:ownerID,stamp:PlannerClock.now(),
                preserveLegacyWhenUnchanged:preserveLegacyOwner
            )
            if original != stage || originalOwnerID != savedOwner?.memberID {
                var changes = original.map {
                    stageActivityChanges(before:$0,after:stage)
                } ?? [:]
                if originalOwnerID != savedOwner?.memberID {
                    changes["ownerAssignmentChanged"] = activityChangedMarker
                }
                try recordProjectAuditUnlocked(
                    action:.manageProjectStages,projectID:projectID,targetKind:"projectStage",
                    targetID:String(stage.id),
                    details:["operation":stageID == nil ? "createWithOwner" : "saveWithOwner"],
                    changedFields:changes
                )
            }
            return ProjectTeamEditorMutation(
                planning:try projectPlanningUnlocked(projectID:projectID),
                teamDirectory:try teamDirectoryUnlocked()
            )
        } }
    }
    @discardableResult public func renameProjectStage(id:Int64,to proposedName:String) throws -> ProjectStage {
        try validID(id)
        let name = try Validation.text(proposedName,name:"Этап",limit:60,required:true)
        return try locked { try db.transaction {
            guard let row = try db.rows("SELECT project_id FROM project_stages WHERE id=?",[.int(id)]).first,
                  let projectID = row["project_id"] as? Int64,
                  let original = try projectStagesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
                throw PlannerError.invalid("Этап проекта не найден.")
            }
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            try requireWritableProject(id:projectID)
            guard try !stageNameExists(projectID:projectID,name:name,excluding:id) else {
                throw PlannerError.invalid("Этап с таким названием уже существует.")
            }
            guard original.name != name else { return original }
            let stamp = PlannerClock.now()
            try db.run("UPDATE project_stages SET name=?,updated_at=? WHERE id=?",
                       [.text(name),.text(stamp),.int(id)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            guard let updated = try projectStagesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
                throw PlannerError.storage("Не удалось прочитать переименованный этап.")
            }
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:projectID,targetKind:"projectStage",
                targetID:String(id),details:["operation":"rename"],
                changedFields:activityChangedFields([("nameChanged",true)])
            )
            return updated
        } }
    }
    public func deleteProjectStage(id:Int64) throws {
        try validID(id)
        try locked { try db.transaction {
            guard let row = try db.rows("SELECT project_id FROM project_stages WHERE id=?",[.int(id)]).first,
                  let projectID = row["project_id"] as? Int64 else {
                throw PlannerError.invalid("Этап проекта не найден.")
            }
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            try requireWritableProject(id:projectID)
            let affectedTaskIDs = try db.rows(
                "SELECT task_id FROM task_planning WHERE stage_id=? ORDER BY task_id",[.int(id)]
            ).compactMap { $0["task_id"] as? Int64 }
            let affectedNoteIDs = try db.rows(
                "SELECT id FROM project_notes WHERE stage_id=? ORDER BY id",[.int(id)]
            ).compactMap { $0["id"] as? Int64 }
            let stamp = PlannerClock.now(),correlationID = TeamEntityID().storageValue
            _ = try removeNumericCommentLinkUnlocked(
                projectID:projectID,field:"stage_links_json",id:id,stamp:stamp,
                authorizationAction:.manageProjectStages,correlationID:correlationID
            )
            try db.run("UPDATE project_notes SET stage_id=NULL,updated_at=? WHERE stage_id=?",
                       [.text(stamp),.int(id)])
            try db.run("""
            DELETE FROM project_team_assignments WHERE target_kind='stage' AND target_id=?
            """,[.int(id)])
            try db.run("DELETE FROM project_stages WHERE id=?",[.int(id)])
            for taskID in affectedTaskIDs {
                try db.run("UPDATE task_planning SET updated_at=? WHERE task_id=?",
                           [.text(stamp),.int(taskID)])
                try db.run("""
                DELETE FROM task_planning
                WHERE task_id=? AND stage_id IS NULL AND start_date='' AND manual_block_reason=''
                """,[.int(taskID)])
                try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(taskID)])
            }
            let remaining = try projectStagesUnlocked(projectID:projectID).map(\.id)
            try replaceProjectStages(projectID:projectID,orderedIDs:remaining,stamp:stamp)
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            try invalidateEligibilityPlans(Set(affectedTaskIDs))
            let auditDetails:[String:Any] = [
                "operation":"delete","correlationID":correlationID,
                "affectedTaskCount":affectedTaskIDs.count,
                "affectedNoteCount":affectedNoteIDs.count
            ]
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:projectID,targetKind:"projectStage",
                targetID:String(id),details:auditDetails,occurredAt:stamp
            )
            for taskID in affectedTaskIDs {
                try recordProjectAuditUnlocked(
                    action:.manageProjectStages,projectID:projectID,targetKind:"task",
                    targetID:String(taskID),details:[
                        "operation":"clearDeletedStage","correlationID":correlationID
                    ],occurredAt:stamp,activityAction:.stageChanged,
                    changedFields:[
                        "stageID":ActivityFieldChange(oldValue:String(id),newValue:nil)
                    ]
                )
            }
            for noteID in affectedNoteIDs {
                try recordProjectAuditUnlocked(
                    action:.manageProjectStages,projectID:projectID,targetKind:"projectNote",
                    targetID:String(noteID),details:[
                        "operation":"clearDeletedStage","correlationID":correlationID
                    ],occurredAt:stamp,activityAction:.stageChanged,
                    changedFields:[
                        "stageID":ActivityFieldChange(oldValue:String(id),newValue:nil)
                    ]
                )
            }
        } }
    }
    public func reorderProjectStages(projectID:Int64,orderedIDs:[Int64]) throws {
        try validID(projectID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список этапов содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            try requireWritableProject(id:projectID)
            let current = try projectStagesUnlocked(projectID:projectID).map(\.id)
            guard current.count == orderedIDs.count,Set(current) == Set(orderedIDs) else {
                throw PlannerError.invalid("Для изменения порядка передай все этапы проекта ровно по одному разу.")
            }
            guard current != orderedIDs else { return }
            let stamp = PlannerClock.now()
            try replaceProjectStages(projectID:projectID,orderedIDs:orderedIDs,stamp:stamp)
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:projectID,targetKind:"projectStages",
                targetID:String(projectID),details:["operation":"reorder"]
            )
        } }
    }
    private func validatedNoteStage(_ stageID:Int64?,projectID:Int64) throws {
        guard let stageID else { return }
        try validID(stageID)
        guard let row = try db.rows(
            "SELECT project_id FROM project_stages WHERE id=? LIMIT 1",[.int(stageID)]
        ).first,let stageProjectID = row["project_id"] as? Int64 else {
            throw PlannerError.invalid("Этап проекта не найден.")
        }
        guard stageProjectID == projectID else {
            throw PlannerError.invalid("Нельзя связать заметку с этапом другого проекта.")
        }
    }
    private func projectNoteRestoreStatus(noteID:Int64) throws -> ProjectNoteStatus {
        guard let raw = try db.rows(
            "SELECT previous_status FROM project_note_archive_states WHERE note_id=? LIMIT 1",
            [.int(noteID)]
        ).first?["previous_status"] as? String else { return .active }
        guard let status = ProjectNoteStatus(rawValue:raw),status != .archived else {
            throw PlannerError.storage("Повреждена история архива заметки.")
        }
        return status
    }
    private func synchronizeProjectNoteArchiveState(
        noteID:Int64,previousStatus:ProjectNoteStatus?,currentStatus:ProjectNoteStatus,stamp:String
    ) throws {
        if currentStatus == .archived {
            let restoreStatus = previousStatus.flatMap { $0 == .archived ? nil : $0 } ?? .active
            try db.run("""
            INSERT INTO project_note_archive_states(note_id,previous_status,archived_at)
            VALUES(?,?,?) ON CONFLICT(note_id) DO NOTHING
            """,[.int(noteID),.text(restoreStatus.rawValue),.text(stamp)])
        } else if previousStatus == .archived {
            try db.run("DELETE FROM project_note_archive_states WHERE note_id=?",[.int(noteID)])
        }
    }
    private func replaceProjectNoteDetails(noteID:Int64,input:ProjectNoteInput,stamp:String) throws {
        let hasDetails = input.status != .active || !input.owner.isEmpty || !input.tags.isEmpty ||
            !input.target_date.isEmpty || input.risk_impact != .unspecified ||
            input.risk_probability != .unspecified || !input.mitigation.isEmpty ||
            !input.decision_rationale.isEmpty || !input.decision_date.isEmpty ||
            !input.occurred_date.isEmpty || !input.participants.isEmpty || !input.action_items.isEmpty
        guard hasDetails else {
            try db.run("DELETE FROM project_note_details WHERE note_id=?",[.int(noteID)])
            return
        }
        try db.run("""
        INSERT INTO project_note_details(
          note_id,status,owner,tags_json,target_date,risk_impact,risk_probability,
          mitigation,decision_rationale,decision_date,occurred_date,participants_json,
          action_items_json,created_at,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(note_id) DO UPDATE SET
          status=excluded.status,owner=excluded.owner,tags_json=excluded.tags_json,
          target_date=excluded.target_date,risk_impact=excluded.risk_impact,
          risk_probability=excluded.risk_probability,mitigation=excluded.mitigation,
          decision_rationale=excluded.decision_rationale,decision_date=excluded.decision_date,
          occurred_date=excluded.occurred_date,participants_json=excluded.participants_json,
          action_items_json=excluded.action_items_json,updated_at=excluded.updated_at
        """,[
            .int(noteID),.text(input.status.rawValue),.text(input.owner),.text(try json(input.tags)),
            .text(input.target_date),.text(input.risk_impact.rawValue),
            .text(input.risk_probability.rawValue),.text(input.mitigation),
            .text(input.decision_rationale),.text(input.decision_date),.text(input.occurred_date),
            .text(try json(input.participants)),.text(try json(input.action_items)),
            .text(stamp),.text(stamp)
        ])
    }
    private func replaceProjectNotes(projectID:Int64,orderedIDs:[Int64],stamp:String) throws {
        guard !orderedIDs.isEmpty else { return }
        let offset = Int64(orderedIDs.count) + 1
        try db.run("UPDATE project_notes SET position=position+? WHERE project_id=?",
                   [.int(offset),.int(projectID)])
        for (position,id) in orderedIDs.enumerated() {
            try db.run("UPDATE project_notes SET position=?,updated_at=? WHERE id=? AND project_id=?",
                       [.int(Int64(position)),.text(stamp),.int(id),.int(projectID)])
        }
    }
    private func addProjectNoteUnlocked(
        input:ProjectNoteInput,projectID:Int64,position requestedPosition:Int?
    ) throws -> ProjectNote {
        try requireWritableProject(id:projectID)
        try validatedNoteStage(input.stage_id,projectID:projectID)
        var ordered = try projectNotesUnlocked(projectID:projectID).map(\.id)
        let position = requestedPosition ?? ordered.count
        guard (0...ordered.count).contains(position) else {
            throw PlannerError.invalid("Позиция заметки выходит за границы списка.")
        }
        let stamp = PlannerClock.now()
        try db.run("""
        INSERT INTO project_notes(
          project_id,stage_id,title,body,kind,is_pinned,position,created_at,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?)
        """,[.int(projectID),input.stage_id.map(SQLValue.int) ?? .null,.text(input.title),
              .text(input.body),.text(input.kind.rawValue),.int(input.is_pinned ? 1 : 0),
              .int(Int64(ordered.count)),.text(stamp),.text(stamp)])
        let id = db.lastID
        try replaceProjectNoteDetails(noteID:id,input:input,stamp:stamp)
        if input.kind != .meeting {
            try db.run("""
            UPDATE project_team_assignments
            SET archived_at=?,updated_at=?,version=version+1
            WHERE target_kind='note' AND target_id=?
              AND responsibility='meetingParticipant' AND archived_at IS NULL
            """,[.text(stamp),.text(stamp),.int(id)])
        }
        try synchronizeProjectNoteArchiveState(
            noteID:id,
            previousStatus:input.status == .archived && input.body.isEmpty ? .draft : nil,
            currentStatus:input.status,stamp:stamp
        )
        ordered.insert(id,at:position)
        try replaceProjectNotes(projectID:projectID,orderedIDs:ordered,stamp:stamp)
        try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
        guard let note = try projectNotesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
            throw PlannerError.storage("Не удалось прочитать созданную заметку.")
        }
        return note
    }
    private func updateProjectNoteUnlocked(
        id:Int64,input:ProjectNoteInput,position requestedPosition:Int?
    ) throws -> ProjectNote {
        guard let row = try db.rows(
            "SELECT project_id,position FROM project_notes WHERE id=?",[.int(id)]
        ).first,let projectID = row["project_id"] as? Int64,
              let oldPosition = row["position"] as? Int64,
              let original = try projectNotesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
            throw PlannerError.invalid("Заметка проекта не найдена.")
        }
        try requireWritableProject(id:projectID)
        try validatedNoteStage(input.stage_id,projectID:projectID)
        var ordered = try projectNotesUnlocked(projectID:projectID).map(\.id)
        let position = requestedPosition ?? Int(oldPosition)
        guard ordered.indices.contains(position) else {
            throw PlannerError.invalid("Позиция заметки выходит за границы списка.")
        }
        let moved = position != Int(oldPosition)
        guard original.input != input || moved else { return original }
        let stamp = PlannerClock.now()
        try db.run("""
        UPDATE project_notes
        SET stage_id=?,title=?,body=?,kind=?,is_pinned=?,updated_at=? WHERE id=?
        """,[input.stage_id.map(SQLValue.int) ?? .null,.text(input.title),.text(input.body),
              .text(input.kind.rawValue),.int(input.is_pinned ? 1 : 0),.text(stamp),.int(id)])
        try replaceProjectNoteDetails(noteID:id,input:input,stamp:stamp)
        if input.kind != .meeting {
            try db.run("""
            UPDATE project_team_assignments
            SET archived_at=?,updated_at=?,version=version+1
            WHERE target_kind='note' AND target_id=?
              AND responsibility='meetingParticipant' AND archived_at IS NULL
            """,[.text(stamp),.text(stamp),.int(id)])
        }
        try synchronizeProjectNoteArchiveState(
            noteID:id,previousStatus:original.status,currentStatus:input.status,stamp:stamp
        )
        if moved {
            ordered.removeAll { $0 == id }
            ordered.insert(id,at:position)
            try replaceProjectNotes(projectID:projectID,orderedIDs:ordered,stamp:stamp)
        }
        try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
        guard let updated = try projectNotesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
            throw PlannerError.storage("Не удалось прочитать изменённую заметку.")
        }
        return updated
    }
    @discardableResult public func addProjectNote(
        input proposedInput:ProjectNoteInput,to projectID:Int64,at requestedPosition:Int? = nil
    ) throws -> ProjectNote {
        try validID(projectID)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            if !input.owner.isEmpty || !input.participants.isEmpty {
                try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            }
            let note = try addProjectNoteUnlocked(
                input:input,projectID:projectID,position:requestedPosition
            )
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectNote",
                targetID:String(note.id),details:["operation":"create"]
            )
            return note
        } }
    }
    @discardableResult public func updateProjectNote(
        id:Int64,input proposedInput:ProjectNoteInput,position requestedPosition:Int? = nil
    ) throws -> ProjectNote {
        try validID(id)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT project_id FROM project_notes WHERE id=? LIMIT 1",[.int(id)]
            ).first,let projectID = row["project_id"] as? Int64,
                  let before = try projectNotesUnlocked(projectID:projectID)
                    .first(where:{ $0.id == id }) else {
                throw PlannerError.invalid("Заметка проекта не найдена.")
            }
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            if before.owner != input.owner || before.participants != input.participants ||
               before.kind == .meeting && input.kind != .meeting {
                try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            }
            let note = try updateProjectNoteUnlocked(id:id,input:input,position:requestedPosition)
            if before != note {
                try recordProjectAuditUnlocked(
                    action:.editProjectContent,projectID:projectID,targetKind:"projectNote",
                    targetID:String(id),details:["operation":"update"],
                    changedFields:noteActivityChanges(before:before,after:note)
                )
            }
            return note
        } }
    }
    /// Saves a note, its accountable owner and meeting participants in one
    /// transaction. Unchanged selections preserve migration-era string
    /// fallbacks, while an explicit typed change consumes the corresponding
    /// fallback. Changing to a non-meeting kind always clears the active
    /// meeting-participant set while retaining archived history.
    @discardableResult public func saveProjectNoteAndTeam(
        projectID:Int64,noteID:Int64?,input proposedInput:ProjectNoteInput,
        position requestedPosition:Int? = nil,ownerID:TeamEntityID?,
        meetingParticipantIDs:[TeamEntityID]
    ) throws -> ProjectTeamEditorMutation {
        try validID(projectID)
        if let noteID { try validID(noteID) }
        let input = try proposedInput.validated()
        guard Set(meetingParticipantIDs).count == meetingParticipantIDs.count,
              meetingParticipantIDs.count <= 100 else {
            throw PlannerError.invalid("Список участников содержит повторы или слишком велик.")
        }
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            var storedInput = input
            var preserveLegacyOwner = false
            var preserveLegacyParticipants = false
            let original:ProjectNote?
            let originalOwnerID:TeamEntityID?
            let originalParticipantIDs:Set<TeamEntityID>
            if let noteID {
                guard let value = try projectNotesUnlocked(projectID:projectID)
                    .first(where:{ $0.id == noteID }) else {
                    throw PlannerError.invalid("Заметка проекта не найдена.")
                }
                original = value
                let activeOwner = try activeTeamAssignmentsUnlocked(
                    projectID:projectID,targetKind:.note,targetID:noteID,
                    responsibility:.noteOwner
                )
                originalOwnerID = activeOwner.first?.memberID
                preserveLegacyOwner = activeOwner.count <= 1 &&
                    activeOwner.first?.memberID == ownerID &&
                    (ownerID == nil ? activeOwner.isEmpty : activeOwner.count == 1)
                if preserveLegacyOwner { storedInput.owner = value.owner }

                let requestedParticipantIDs = input.kind == .meeting
                    ? Set(meetingParticipantIDs) : []
                let activeParticipants = try activeTeamAssignmentsUnlocked(
                    projectID:projectID,targetKind:.note,targetID:noteID,
                    responsibility:.meetingParticipant
                )
                originalParticipantIDs = Set(activeParticipants.map(\.memberID))
                preserveLegacyParticipants = value.kind == input.kind &&
                    Set(activeParticipants.map(\.memberID)) == requestedParticipantIDs &&
                    activeParticipants.count == requestedParticipantIDs.count
                if preserveLegacyParticipants { storedInput.participants = value.participants }
            } else {
                original = nil
                originalOwnerID = nil
                originalParticipantIDs = []
            }
            let requestedParticipantIDs = input.kind == .meeting
                ? Set(meetingParticipantIDs) : []
            let changesTypedTeam = originalOwnerID != ownerID ||
                originalParticipantIDs != requestedParticipantIDs
            let createsLegacyTeam = noteID == nil &&
                (!input.owner.isEmpty || !input.participants.isEmpty)
            if changesTypedTeam || createsLegacyTeam {
                try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            }
            let note:ProjectNote
            if let noteID {
                note = try updateProjectNoteUnlocked(
                    id:noteID,input:storedInput,position:requestedPosition
                )
                guard note.project_id == projectID else {
                    throw PlannerError.invalid("Заметка относится к другому проекту.")
                }
            } else {
                note = try addProjectNoteUnlocked(
                    input:storedInput,projectID:projectID,position:requestedPosition
                )
            }
            try compoundEditorCheckpointForTesting?("note.afterRecord")
            let stamp = PlannerClock.now()
            let savedOwner = try replaceAccountableTeamAssignmentUnlocked(
                projectID:projectID,targetKind:.note,targetID:note.id,
                responsibility:.noteOwner,memberID:ownerID,stamp:stamp,
                preserveLegacyWhenUnchanged:preserveLegacyOwner
            )
            let savedParticipants = try replaceTeamParticipantsUnlocked(
                projectID:projectID,targetKind:.note,targetID:note.id,
                responsibility:.meetingParticipant,
                memberIDs:input.kind == .meeting ? meetingParticipantIDs : [],stamp:stamp,
                preserveLegacyWhenUnchanged:preserveLegacyParticipants
            )
            if original != note || originalOwnerID != savedOwner?.memberID ||
               originalParticipantIDs != Set(savedParticipants.map(\.memberID)) {
                var changes = original.map {
                    noteActivityChanges(before:$0,after:note)
                } ?? [:]
                if originalOwnerID != savedOwner?.memberID {
                    changes["ownerAssignmentChanged"] = activityChangedMarker
                }
                if originalParticipantIDs != Set(savedParticipants.map(\.memberID)) {
                    changes["participantAssignmentsChanged"] = activityChangedMarker
                }
                try recordProjectAuditUnlocked(
                    action:.editProjectContent,projectID:projectID,targetKind:"projectNote",
                    targetID:String(note.id),
                    details:["operation":noteID == nil ? "createWithTeam" : "saveWithTeam"],
                    changedFields:changes
                )
            }
            return ProjectTeamEditorMutation(
                planning:try projectPlanningUnlocked(projectID:projectID),
                teamDirectory:try teamDirectoryUnlocked()
            )
        } }
    }
    @discardableResult public func setProjectNotePinned(id:Int64,isPinned:Bool) throws -> ProjectNote {
        try validID(id)
        return try locked { try db.transaction {
            guard let row = try db.rows("SELECT project_id FROM project_notes WHERE id=?",[.int(id)]).first,
                  let projectID = row["project_id"] as? Int64,
                  let original = try projectNotesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
                throw PlannerError.invalid("Заметка проекта не найдена.")
            }
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            guard original.is_pinned != isPinned else { return original }
            let stamp = PlannerClock.now()
            try db.run("UPDATE project_notes SET is_pinned=?,updated_at=? WHERE id=?",
                       [.int(isPinned ? 1 : 0),.text(stamp),.int(id)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            guard let updated = try projectNotesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
                throw PlannerError.storage("Не удалось прочитать изменённую заметку.")
            }
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectNote",
                targetID:String(id),details:["operation":isPinned ? "pin" : "unpin"],
                changedFields:activityChangedFields([("pinnedChanged",true)])
            )
            return updated
        } }
    }
    @discardableResult public func setProjectNoteArchived(id:Int64,isArchived:Bool) throws -> ProjectNote {
        try validID(id)
        return try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT project_id FROM project_notes WHERE id=? LIMIT 1",[.int(id)]
            ).first,let projectID = row["project_id"] as? Int64,
                  let original = try projectNotesUnlocked(projectID:projectID)
                    .first(where:{ $0.id == id }) else {
                throw PlannerError.invalid("Заметка проекта не найдена.")
            }
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            guard (original.status == .archived) != isArchived else { return original }
            var input = original.input
            input.status = isArchived ? .archived : try projectNoteRestoreStatus(noteID:id)
            input = try input.validated()
            let stamp = PlannerClock.now()
            try replaceProjectNoteDetails(noteID:id,input:input,stamp:stamp)
            try synchronizeProjectNoteArchiveState(
                noteID:id,previousStatus:original.status,currentStatus:input.status,stamp:stamp
            )
            try db.run("UPDATE project_notes SET updated_at=? WHERE id=?",[.text(stamp),.int(id)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            guard let updated = try projectNotesUnlocked(projectID:projectID)
                .first(where:{ $0.id == id }) else {
                throw PlannerError.storage("Не удалось прочитать изменённую заметку.")
            }
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectNote",
                targetID:String(id),details:["operation":isArchived ? "archive" : "restore"],
                changedFields:activityChangedFields([("statusChanged",true)])
            )
            return updated
        } }
    }
    public func reorderProjectNotes(projectID:Int64,orderedIDs:[Int64]) throws {
        try validID(projectID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список заметок содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            let current = try projectNotesUnlocked(projectID:projectID).map(\.id)
            guard current.count == orderedIDs.count,Set(current) == Set(orderedIDs) else {
                throw PlannerError.invalid("Для изменения порядка передай все заметки проекта ровно по одному разу.")
            }
            guard current != orderedIDs else { return }
            let stamp = PlannerClock.now()
            try replaceProjectNotes(projectID:projectID,orderedIDs:orderedIDs,stamp:stamp)
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectNotes",
                targetID:String(projectID),details:["operation":"reorder"]
            )
        } }
    }
    public func deleteProjectNote(id:Int64) throws {
        try validID(id)
        try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT project_id,position FROM project_notes WHERE id=?",[.int(id)]
            ).first,let projectID = row["project_id"] as? Int64,
                  let position = row["position"] as? Int64 else {
                throw PlannerError.invalid("Заметка проекта не найдена.")
            }
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            let stamp = PlannerClock.now()
            try db.run("""
            DELETE FROM project_team_assignments WHERE target_kind='note' AND target_id=?
            """,[.int(id)])
            try db.run("DELETE FROM project_notes WHERE id=?",[.int(id)])
            let following = try db.rows("""
            SELECT id FROM project_notes WHERE project_id=? AND position>?
            ORDER BY position,id
            """,[.int(projectID),.int(position)]).compactMap { $0["id"] as? Int64 }
            if !following.isEmpty {
                let offset = Int64(following.count) + 1
                try db.run("""
                UPDATE project_notes SET position=position+?
                WHERE project_id=? AND position>?
                """,[.int(offset),.int(projectID),.int(position)])
                for (index,noteID) in following.enumerated() {
                    try db.run("UPDATE project_notes SET position=?,updated_at=? WHERE id=?",
                               [.int(position+Int64(index)),.text(stamp),.int(noteID)])
                }
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"projectNote",
                targetID:String(id),details:["operation":"delete"]
            )
        } }
    }
    public func removeProjectNote(id:Int64) throws { try deleteProjectNote(id:id) }

    // MARK: - Project discussions and sprints (schema v15)

    private func requireDiscussionVersionCanAdvance(_ version:Int64) throws {
        guard version < Int64.max - 1 else {
            throw PlannerError.invalid(
                "Запись достигла предельной версии и не может быть изменена."
            )
        }
    }

    private func decodedCommentArray<T:Decodable>(
        _ row:[String:Any],field:String,type:T.Type
    ) throws -> [T] {
        guard let json = row[field] as? String,
              let data = json.data(using:.utf8),
              let result = try? decoder.decode([T].self,from:data) else {
            throw PlannerError.storage("Повреждены ссылки комментария.")
        }
        return result
    }
    private func encodedCommentArray<T:Encodable>(_ values:[T]) throws -> String {
        String(decoding:try encoder.encode(values),as:UTF8.self)
    }
    private func decodedProjectComment(
        _ row:[String:Any],redactDeletedBody:Bool = true
    ) throws -> ProjectComment {
        guard let rawID = row["id"] as? String,
              let id = TeamEntityID(storageValue:rawID),id.storageValue == rawID,
              let projectID = row["project_id"] as? Int64,
              let authorDisplayName = row["author_display_name"] as? String,
              let body = row["body"] as? String,
              let createdAt = row["created_at"] as? String,
              let updatedAt = row["updated_at"] as? String,
              let version = row["version"] as? Int64,
              (1..<Int64.max).contains(version) else {
            throw PlannerError.storage("Повреждён комментарий проекта.")
        }
        let taskID:Int64?
        if row["task_id"] is NSNull { taskID = nil }
        else if let value = row["task_id"] as? Int64 { taskID = value }
        else { throw PlannerError.storage("Повреждена связь комментария с задачей.") }
        let authorID:TeamEntityID?
        if row["author_member_id"] is NSNull { authorID = nil }
        else if let raw = row["author_member_id"] as? String,
                let value = TeamEntityID(storageValue:raw),value.storageValue == raw {
            authorID = value
        } else { throw PlannerError.storage("Повреждён автор комментария.") }
        let parentID:TeamEntityID?
        if row["parent_comment_id"] is NSNull { parentID = nil }
        else if let raw = row["parent_comment_id"] as? String,
                let value = TeamEntityID(storageValue:raw),value.storageValue == raw { parentID = value }
        else { throw PlannerError.storage("Повреждена связь ответа с комментарием.") }
        func optionalStamp(_ field:String) throws -> String? {
            if row[field] is NSNull { return nil }
            guard let value = row[field] as? String,
                  PlannerClock.canonicalTimestamp(value) == value else {
                throw PlannerError.storage("Повреждено время комментария.")
            }
            return value
        }
        let editedAt = try optionalStamp("edited_at")
        let deletedAt = try optionalStamp("deleted_at")
        let mentionStrings = try decodedCommentArray(row,field:"mentions_json",type:String.self)
        let memberLinkStrings = try decodedCommentArray(row,field:"member_links_json",type:String.self)
        func memberIDs(_ values:[String]) throws -> [TeamEntityID] {
            try values.map { raw in
                guard let value = TeamEntityID(storageValue:raw),value.storageValue == raw else {
                    throw PlannerError.storage("Комментарий содержит повреждённую ссылку на участника.")
                }
                return value
            }
        }
        return ProjectComment(
            id:id,projectID:projectID,taskID:taskID,parentCommentID:parentID,
            authorMemberID:authorID,authorDisplayName:authorDisplayName,
            body:deletedAt != nil && redactDeletedBody ? "" : body,
            mentionedMemberIDs:try memberIDs(mentionStrings),
            memberLinkIDs:try memberIDs(memberLinkStrings),
            taskLinkIDs:try decodedCommentArray(row,field:"task_links_json",type:Int64.self),
            stageLinkIDs:try decodedCommentArray(row,field:"stage_links_json",type:Int64.self),
            materialLinkIDs:try decodedCommentArray(row,field:"material_links_json",type:Int64.self),
            createdAt:createdAt,updatedAt:updatedAt,editedAt:editedAt,
            deletedAt:deletedAt,version:version
        )
    }
    private func commentAuthorSnapshotUnlocked(
        projectID:Int64
    ) throws -> (id:TeamEntityID?,name:String) {
        switch currentAuthorizationPrincipal {
        case .localAdministrator:
            return (nil,"Локальный администратор")
        case .member(let memberID):
            guard let row = try db.rows(
                "SELECT workspace_id FROM project_team_scopes WHERE project_id=? LIMIT 1",
                [.int(projectID)]
            ).first else { throw PlannerError.storage("Для проекта не найдено рабочее пространство.") }
            let workspaceID = try decodedTeamID(
                row["workspace_id"],field:"project_team_scopes.workspace_id"
            )
            let member = try requireActiveTeamMember(memberID,workspaceID:workspaceID)
            return (member.id,member.displayName)
        }
    }
    private func validateCommentTaskUnlocked(_ taskID:Int64?,projectID:Int64) throws {
        guard let taskID else { return }
        try validID(taskID)
        guard try projectIDForTaskUnlocked(taskID) == projectID else {
            throw PlannerError.invalid("Комментарий можно связать только с задачей этого проекта.")
        }
    }
    @discardableResult private func removeNumericCommentLinkUnlocked(
        projectID:Int64,field:String,id:Int64,stamp:String,
        authorizationAction:ProjectAuthorizationAction,correlationID:String? = nil
    ) throws -> [TeamEntityID] {
        let marker:String
        switch field {
        case "task_links_json": marker = "taskLinksChanged"
        case "stage_links_json": marker = "stageLinksChanged"
        case "material_links_json": marker = "materialLinksChanged"
        default: preconditionFailure("Unknown comment link field")
        }
        var changed:[TeamEntityID] = []
        for row in try db.rows(
            "SELECT * FROM project_comments WHERE project_id=? ORDER BY created_at,rowid",[.int(projectID)]
        ) {
            let comment = try decodedProjectComment(row,redactDeletedBody:false)
            let values:[Int64]
            switch field {
            case "task_links_json": values = comment.taskLinkIDs
            case "stage_links_json": values = comment.stageLinkIDs
            default: values = comment.materialLinkIDs
            }
            guard values.contains(id) else { continue }
            try requireDiscussionVersionCanAdvance(comment.version)
            let updated = values.filter { $0 != id }
            try db.run(
                "UPDATE project_comments SET \(field)=?,updated_at=?,edited_at=?,version=version+1 WHERE id=?",
                [.text(try encodedCommentArray(updated)),.text(stamp),.text(stamp),
                 .text(comment.id.storageValue)]
            )
            var details:[String:Any] = ["operation":"removeUnavailableCommentLink"]
            if let correlationID { details["correlationID"] = correlationID }
            try recordProjectAuditUnlocked(
                action:authorizationAction,projectID:projectID,targetKind:"comment",
                targetID:comment.id.storageValue,details:details,occurredAt:stamp,
                activityAction:.commentUpdated,
                changedFields:[marker:activityChangedMarker]
            )
            changed.append(comment.id)
        }
        return changed
    }
    private func validateCommentInputLinksUnlocked(
        _ input:ProjectCommentInput,projectID:Int64,
        historicalMentionIDs:Set<TeamEntityID> = [],
        historicalMemberLinkIDs:Set<TeamEntityID> = []
    ) throws -> ProjectCommentInput {
        var value = try input.validated()
        try validateCommentTaskUnlocked(value.taskID,projectID:projectID)
        let membershipIDs = Set(try db.rows("""
        SELECT membership.member_id FROM project_memberships membership
        JOIN team_members member ON member.id=membership.member_id
        WHERE membership.project_id=? AND membership.archived_at IS NULL
          AND member.archived_at IS NULL
        """,[.int(projectID)]).compactMap { $0["member_id"] as? String })
        guard value.mentionedMemberIDs.allSatisfy({
            membershipIDs.contains($0.storageValue) || historicalMentionIDs.contains($0)
        }),value.memberLinkIDs.allSatisfy({
            membershipIDs.contains($0.storageValue) || historicalMemberLinkIDs.contains($0)
        }) else {
            throw PlannerError.invalid("Упоминать и связывать можно только участников этого проекта.")
        }
        func requireProjectIDs(_ ids:[Int64],table:String) throws {
            guard !ids.isEmpty else { return }
            let projectColumn = table == "tasks" ? nil : "project_id"
            for id in ids {
                let linkedProject:Int64?
                if let projectColumn {
                    linkedProject = try db.rows(
                        "SELECT \(projectColumn) AS project_id FROM \(table) WHERE id=? LIMIT 1",[.int(id)]
                    ).first?["project_id"] as? Int64
                } else {
                    linkedProject = try db.rows("""
                    SELECT projects.id AS project_id FROM tasks
                    JOIN projects ON projects.name=tasks.project WHERE tasks.id=? LIMIT 1
                    """,[.int(id)]).first?["project_id"] as? Int64
                }
                guard linkedProject == projectID else {
                    throw PlannerError.invalid("Комментарий содержит ссылку на объект другого проекта.")
                }
            }
        }
        try requireProjectIDs(value.taskLinkIDs,table:"tasks")
        try requireProjectIDs(value.stageLinkIDs,table:"project_stages")
        try requireProjectIDs(value.materialLinkIDs,table:"project_materials")
        value.mentionedMemberIDs.sort { $0.storageValue < $1.storageValue }
        value.memberLinkIDs.sort { $0.storageValue < $1.storageValue }
        value.taskLinkIDs.sort(); value.stageLinkIDs.sort(); value.materialLinkIDs.sort()
        if let parentID = value.parentCommentID {
            guard let row = try db.rows(
                "SELECT project_id,task_id,deleted_at FROM project_comments WHERE id=? LIMIT 1",
                [.text(parentID.storageValue)]
            ).first,row["project_id"] as? Int64 == projectID,
                  row["deleted_at"] is NSNull else {
                throw PlannerError.invalid("Исходный комментарий для ответа не найден в этом проекте.")
            }
            let parentTaskID = row["task_id"] as? Int64
            if value.taskID == nil { value.taskID = parentTaskID }
            guard value.taskID == parentTaskID else {
                throw PlannerError.invalid("Ответ должен оставаться в том же обсуждении.")
            }
        }
        return value
    }
    private func requireCommentOwnershipUnlocked(_ comment:ProjectComment) throws {
        switch currentAuthorizationPrincipal {
        case .localAdministrator:
            guard comment.authorMemberID == nil else {
                throw PlannerError.invalid("Можно изменять только собственные комментарии.")
            }
        case .member(let memberID):
            guard comment.authorMemberID == memberID else {
                throw PlannerError.invalid("Можно изменять только собственные комментарии.")
            }
        }
    }
    public func projectComments(
        projectID:Int64,includeDeleted:Bool = false
    ) throws -> [ProjectComment] {
        try validID(projectID)
        return try locked {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try db.rows("""
            SELECT * FROM project_comments
            WHERE project_id=? \(includeDeleted ? "" : "AND deleted_at IS NULL")
            ORDER BY created_at,rowid
            """,[.int(projectID)]).map { try decodedProjectComment($0) }
        }
    }
    public func taskComments(
        taskID:Int64,includeDeleted:Bool = false
    ) throws -> [ProjectComment] {
        try validID(taskID)
        return try locked {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try db.rows("""
            SELECT * FROM project_comments
            WHERE task_id=? \(includeDeleted ? "" : "AND deleted_at IS NULL")
            ORDER BY created_at,rowid
            """,[.int(taskID)]).map { try decodedProjectComment($0) }
        }
    }
    public func projectComment(
        id:TeamEntityID,includeDeleted:Bool = true
    ) throws -> ProjectComment? {
        try locked {
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { return nil }
            let comment = try decodedProjectComment(row)
            try requireAuthorizationUnlocked(.viewProject,projectID:comment.projectID)
            return !includeDeleted && comment.isDeleted ? nil : comment
        }
    }
    public func commentThread(
        rootCommentID:TeamEntityID,includeDeleted:Bool = false
    ) throws -> [ProjectComment] {
        try locked {
            guard let rootRow = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(rootCommentID.storageValue)]
            ).first else { throw PlannerError.invalid("Комментарий не найден.") }
            let root = try decodedProjectComment(rootRow)
            try requireAuthorizationUnlocked(.viewProject,projectID:root.projectID)
            let orderedRows = try db.rows(
                "SELECT * FROM project_comments WHERE project_id=? ORDER BY created_at,rowid",
                [.int(root.projectID)]
            )
            var rowsByID:[String:[String:Any]] = [:],children:[String:[String]] = [:]
            for row in orderedRows {
                guard let id = row["id"] as? String else {
                    throw PlannerError.storage("Обсуждение содержит повреждённый комментарий.")
                }
                rowsByID[id] = row
                if let parent = row["parent_comment_id"] as? String {
                    children[parent,default:[]].append(id)
                }
            }
            var result:[ProjectComment] = [],visited:Set<String> = []
            var stack:[String] = [rootCommentID.storageValue]
            while let id = stack.popLast() {
                guard visited.insert(id).inserted,let row = rowsByID[id] else {
                    throw PlannerError.storage("В ответах на комментарии обнаружен цикл.")
                }
                let comment = try decodedProjectComment(row)
                if includeDeleted || !comment.isDeleted { result.append(comment) }
                stack.append(contentsOf:(children[id] ?? []).reversed())
            }
            return result
        }
    }
    @discardableResult public func addProjectComment(
        projectID:Int64,input proposedInput:ProjectCommentInput
    ) throws -> ProjectComment {
        try validID(projectID)
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editProjectContent,projectID:projectID)
            try requireWritableProject(id:projectID)
            let input = try validateCommentInputLinksUnlocked(proposedInput,projectID:projectID)
            let author = try commentAuthorSnapshotUnlocked(projectID:projectID)
            let id = TeamEntityID(),stamp = PlannerClock.now()
            try db.run("""
            INSERT INTO project_comments(
              id,project_id,task_id,parent_comment_id,author_member_id,author_display_name,body,
              mentions_json,member_links_json,task_links_json,stage_links_json,material_links_json,
              created_at,updated_at,edited_at,deleted_at,version
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,NULL,NULL,1)
            """,[
                .text(id.storageValue),.int(projectID),input.taskID.map(SQLValue.int) ?? .null,
                input.parentCommentID.map { .text($0.storageValue) } ?? .null,
                author.id.map { .text($0.storageValue) } ?? .null,.text(author.name),
                .text(input.body),
                .text(try encodedCommentArray(input.mentionedMemberIDs.map(\.storageValue))),
                .text(try encodedCommentArray(input.memberLinkIDs.map(\.storageValue))),
                .text(try encodedCommentArray(input.taskLinkIDs)),
                .text(try encodedCommentArray(input.stageLinkIDs)),
                .text(try encodedCommentArray(input.materialLinkIDs)),
                .text(stamp),.text(stamp)
            ])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            var changes = activityChangedFields([
                ("bodyChanged",true),
                ("replyAdded",input.parentCommentID != nil),
                ("mentionsChanged",!input.mentionedMemberIDs.isEmpty),
                ("materialLinksChanged",!input.materialLinkIDs.isEmpty)
            ])
            if let taskID = input.taskID {
                changes["taskID"] = ActivityFieldChange(newValue:String(taskID))
            }
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:projectID,targetKind:"comment",
                targetID:id.storageValue,details:["operation":"addComment"],
                occurredAt:stamp,activityAction:.commentAdded,changedFields:changes
            )
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.storage("Не удалось прочитать созданный комментарий.") }
            return try decodedProjectComment(row)
        } }
    }
    @discardableResult public func updateProjectComment(
        id:TeamEntityID,body proposedBody:String
    ) throws -> ProjectComment {
        return try locked {
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Комментарий не найден.") }
            let original = try decodedProjectComment(row,redactDeletedBody:false)
            return try updateProjectComment(id:id,input:ProjectCommentInput(
                body:proposedBody,taskID:original.taskID,parentCommentID:original.parentCommentID,
                mentionedMemberIDs:original.mentionedMemberIDs,
                memberLinkIDs:original.memberLinkIDs,taskLinkIDs:original.taskLinkIDs,
                stageLinkIDs:original.stageLinkIDs,materialLinkIDs:original.materialLinkIDs
            ))
        }
    }
    @discardableResult public func updateProjectComment(
        id:TeamEntityID,body:String,mentionedMemberIDs:[TeamEntityID],
        memberLinkIDs:[TeamEntityID],taskLinkIDs:[Int64],stageLinkIDs:[Int64],
        materialLinkIDs:[Int64]
    ) throws -> ProjectComment {
        return try locked {
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Комментарий не найден.") }
            let original = try decodedProjectComment(row,redactDeletedBody:false)
            return try updateProjectComment(id:id,input:ProjectCommentInput(
                body:body,taskID:original.taskID,parentCommentID:original.parentCommentID,
                mentionedMemberIDs:mentionedMemberIDs,memberLinkIDs:memberLinkIDs,
                taskLinkIDs:taskLinkIDs,stageLinkIDs:stageLinkIDs,
                materialLinkIDs:materialLinkIDs
            ))
        }
    }
    @discardableResult public func updateProjectComment(
        id:TeamEntityID,input proposedInput:ProjectCommentInput
    ) throws -> ProjectComment {
        return try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Комментарий не найден.") }
            let original = try decodedProjectComment(row,redactDeletedBody:false)
            try requireAuthorizationUnlocked(.editProjectContent,projectID:original.projectID)
            try requireWritableProject(id:original.projectID)
            try requireCommentOwnershipUnlocked(original)
            guard !original.isDeleted else {
                throw PlannerError.invalid("Удалённый комментарий сначала нужно восстановить.")
            }
            let proposed = proposedInput
            guard proposed.taskID == original.taskID,
                  proposed.parentCommentID == original.parentCommentID else {
                throw PlannerError.invalid("Область и родитель существующего комментария неизменяемы.")
            }
            let input = try validateCommentInputLinksUnlocked(
                proposed,projectID:original.projectID,
                historicalMentionIDs:Set(original.mentionedMemberIDs),
                historicalMemberLinkIDs:Set(original.memberLinkIDs)
            )
            guard input != original.input else { return original }
            try requireDiscussionVersionCanAdvance(original.version)
            let stamp = PlannerClock.now()
            try db.run("""
            UPDATE project_comments SET
              body=?,mentions_json=?,member_links_json=?,task_links_json=?,stage_links_json=?,
              material_links_json=?,updated_at=?,edited_at=?,version=version+1 WHERE id=?
            """,[
                .text(input.body),
                .text(try encodedCommentArray(input.mentionedMemberIDs.map(\.storageValue))),
                .text(try encodedCommentArray(input.memberLinkIDs.map(\.storageValue))),
                .text(try encodedCommentArray(input.taskLinkIDs)),
                .text(try encodedCommentArray(input.stageLinkIDs)),
                .text(try encodedCommentArray(input.materialLinkIDs)),
                .text(stamp),.text(stamp),.text(id.storageValue)
            ])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[
                .text(stamp),.int(original.projectID)
            ])
            var changes = activityChangedFields([
                ("bodyChanged",input.body != original.body),
                ("mentionsChanged",input.mentionedMemberIDs != original.mentionedMemberIDs),
                ("memberLinksChanged",input.memberLinkIDs != original.memberLinkIDs),
                ("taskLinksChanged",input.taskLinkIDs != original.taskLinkIDs),
                ("stageLinksChanged",input.stageLinkIDs != original.stageLinkIDs),
                ("materialLinksChanged",input.materialLinkIDs != original.materialLinkIDs)
            ])
            if let taskID = original.taskID {
                // Keep the task association as safe activity context without
                // representing it as a relationship mutation.
                changes["taskID"] = ActivityFieldChange(
                    oldValue:String(taskID),newValue:String(taskID)
                )
            }
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:original.projectID,targetKind:"comment",
                targetID:id.storageValue,details:["operation":"updateComment"],
                occurredAt:stamp,activityAction:.commentUpdated,changedFields:changes
            )
            guard let updated = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.storage("Не удалось прочитать изменённый комментарий.") }
            return try decodedProjectComment(updated)
        } }
    }
    @discardableResult public func deleteProjectComment(id:TeamEntityID) throws -> ProjectComment {
        try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Комментарий не найден.") }
            let original = try decodedProjectComment(row,redactDeletedBody:false)
            try requireAuthorizationUnlocked(.editProjectContent,projectID:original.projectID)
            try requireWritableProject(id:original.projectID)
            try requireCommentOwnershipUnlocked(original)
            guard !original.isDeleted else { return try decodedProjectComment(row) }
            try requireDiscussionVersionCanAdvance(original.version)
            let stamp = PlannerClock.now()
            try db.run("""
            UPDATE project_comments
            SET deleted_at=?,updated_at=?,version=version+1 WHERE id=?
            """,[.text(stamp),.text(stamp),.text(id.storageValue)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[
                .text(stamp),.int(original.projectID)
            ])
            var changes = activityChangedFields([("bodyChanged",true)])
            if let taskID = original.taskID {
                changes["taskID"] = ActivityFieldChange(
                    oldValue:String(taskID),newValue:nil
                )
            }
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:original.projectID,targetKind:"comment",
                targetID:id.storageValue,details:["operation":"deleteComment"],
                occurredAt:stamp,activityAction:.commentDeleted,changedFields:changes
            )
            guard let deleted = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.storage("Не удалось прочитать удалённый комментарий.") }
            return try decodedProjectComment(deleted)
        } }
    }
    @discardableResult public func restoreProjectComment(id:TeamEntityID) throws -> ProjectComment {
        try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Комментарий не найден.") }
            let original = try decodedProjectComment(row,redactDeletedBody:false)
            try requireAuthorizationUnlocked(.editProjectContent,projectID:original.projectID)
            try requireWritableProject(id:original.projectID)
            try requireCommentOwnershipUnlocked(original)
            guard original.isDeleted else { return original }
            try requireDiscussionVersionCanAdvance(original.version)
            let stamp = PlannerClock.now()
            try db.run("""
            UPDATE project_comments
            SET deleted_at=NULL,updated_at=?,version=version+1 WHERE id=?
            """,[.text(stamp),.text(id.storageValue)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[
                .text(stamp),.int(original.projectID)
            ])
            var changes = activityChangedFields([("restored",true)])
            if let taskID = original.taskID {
                changes["taskID"] = ActivityFieldChange(oldValue:String(taskID),newValue:String(taskID))
            }
            try recordProjectAuditUnlocked(
                action:.editProjectContent,projectID:original.projectID,targetKind:"comment",
                targetID:id.storageValue,details:["operation":"restoreComment"],
                occurredAt:stamp,activityAction:.restored,changedFields:changes
            )
            guard let restored = try db.rows(
                "SELECT * FROM project_comments WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.storage("Не удалось прочитать восстановленный комментарий.") }
            return try decodedProjectComment(restored)
        } }
    }

    private func validatedDiscussionScopeUnlocked(
        _ scope:ProjectDiscussionScope
    ) throws -> (kind:String,scopeID:Int64) {
        try validID(scope.projectID)
        if let taskID = scope.taskID {
            try validateCommentTaskUnlocked(taskID,projectID:scope.projectID)
            return ("task",taskID)
        }
        return ("project",scope.projectID)
    }
    private func discussionPrincipalUnlocked(
        projectID:Int64
    ) throws -> (key:String,memberID:TeamEntityID?) {
        switch currentAuthorizationPrincipal {
        case .localAdministrator: return ("localAdministrator",nil)
        case .member(let memberID):
            // Authorization and active project membership are checked by the
            // public operation before personal state is addressed.
            return ("member:\(memberID.storageValue)",memberID)
        }
    }
    private func discussionUnreadCountUnlocked(
        scope:ProjectDiscussionScope,kind:String,scopeID:Int64,
        principal:(key:String,memberID:TeamEntityID?)
    ) throws -> Int {
        let state = try db.rows("""
        SELECT last_read_at,last_read_comment_id FROM project_discussion_states
        WHERE project_id=? AND scope_kind=? AND scope_id=? AND principal_key=? LIMIT 1
        """,[.int(scope.projectID),.text(kind),.int(scopeID),.text(principal.key)]).first
        let lastReadAt = state?["last_read_at"] as? String
        let lastReadID = state?["last_read_comment_id"] as? String
        let lastReadSequence:Int64? = try lastReadID.flatMap { id in
            try db.rows(
                "SELECT rowid AS comment_sequence FROM project_comments WHERE id=? LIMIT 1",
                [.text(id)]
            ).first?["comment_sequence"] as? Int64
        }
        var sql = """
        SELECT rowid AS comment_sequence,id,author_member_id,created_at FROM project_comments
        WHERE project_id=? AND deleted_at IS NULL
        """
        var args:[SQLValue] = [.int(scope.projectID)]
        if let taskID = scope.taskID {
            sql += " AND task_id=?"; args.append(.int(taskID))
        }
        let rows = try db.rows(sql,args)
        return rows.reduce(into:0) { count,row in
            let authoredByPrincipal:Bool
            if let memberID = principal.memberID {
                authoredByPrincipal = row["author_member_id"] as? String == memberID.storageValue
            } else { authoredByPrincipal = row["author_member_id"] is NSNull }
            guard !authoredByPrincipal,let created = row["created_at"] as? String,
                  let id = row["id"] as? String else { return }
            if let lastReadSequence,
               let sequence = row["comment_sequence"] as? Int64 {
                if sequence > lastReadSequence { count += 1 }
            } else if let lastReadAt {
                if created > lastReadAt || (created == lastReadAt && id > (lastReadID ?? "")) {
                    count += 1
                }
            } else { count += 1 }
        }
    }
    public func projectDiscussionState(
        scope:ProjectDiscussionScope
    ) throws -> ProjectDiscussionState {
        try locked {
            let resolved = try validatedDiscussionScopeUnlocked(scope)
            try requireAuthorizationUnlocked(.viewProject,projectID:scope.projectID)
            let principal = try discussionPrincipalUnlocked(projectID:scope.projectID)
            let row = try db.rows("""
            SELECT is_watching,last_read_at,last_read_comment_id FROM project_discussion_states
            WHERE project_id=? AND scope_kind=? AND scope_id=? AND principal_key=? LIMIT 1
            """,[.int(scope.projectID),.text(resolved.kind),.int(resolved.scopeID),
                   .text(principal.key)]).first
            return ProjectDiscussionState(
                scope:scope,memberID:principal.memberID,
                isWatching:(row?["is_watching"] as? Int64) == 1,
                lastReadAt:row?["last_read_at"] as? String,
                lastReadCommentID:(row?["last_read_comment_id"] as? String)
                    .flatMap(TeamEntityID.init(storageValue:)),
                unreadCount:try discussionUnreadCountUnlocked(
                    scope:scope,kind:resolved.kind,scopeID:resolved.scopeID,principal:principal
                )
            )
        }
    }
    public func projectDiscussionUnreadCount(scope:ProjectDiscussionScope) throws -> Int {
        try projectDiscussionState(scope:scope).unreadCount
    }
    @discardableResult public func setProjectDiscussionWatching(
        scope:ProjectDiscussionScope,isWatching:Bool
    ) throws -> ProjectDiscussionState {
        try locked { try db.transaction {
            let resolved = try validatedDiscussionScopeUnlocked(scope)
            try requireAuthorizationUnlocked(.viewProject,projectID:scope.projectID)
            let principal = try discussionPrincipalUnlocked(projectID:scope.projectID)
            let existingRow = try db.rows("""
            SELECT is_watching,last_read_at FROM project_discussion_states
            WHERE project_id=? AND scope_kind=? AND scope_id=? AND principal_key=? LIMIT 1
            """,[.int(scope.projectID),.text(resolved.kind),.int(resolved.scopeID),
                   .text(principal.key)]).first
            let existing = existingRow?["is_watching"] as? Int64
            if existing == nil,!isWatching {
                return try projectDiscussionState(scope:scope)
            }
            if existing != (isWatching ? 1 : 0) {
                let stamp = max(
                    PlannerClock.now(),existingRow?["last_read_at"] as? String ?? ""
                )
                try db.run("""
                INSERT INTO project_discussion_states(
                  project_id,scope_kind,scope_id,principal_key,member_id,is_watching,
                  last_read_at,last_read_comment_id,updated_at
                ) VALUES(?,?,?,?,?,?,NULL,NULL,?)
                ON CONFLICT(project_id,scope_kind,scope_id,principal_key) DO UPDATE SET
                  is_watching=excluded.is_watching,updated_at=excluded.updated_at
                """,[
                    .int(scope.projectID),.text(resolved.kind),.int(resolved.scopeID),
                    .text(principal.key),principal.memberID.map { .text($0.storageValue) } ?? .null,
                    .int(isWatching ? 1 : 0),.text(stamp)
                ])
            }
            return try projectDiscussionState(scope:scope)
        } }
    }
    @discardableResult public func markProjectDiscussionRead(
        scope:ProjectDiscussionScope,throughCommentID:TeamEntityID? = nil
    ) throws -> ProjectDiscussionState {
        try locked { try db.transaction {
            let resolved = try validatedDiscussionScopeUnlocked(scope)
            try requireAuthorizationUnlocked(.viewProject,projectID:scope.projectID)
            let principal = try discussionPrincipalUnlocked(projectID:scope.projectID)
            let cursor:(at:String,id:String?,sequence:Int64?)
            if let throughCommentID {
                guard let row = try db.rows(
                    "SELECT rowid AS comment_sequence,project_id,task_id,created_at " +
                    "FROM project_comments WHERE id=? LIMIT 1",
                    [.text(throughCommentID.storageValue)]
                ).first,row["project_id"] as? Int64 == scope.projectID,
                      (scope.taskID == nil || (row["task_id"] as? Int64) == scope.taskID),
                      let created = row["created_at"] as? String,
                      let sequence = row["comment_sequence"] as? Int64 else {
                    throw PlannerError.invalid("Комментарий не относится к выбранному обсуждению.")
                }
                cursor = (created,throughCommentID.storageValue,sequence)
            } else {
                var sql = "SELECT rowid AS comment_sequence,id,created_at " +
                    "FROM project_comments WHERE project_id=?"
                var args:[SQLValue] = [.int(scope.projectID)]
                if let taskID = scope.taskID {
                    sql += " AND task_id=?"; args.append(.int(taskID))
                }
                sql += " ORDER BY rowid DESC LIMIT 1"
                if let row = try db.rows(sql,args).first,
                   let id = row["id"] as? String,let created = row["created_at"] as? String,
                   let sequence = row["comment_sequence"] as? Int64 {
                    cursor = (created,id,sequence)
                } else { cursor = (PlannerClock.now(),nil,nil) }
            }
            let old = try db.rows("""
            SELECT is_watching,last_read_at,last_read_comment_id FROM project_discussion_states
            WHERE project_id=? AND scope_kind=? AND scope_id=? AND principal_key=? LIMIT 1
            """,[.int(scope.projectID),.text(resolved.kind),.int(resolved.scopeID),
                   .text(principal.key)]).first
            let oldAt = old?["last_read_at"] as? String,oldID = old?["last_read_comment_id"] as? String
            let oldSequence:Int64? = try oldID.flatMap { id in
                try db.rows(
                    "SELECT rowid AS comment_sequence FROM project_comments WHERE id=? LIMIT 1",
                    [.text(id)]
                ).first?["comment_sequence"] as? Int64
            }
            // Reading an older deep link must never move the cursor backwards.
            if let oldSequence,let newSequence = cursor.sequence,oldSequence >= newSequence {
                return try projectDiscussionState(scope:scope)
            }
            if oldSequence == nil,let oldAt,
               oldAt > cursor.at || (oldAt == cursor.at && (oldID ?? "") >= (cursor.id ?? "")) {
                return try projectDiscussionState(scope:scope)
            }
            // Imported comments may legitimately carry a canonical timestamp
            // slightly ahead of this machine's clock. Keep state metadata
            // monotonic so a valid cursor can always be reopened.
            let stamp = max(PlannerClock.now(),cursor.at)
            try db.run("""
            INSERT INTO project_discussion_states(
              project_id,scope_kind,scope_id,principal_key,member_id,is_watching,
              last_read_at,last_read_comment_id,updated_at
            ) VALUES(?,?,?,?,?,0,?,?,?)
            ON CONFLICT(project_id,scope_kind,scope_id,principal_key) DO UPDATE SET
              last_read_at=excluded.last_read_at,
              last_read_comment_id=excluded.last_read_comment_id,updated_at=excluded.updated_at
            """,[
                .int(scope.projectID),.text(resolved.kind),.int(resolved.scopeID),
                .text(principal.key),principal.memberID.map { .text($0.storageValue) } ?? .null,
                .text(cursor.at),cursor.id.map(SQLValue.text) ?? .null,.text(stamp)
            ])
            return try projectDiscussionState(scope:scope)
        } }
    }
    public func searchProjectComments(
        projectID:Int64,query proposedQuery:String,taskID:Int64? = nil,limit:Int = 100
    ) throws -> [ProjectCommentSearchResult] {
        try validID(projectID)
        let query = try Validation.text(
            proposedQuery,name:"Поиск по обсуждениям",limit:200,required:true
        )
        guard (1...500).contains(limit) else {
            throw PlannerError.invalid("Лимит поиска должен быть от 1 до 500.")
        }
        return try locked {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            try validateCommentTaskUnlocked(taskID,projectID:projectID)
            var sql = """
            SELECT * FROM project_comments
            WHERE project_id=? AND deleted_at IS NULL
            """
            var args:[SQLValue] = [.int(projectID)]
            if let taskID { sql += " AND task_id=?"; args.append(.int(taskID)) }
            sql += " ORDER BY updated_at DESC,id DESC"
            let needle = query.folding(
                options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                locale:Locale(identifier:"ru_RU")
            )
            var results:[ProjectCommentSearchResult] = []
            for row in try db.rows(sql,args) {
                let comment = try decodedProjectComment(row)
                let haystack = (comment.body + " " + comment.authorDisplayName).folding(
                    options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                    locale:Locale(identifier:"ru_RU")
                )
                guard haystack.contains(needle) else { continue }
                let compact = comment.body.split(whereSeparator:{ $0.isWhitespace })
                    .map(String.init).joined(separator:" ")
                results.append(ProjectCommentSearchResult(
                    comment:comment,snippet:String(compact.prefix(240))
                ))
                if results.count == limit { break }
            }
            return results
        }
    }

    private func decodedProjectSprint(_ row:[String:Any]) throws -> ProjectSprint {
        guard let rawID = row["id"] as? String,
              let id = TeamEntityID(storageValue:rawID),id.storageValue == rawID,
              let projectID = row["project_id"] as? Int64,
              let name = row["name"] as? String,let goal = row["goal"] as? String,
              let rawState = row["state"] as? String,
              let state = ProjectSprintState(rawValue:rawState),
              let start = row["start_date"] as? String,let end = row["end_date"] as? String,
              let position = row["position"] as? Int64,
              let createdAt = row["created_at"] as? String,
              let updatedAt = row["updated_at"] as? String,
              let version = row["version"] as? Int64,
              (1..<Int64.max).contains(version) else {
            throw PlannerError.storage("Повреждён спринт проекта.")
        }
        let archivedPreviousState:ProjectSprintState?
        if row["archived_previous_state"] is NSNull {
            archivedPreviousState = nil
        } else if let rawPrevious = row["archived_previous_state"] as? String,
                  let value = ProjectSprintState(rawValue:rawPrevious),value != .archived {
            archivedPreviousState = value
        } else { throw PlannerError.storage("Повреждено состояние восстановления спринта.") }
        guard (state == .archived) == (archivedPreviousState != nil) else {
            throw PlannerError.storage("Состояние архива спринта противоречиво.")
        }
        return ProjectSprint(
            id:id,projectID:projectID,
            input:ProjectSprintInput(name:name,goal:goal,state:state,startDate:start,endDate:end),
            archivedPreviousState:archivedPreviousState,position:Int(position),
            createdAt:createdAt,updatedAt:updatedAt,version:version
        )
    }
    private func projectSprintsUnlocked(projectID:Int64) throws -> [ProjectSprint] {
        try db.rows("""
        SELECT * FROM project_sprints WHERE project_id=? ORDER BY position,id
        """,[.int(projectID)]).map(decodedProjectSprint)
    }
    public func projectSprints(projectID:Int64,includeArchived:Bool = true) throws -> [ProjectSprint] {
        try validID(projectID)
        return try locked {
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            let values = try projectSprintsUnlocked(projectID:projectID)
            return includeArchived ? values : values.filter { $0.state != .archived }
        }
    }
    private func sprintNameExistsUnlocked(
        projectID:Int64,name:String,excluding excludedID:TeamEntityID? = nil
    ) throws -> Bool {
        let normalized = name.folding(
            options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
            locale:Locale(identifier:"ru_RU")
        )
        return try projectSprintsUnlocked(projectID:projectID).contains {
            $0.id != excludedID && $0.name.folding(
                options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                locale:Locale(identifier:"ru_RU")
            ) == normalized
        }
    }
    @discardableResult public func createProjectSprint(
        projectID:Int64,input proposedInput:ProjectSprintInput,position requestedPosition:Int? = nil
    ) throws -> ProjectSprint {
        try validID(projectID)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            try requireWritableProject(id:projectID)
            guard try !sprintNameExistsUnlocked(projectID:projectID,name:input.name) else {
                throw PlannerError.invalid("Спринт с таким названием уже существует.")
            }
            let sprints = try projectSprintsUnlocked(projectID:projectID)
            let position = requestedPosition ?? sprints.count
            guard (0...sprints.count).contains(position) else {
                throw PlannerError.invalid("Позиция спринта выходит за границы списка.")
            }
            let id = TeamEntityID(),stamp = PlannerClock.now()
            let correlation = position < sprints.count ? TeamEntityID() : nil
            if position < sprints.count {
                for sprint in sprints.dropFirst(position) {
                    try requireDiscussionVersionCanAdvance(sprint.version)
                }
                let offset = Int64(sprints.count) + 1
                try db.run("UPDATE project_sprints SET position=position+? WHERE project_id=?",[
                    .int(offset),.int(projectID)
                ])
                for (newPosition,sprint) in sprints.enumerated() {
                    let shifted = newPosition >= position ? newPosition + 1 : newPosition
                    if shifted == newPosition {
                        try db.run("UPDATE project_sprints SET position=? WHERE id=?",[
                            .int(Int64(shifted)),.text(sprint.id.storageValue)
                        ])
                    } else {
                        try db.run("""
                        UPDATE project_sprints SET position=?,updated_at=?,version=version+1 WHERE id=?
                        """,[
                            .int(Int64(shifted)),.text(stamp),.text(sprint.id.storageValue)
                        ])
                    }
                }
            }
            let archivedPreviousState:ProjectSprintState? = input.state == .archived
                ? .planned : nil
            try db.run("""
            INSERT INTO project_sprints(
              id,project_id,name,goal,state,archived_previous_state,start_date,end_date,position,
              created_at,updated_at,version
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,1)
            """,[
                .text(id.storageValue),.int(projectID),.text(input.name),.text(input.goal),
                .text(input.state.rawValue),
                archivedPreviousState.map { .text($0.rawValue) } ?? .null,
                .text(input.startDate),.text(input.endDate),
                .int(Int64(position)),.text(stamp),.text(stamp)
            ])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            var createDetails:[String:Any] = ["operation":"create"]
            if let correlation { createDetails["correlationID"] = correlation.storageValue }
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:projectID,targetKind:"sprint",
                targetID:id.storageValue,details:createDetails,occurredAt:stamp,
                activityAction:.created,changedFields:[
                    "state":ActivityFieldChange(newValue:input.state.rawValue)
                ].merging(activityChangedFields([
                    ("nameChanged",true),("goalChanged",!input.goal.isEmpty)
                ]),uniquingKeysWith:{ first,_ in first })
            )
            if let correlation {
                for (oldPosition,sprint) in sprints.enumerated() where oldPosition >= position {
                    try recordProjectAuditUnlocked(
                        action:.manageProjectStages,projectID:projectID,targetKind:"sprint",
                        targetID:sprint.id.storageValue,details:[
                            "operation":"reorderForInsert",
                            "correlationID":correlation.storageValue
                        ],occurredAt:stamp,activityAction:.reordered,changedFields:[
                            "position":ActivityFieldChange(
                                oldValue:String(oldPosition),newValue:String(oldPosition + 1)
                            )
                        ]
                    )
                }
            }
            guard let row = try db.rows(
                "SELECT * FROM project_sprints WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.storage("Не удалось прочитать созданный спринт.") }
            return try decodedProjectSprint(row)
        } }
    }
    private func updateProjectSprintUnlocked(
        id:TeamEntityID,input:ProjectSprintInput
    ) throws -> ProjectSprint {
        guard let row = try db.rows(
            "SELECT * FROM project_sprints WHERE id=? LIMIT 1",[.text(id.storageValue)]
        ).first else { throw PlannerError.invalid("Спринт не найден.") }
        let original = try decodedProjectSprint(row)
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:original.projectID)
            try requireWritableProject(id:original.projectID)
            guard try !sprintNameExistsUnlocked(
                projectID:original.projectID,name:input.name,excluding:id
            ) else { throw PlannerError.invalid("Спринт с таким названием уже существует.") }
            guard original.input != input else { return original }
            try requireDiscussionVersionCanAdvance(original.version)
            let stamp = PlannerClock.now()
            let archivedPreviousState:ProjectSprintState?
            if input.state == .archived {
                archivedPreviousState = original.state == .archived
                    ? (original.archivedPreviousState ?? .planned) : original.state
            } else {
                archivedPreviousState = nil
            }
            try db.run("""
            UPDATE project_sprints SET name=?,goal=?,state=?,archived_previous_state=?,
              start_date=?,end_date=?,updated_at=?,version=version+1 WHERE id=?
            """,[
                .text(input.name),.text(input.goal),.text(input.state.rawValue),
                archivedPreviousState.map { .text($0.rawValue) } ?? .null,
                .text(input.startDate),.text(input.endDate),.text(stamp),.text(id.storageValue)
            ])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[
                .text(stamp),.int(original.projectID)
            ])
            var changes = activityChangedFields([
                ("nameChanged",original.name != input.name),
                ("goalChanged",original.goal != input.goal)
            ])
            if original.state != input.state {
                changes["state"] = ActivityFieldChange(
                    oldValue:original.state.rawValue,newValue:input.state.rawValue
                )
            }
            if original.startDate != input.startDate {
                changes["startDate"] = ActivityFieldChange(
                    oldValue:original.startDate,newValue:input.startDate
                )
            }
            if original.endDate != input.endDate {
                changes["endDate"] = ActivityFieldChange(
                    oldValue:original.endDate,newValue:input.endDate
                )
            }
            let activity:ActivityLogAction
            if original.state != .archived,input.state == .archived { activity = .archived }
            else if original.state == .archived,input.state != .archived { activity = .restored }
            else if original.state != input.state { activity = .statusChanged }
            else { activity = .updated }
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:original.projectID,targetKind:"sprint",
                targetID:id.storageValue,details:["operation":"update"],occurredAt:stamp,
                activityAction:activity,changedFields:changes
            )
            guard let updated = try db.rows(
                "SELECT * FROM project_sprints WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.storage("Не удалось прочитать изменённый спринт.") }
            return try decodedProjectSprint(updated)
    }
    @discardableResult public func updateProjectSprint(
        id:TeamEntityID,input proposedInput:ProjectSprintInput
    ) throws -> ProjectSprint {
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
            try updateProjectSprintUnlocked(id:id,input:input)
        } }
    }
    @discardableResult public func setProjectSprintArchived(
        id:TeamEntityID,isArchived:Bool
    ) throws -> ProjectSprint {
        try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT * FROM project_sprints WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Спринт не найден.") }
            let sprint = try decodedProjectSprint(row)
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:sprint.projectID)
            try requireWritableProject(id:sprint.projectID)
            guard (sprint.state == .archived) != isArchived else { return sprint }
            var input = sprint.input
            input.state = isArchived ? .archived : (sprint.archivedPreviousState ?? .planned)
            return try updateProjectSprintUnlocked(id:id,input:try input.validated())
        } }
    }
    public func reorderProjectSprints(projectID:Int64,orderedIDs:[TeamEntityID]) throws {
        try validID(projectID)
        guard Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список спринтов содержит повторы.")
        }
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:projectID)
            try requireWritableProject(id:projectID)
            let currentSprints = try projectSprintsUnlocked(projectID:projectID)
            let current = currentSprints.map(\.id)
            guard Set(current) == Set(orderedIDs),current.count == orderedIDs.count else {
                throw PlannerError.invalid("Для порядка передай все спринты проекта ровно один раз.")
            }
            guard current != orderedIDs else { return }
            let oldPosition = Dictionary(uniqueKeysWithValues:
                current.enumerated().map { ($0.element,$0.offset) }
            )
            for (position,id) in orderedIDs.enumerated() where oldPosition[id] != position {
                if let sprint = currentSprints.first(where:{ $0.id == id }) {
                    try requireDiscussionVersionCanAdvance(sprint.version)
                }
            }
            let stamp = PlannerClock.now(),offset = Int64(current.count) + 1
            try db.run("UPDATE project_sprints SET position=position+? WHERE project_id=?",[
                .int(offset),.int(projectID)
            ])
            for (position,id) in orderedIDs.enumerated() {
                if oldPosition[id] == position {
                    try db.run("UPDATE project_sprints SET position=? WHERE id=?",[
                        .int(Int64(position)),.text(id.storageValue)
                    ])
                } else {
                    try db.run("""
                    UPDATE project_sprints SET position=?,updated_at=?,version=version+1 WHERE id=?
                    """,[.int(Int64(position)),.text(stamp),.text(id.storageValue)])
                }
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            let correlationID = TeamEntityID().storageValue
            for (position,id) in orderedIDs.enumerated() where oldPosition[id] != position {
                try recordProjectAuditUnlocked(
                    action:.manageProjectStages,projectID:projectID,targetKind:"sprint",
                    targetID:id.storageValue,details:[
                        "operation":"reorder","correlationID":correlationID
                    ],occurredAt:stamp,activityAction:.reordered,changedFields:[
                        "position":ActivityFieldChange(
                            oldValue:oldPosition[id].map(String.init),newValue:String(position)
                        )
                    ]
                )
            }
        } }
    }
    private func taskSprintUnlocked(taskID:Int64) throws -> TaskSprintAssignment? {
        guard let row = try db.rows(
            "SELECT * FROM task_sprint_assignments WHERE task_id=? LIMIT 1",[.int(taskID)]
        ).first else { return nil }
            guard let rawSprintID = row["sprint_id"] as? String,
                  let sprintID = TeamEntityID(storageValue:rawSprintID),
                  sprintID.storageValue == rawSprintID,
                  let createdAt = row["created_at"] as? String,
                  let updatedAt = row["updated_at"] as? String else {
                throw PlannerError.storage("Повреждено назначение спринта.")
            }
            return TaskSprintAssignment(
                taskID:taskID,sprintID:sprintID,createdAt:createdAt,updatedAt:updatedAt
            )
    }
    public func taskSprint(taskID:Int64) throws -> TaskSprintAssignment? {
        try validID(taskID)
        return try locked {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            return try taskSprintUnlocked(taskID:taskID)
        }
    }
    @discardableResult public func setTaskSprint(
        taskID:Int64,sprintID:TeamEntityID?
    ) throws -> TaskSprintAssignment? {
        try validID(taskID)
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            try requireWritableProject(id:projectID)
            let existing = try db.rows(
                "SELECT * FROM task_sprint_assignments WHERE task_id=? LIMIT 1",[.int(taskID)]
            ).first
            let oldRaw = existing?["sprint_id"] as? String
            let oldID = oldRaw.flatMap(TeamEntityID.init(storageValue:))
            guard oldID != sprintID else {
                return try taskSprintUnlocked(taskID:taskID)
            }
            if let sprintID {
                guard let row = try db.rows(
                    "SELECT * FROM project_sprints WHERE id=? LIMIT 1",[.text(sprintID.storageValue)]
                ).first else { throw PlannerError.invalid("Спринт не найден.") }
                let sprint = try decodedProjectSprint(row)
                guard sprint.projectID == projectID else {
                    throw PlannerError.invalid("Задачу нельзя назначить в спринт другого проекта.")
                }
                guard sprint.state != .archived else {
                    throw PlannerError.invalid("Архивный спринт недоступен для новых назначений.")
                }
            }
            let stamp = PlannerClock.now()
            if let sprintID {
                try db.run("""
                INSERT INTO task_sprint_assignments(task_id,sprint_id,created_at,updated_at)
                VALUES(?,?,?,?) ON CONFLICT(task_id) DO UPDATE SET
                  sprint_id=excluded.sprint_id,updated_at=excluded.updated_at
                """,[.int(taskID),.text(sprintID.storageValue),.text(stamp),.text(stamp)])
            } else {
                try db.run("DELETE FROM task_sprint_assignments WHERE task_id=?",[.int(taskID)])
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            try recordProjectAuditUnlocked(
                action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                targetID:String(taskID),details:["operation":"setSprint"],occurredAt:stamp,
                activityAction:.sprintChanged,changedFields:[
                    "sprintID":ActivityFieldChange(
                        oldValue:oldID?.storageValue,newValue:sprintID?.storageValue
                    )
                ]
            )
            return try taskSprintUnlocked(taskID:taskID)
        } }
    }
    public func deleteProjectSprint(id:TeamEntityID) throws {
        try locked { try db.transaction {
            guard let row = try db.rows(
                "SELECT * FROM project_sprints WHERE id=? LIMIT 1",[.text(id.storageValue)]
            ).first else { throw PlannerError.invalid("Спринт не найден.") }
            let sprint = try decodedProjectSprint(row)
            try requireAuthorizationUnlocked(.manageProjectStages,projectID:sprint.projectID)
            try requireWritableProject(id:sprint.projectID)
            let taskIDs = try db.rows("""
            SELECT task_id FROM task_sprint_assignments WHERE sprint_id=? ORDER BY task_id
            """,[.text(id.storageValue)]).compactMap { $0["task_id"] as? Int64 }
            let stamp = PlannerClock.now(),correlation = TeamEntityID()
            try db.run("DELETE FROM project_sprints WHERE id=?",[.text(id.storageValue)])
            let following = try projectSprintsUnlocked(projectID:sprint.projectID)
            for (position,value) in following.enumerated() where value.position != position {
                try requireDiscussionVersionCanAdvance(value.version)
            }
            if !following.isEmpty {
                let offset = Int64(following.count) + 1
                try db.run("UPDATE project_sprints SET position=position+? WHERE project_id=?",[
                    .int(offset),.int(sprint.projectID)
                ])
                for (position,value) in following.enumerated() {
                    if value.position == position {
                        try db.run("UPDATE project_sprints SET position=? WHERE id=?",[
                            .int(Int64(position)),.text(value.id.storageValue)
                        ])
                    } else {
                        try db.run("""
                        UPDATE project_sprints SET position=?,updated_at=?,version=version+1 WHERE id=?
                        """,[
                            .int(Int64(position)),.text(stamp),.text(value.id.storageValue)
                        ])
                    }
                }
            }
            for taskID in taskIDs {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:sprint.projectID,targetKind:"task",
                    targetID:String(taskID),details:[
                        "operation":"setSprint","correlationID":correlation.storageValue
                    ],occurredAt:stamp,activityAction:.sprintChanged,changedFields:[
                        "sprintID":ActivityFieldChange(oldValue:id.storageValue,newValue:nil)
                    ]
                )
            }
            try recordProjectAuditUnlocked(
                action:.manageProjectStages,projectID:sprint.projectID,targetKind:"sprint",
                targetID:id.storageValue,details:[
                    "operation":"delete","correlationID":correlation.storageValue
                ],occurredAt:stamp,activityAction:.deleted
            )
            for (position,value) in following.enumerated() where value.position != position {
                try recordProjectAuditUnlocked(
                    action:.manageProjectStages,projectID:sprint.projectID,targetKind:"sprint",
                    targetID:value.id.storageValue,details:[
                        "operation":"reorderForDelete",
                        "correlationID":correlation.storageValue
                    ],occurredAt:stamp,activityAction:.reordered,changedFields:[
                        "position":ActivityFieldChange(
                            oldValue:String(value.position),newValue:String(position)
                        )
                    ]
                )
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[
                .text(stamp),.int(sprint.projectID)
            ])
        } }
    }

    private func writeTaskPlanningUnlocked(taskID:Int64,stageID:Int64?,startDate:String,
                                           dueDate:String,manualBlockReason:String) throws -> TaskPlanning {
        let (start,due,reason) = try validatedPlanningValues(
            startDate:startDate,dueDate:dueDate,manualBlockReason:manualBlockReason
        )
        let current = try taskPlanningUnlocked(taskID:taskID)
        try requireWritableProject(id:current.project_id)
        if let stageID {
            guard stageID > 0,
                  let stage = try db.rows("""
                  SELECT project_stages.project_id FROM project_stages WHERE id=? LIMIT 1
                  """,[.int(stageID)]).first,
                  let stageProjectID = stage["project_id"] as? Int64 else {
                throw PlannerError.invalid("Этап проекта не найден.")
            }
            guard stageProjectID == current.project_id else {
                throw PlannerError.invalid("Нельзя назначить задачу этапу другого проекта.")
            }
        }
        guard current.stage_id != stageID || current.start_date != start ||
                current.due_date != due || current.manual_block_reason != reason else {
            return current
        }
        let stamp = PlannerClock.now()
        if current.due_date != due {
            try db.run("UPDATE tasks SET due_date=?,updated_at=? WHERE id=?",
                       [.text(due),.text(stamp),.int(taskID)])
        } else {
            try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(taskID)])
        }
        if stageID == nil,start.isEmpty,reason.isEmpty {
            try db.run("DELETE FROM task_planning WHERE task_id=?",[.int(taskID)])
        } else {
            try db.run("""
            INSERT INTO task_planning(task_id,stage_id,start_date,manual_block_reason,created_at,updated_at)
            VALUES(?,?,?,?,?,?)
            ON CONFLICT(task_id) DO UPDATE SET
              stage_id=excluded.stage_id,start_date=excluded.start_date,
              manual_block_reason=excluded.manual_block_reason,updated_at=excluded.updated_at
            """,[.int(taskID),stageID.map(SQLValue.int) ?? .null,.text(start),.text(reason),
                  .text(stamp),.text(stamp)])
        }
        try event(taskID,kind:"planning",details:try json([
            "stage_id":stageID.map { String($0) } ?? "",
            "start_date":start,"due_date":due,"manual_block_reason":reason
        ]))
        try invalidateEligibilityPlans([taskID])
        return try taskPlanningUnlocked(taskID:taskID)
    }
    private func tasksShareHierarchy(_ firstID:Int64,_ secondID:Int64) throws -> Bool {
        !(try db.rows("""
        WITH RECURSIVE
        first_ancestors(id) AS (
          SELECT parent_task_id FROM task_hierarchy WHERE child_task_id=?
          UNION
          SELECT hierarchy.parent_task_id
          FROM task_hierarchy hierarchy
          JOIN first_ancestors ON hierarchy.child_task_id=first_ancestors.id
        ),
        first_descendants(id) AS (
          SELECT child_task_id FROM task_hierarchy WHERE parent_task_id=?
          UNION
          SELECT hierarchy.child_task_id
          FROM task_hierarchy hierarchy
          JOIN first_descendants ON hierarchy.parent_task_id=first_descendants.id
        )
        SELECT 1 AS found
        WHERE ? IN (SELECT id FROM first_ancestors)
           OR ? IN (SELECT id FROM first_descendants)
        LIMIT 1
        """,[.int(firstID),.int(firstID),.int(secondID),.int(secondID)])).isEmpty
    }
    private func replaceDependenciesUnlocked(taskID:Int64,predecessorIDs:[Int64]) throws {
        guard predecessorIDs.allSatisfy({ $0 > 0 }),Set(predecessorIDs).count == predecessorIDs.count else {
            throw PlannerError.invalid("Список зависимостей содержит неверные или повторяющиеся задачи.")
        }
        guard !predecessorIDs.contains(taskID) else {
            throw PlannerError.invalid("Задача не может зависеть сама от себя.")
        }
        guard let taskProject = try db.rows("SELECT project FROM tasks WHERE id=?",[.int(taskID)])
            .first?["project"] as? String else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        try requireWritableProject(named:taskProject)
        for predecessorID in predecessorIDs {
            guard let predecessorProject = try db.rows("SELECT project FROM tasks WHERE id=?",[.int(predecessorID)])
                .first?["project"] as? String else {
                throw PlannerError.invalid("Предшествующая задача не найдена.")
            }
            guard predecessorProject == taskProject else {
                throw PlannerError.invalid("Зависимости между разными проектами не поддерживаются.")
            }
            guard try !tasksShareHierarchy(taskID,predecessorID) else {
                throw PlannerError.invalid("Нельзя создавать зависимость между родительской задачей и её подзадачей.")
            }
        }
        let existing = try db.rows("""
        SELECT predecessor_task_id FROM task_dependencies WHERE task_id=?
        """,[.int(taskID)]).compactMap { $0["predecessor_task_id"] as? Int64 }
        let oldSet = Set(existing),newSet = Set(predecessorIDs)
        guard oldSet != newSet else { return }
        for id in oldSet.subtracting(newSet) {
            try db.run("DELETE FROM task_dependencies WHERE task_id=? AND predecessor_task_id=?",
                       [.int(taskID),.int(id)])
        }
        let stamp = PlannerClock.now()
        for id in newSet.subtracting(oldSet) {
            try db.run("""
            INSERT INTO task_dependencies(task_id,predecessor_task_id,created_at) VALUES(?,?,?)
            """,[.int(taskID),.int(id),.text(stamp)])
        }
        let cycle = try db.rows("""
        WITH RECURSIVE predecessors(origin,current) AS (
          SELECT task_id,predecessor_task_id FROM task_dependencies
          UNION
          SELECT predecessors.origin,dependency.predecessor_task_id
          FROM predecessors
          JOIN task_dependencies dependency ON dependency.task_id=predecessors.current
        )
        SELECT 1 AS found FROM predecessors WHERE origin=current LIMIT 1
        """)
        guard cycle.isEmpty else { throw PlannerError.invalid("Зависимости задач образуют цикл.") }
        try event(taskID,kind:"dependencies",details:try json(["predecessor_ids":predecessorIDs.sorted()]))
        try invalidateEligibilityPlans([taskID])
    }
    private func writeTaskPlanningDetailsUnlocked(
        taskID:Int64,input proposedInput:TaskPlanningDetailsInput
    ) throws {
        try requireWritableProjectForTask(taskID)
        let input = try proposedInput.validated()
        let current = try taskPlanningUnlocked(taskID:taskID).detailsInput
        guard current != input else { return }
        let stamp = PlannerClock.now()
        let isDefault = input.kind == .task && input.state == .automatic &&
            input.assignee.isEmpty && input.story_points == 0 && input.labels.isEmpty &&
            input.description.isEmpty && input.schedule_mode == .automatic
        if isDefault {
            try db.run("DELETE FROM task_planning_details WHERE task_id=?",[.int(taskID)])
        } else {
            try db.run("""
            INSERT INTO task_planning_details(
              task_id,kind,state,assignee,story_points,labels_json,description,schedule_mode,
              created_at,updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(task_id) DO UPDATE SET
              kind=excluded.kind,state=excluded.state,assignee=excluded.assignee,
              story_points=excluded.story_points,labels_json=excluded.labels_json,
              description=excluded.description,schedule_mode=excluded.schedule_mode,
              updated_at=excluded.updated_at
            """,[.int(taskID),.text(input.kind.rawValue),.text(input.state.rawValue),
                  .text(input.assignee),.int(Int64(input.story_points)),
                  .text(String(decoding:try encoder.encode(input.labels),as:UTF8.self)),
                  .text(input.description),.text(input.schedule_mode.rawValue),
                  .text(stamp),.text(stamp)])
        }
        try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(taskID)])
        try event(taskID,kind:"planning_details",details:try json(input))
        try invalidateEligibilityPlans([taskID])
    }
    private func writeTaskExecutionSettingsUnlocked(
        taskID:Int64,remainingMinutes:Int?,priority:Int?
    ) throws {
        try requireWritableProjectForTask(taskID)
        guard let row = try db.rows(
            "SELECT minutes,priority FROM tasks WHERE id=? LIMIT 1",[.int(taskID)]
        ).first,let currentMinutes = row["minutes"] as? Int64,
              let currentPriority = row["priority"] as? Int64 else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        let minutes = remainingMinutes ?? Int(currentMinutes)
        let nextPriority = priority ?? Int(currentPriority)
        try Validation.integer(minutes,name:"Осталось работы",range:5...480)
        try Validation.integer(nextPriority,name:"Приоритет",range:1...3)
        guard minutes != Int(currentMinutes) || nextPriority != Int(currentPriority) else { return }
        let stamp = PlannerClock.now()
        try db.run(
            "UPDATE tasks SET minutes=?,priority=?,updated_at=? WHERE id=?",
            [.int(Int64(minutes)),.int(Int64(nextPriority)),.text(stamp),.int(taskID)]
        )
        try event(taskID,kind:"planning_estimate",details:try json([
            "minutes":minutes,"priority":nextPriority
        ]))
        try invalidateEligibilityPlans([taskID])
    }
    private func updateTaskPlanningUnlocked(
        taskID:Int64,stageID:Int64?,startDate:String,dueDate:String,
        manualBlockReason:String,predecessorIDs:[Int64],
        details:TaskPlanningDetailsInput?,remainingMinutes:Int?,priority:Int?
    ) throws -> ProjectPlanning {
        let planning = try writeTaskPlanningUnlocked(
            taskID:taskID,stageID:stageID,startDate:startDate,dueDate:dueDate,
            manualBlockReason:manualBlockReason
        )
        try replaceDependenciesUnlocked(taskID:taskID,predecessorIDs:predecessorIDs)
        if let details {
            try writeTaskPlanningDetailsUnlocked(taskID:taskID,input:details)
        }
        try writeTaskExecutionSettingsUnlocked(
            taskID:taskID,remainingMinutes:remainingMinutes,priority:priority
        )
        return try projectPlanningUnlocked(projectID:planning.project_id)
    }
    @discardableResult public func updateTaskPlanning(
        taskID:Int64,stageID:Int64?,startDate:String,dueDate:String,
        manualBlockReason:String,predecessorIDs:[Int64],
        details:TaskPlanningDetailsInput? = nil,remainingMinutes:Int? = nil,
        priority:Int? = nil
    ) throws -> ProjectPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let before = try taskPlanningUnlocked(taskID:taskID)
            let beforeTask = try decodedTasks().first(where:{ $0.id == taskID })
            if let details,details.assignee != before.assignee {
                try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            }
            let planning = try updateTaskPlanningUnlocked(
                taskID:taskID,stageID:stageID,startDate:startDate,dueDate:dueDate,
                manualBlockReason:manualBlockReason,predecessorIDs:predecessorIDs,
                details:details,remainingMinutes:remainingMinutes,priority:priority
            )
            let after = try taskPlanningUnlocked(taskID:taskID)
            let afterTask = try decodedTasks().first(where:{ $0.id == taskID })
            if before != after || beforeTask != afterTask {
                var delta = planningActivityChanges(
                    before:before,after:after,beforeTask:beforeTask,afterTask:afterTask
                )
                let dependenciesChanged = before.predecessor_ids != after.predecessor_ids
                if dependenciesChanged { delta.changes.removeValue(forKey:"predecessorIDs") }
                let correlationID = TeamEntityID().storageValue
                let auditStamp = PlannerClock.now()
                if !delta.changes.isEmpty {
                    try recordProjectAuditUnlocked(
                        action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                        targetID:String(taskID),details:[
                            "operation":"updatePlanning","correlationID":correlationID
                        ],occurredAt:auditStamp,activityAction:delta.action,
                        changedFields:delta.changes
                    )
                }
                if dependenciesChanged {
                    try recordDependencyActivityChangesUnlocked(
                        taskID:taskID,projectID:projectID,
                        before:before.predecessor_ids,after:after.predecessor_ids,
                        correlationID:correlationID,occurredAt:auditStamp
                    )
                }
            }
            return planning
        } }
    }
    /// Saves all planning axes and all typed task roles in one transaction.
    /// Unchanged typed roles retain legacy assignee text for rollback/export;
    /// replacing or clearing the primary assignee consumes that fallback.
    @discardableResult public func updateTaskPlanningAndTeam(
        projectID:Int64,taskID:Int64,stageID:Int64?,startDate:String,dueDate:String,
        manualBlockReason:String,predecessorIDs:[Int64],
        details:TaskPlanningDetailsInput? = nil,remainingMinutes:Int? = nil,
        priority:Int? = nil,teamAssignment proposedAssignment:TaskTeamAssignment
    ) throws -> ProjectTeamEditorMutation {
        try validID(projectID); try validID(taskID)
        let assignment = try proposedAssignment.validated()
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            guard try projectIDForTaskUnlocked(taskID) == projectID else {
                throw PlannerError.invalid("Задача относится к другому проекту.")
            }
            let originalPlanning = try taskPlanningUnlocked(taskID:taskID)
            let originalTask = try decodedTasks().first(where:{ $0.id == taskID })
            let originalAssignment = try taskTeamAssignmentUnlocked(taskID:taskID)
            if originalAssignment != assignment {
                try requireAuthorizationUnlocked(.manageTaskAssignments,projectID:projectID)
            }
            var storedDetails = details
            var preserveLegacyAssignee = false
            let activePrimary = try activeTeamAssignmentsUnlocked(
                projectID:projectID,targetKind:.task,targetID:taskID,
                responsibility:.primaryAssignee
            )
            preserveLegacyAssignee = activePrimary.count <= 1 &&
                activePrimary.first?.memberID == assignment.primaryAssigneeID &&
                (assignment.primaryAssigneeID == nil ? activePrimary.isEmpty : activePrimary.count == 1)
            if preserveLegacyAssignee,var value = storedDetails {
                value.assignee = try taskPlanningUnlocked(taskID:taskID).assignee
                storedDetails = value
            }
            let planning = try updateTaskPlanningUnlocked(
                taskID:taskID,stageID:stageID,startDate:startDate,dueDate:dueDate,
                manualBlockReason:manualBlockReason,predecessorIDs:predecessorIDs,
                details:storedDetails,remainingMinutes:remainingMinutes,priority:priority
            )
            guard planning.project.id == projectID else {
                throw PlannerError.invalid("Задача относится к другому проекту.")
            }
            try compoundEditorCheckpointForTesting?("task.afterPlanning")
            try replaceTaskTeamAssignmentUnlocked(
                projectID:projectID,taskID:taskID,assignment:assignment,
                stamp:PlannerClock.now(),preserveLegacyWhenUnchanged:true
            )
            let savedPlanning = try taskPlanningUnlocked(taskID:taskID)
            let savedAssignment = try taskTeamAssignmentUnlocked(taskID:taskID)
            let savedTask = try decodedTasks().first(where:{ $0.id == taskID })
            if originalPlanning != savedPlanning || originalTask != savedTask ||
               originalAssignment != savedAssignment {
                var delta = planningActivityChanges(
                    before:originalPlanning,after:savedPlanning,
                    beforeTask:originalTask,afterTask:savedTask
                )
                if originalAssignment != savedAssignment {
                    delta.changes["primaryAssigneeID"] = ActivityFieldChange(
                        oldValue:originalAssignment.primaryAssigneeID?.storageValue,
                        newValue:savedAssignment.primaryAssigneeID?.storageValue
                    )
                    delta.changes["collaboratorIDs"] = ActivityFieldChange(
                        oldValue:originalAssignment.collaboratorIDs.map(\.storageValue).sorted().joined(separator:","),
                        newValue:savedAssignment.collaboratorIDs.map(\.storageValue).sorted().joined(separator:",")
                    )
                    delta.changes["watcherIDs"] = ActivityFieldChange(
                        oldValue:originalAssignment.watcherIDs.map(\.storageValue).sorted().joined(separator:","),
                        newValue:savedAssignment.watcherIDs.map(\.storageValue).sorted().joined(separator:",")
                    )
                    delta.action = .assigneeChanged
                }
                let dependenciesChanged = originalPlanning.predecessor_ids !=
                    savedPlanning.predecessor_ids
                if dependenciesChanged { delta.changes.removeValue(forKey:"predecessorIDs") }
                let correlationID = TeamEntityID().storageValue
                let auditStamp = PlannerClock.now()
                if !delta.changes.isEmpty {
                    try recordProjectAuditUnlocked(
                        action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                        targetID:String(taskID),details:[
                            "operation":"updatePlanningAndTeam","correlationID":correlationID
                        ],occurredAt:auditStamp,activityAction:delta.action,
                        changedFields:delta.changes
                    )
                }
                if dependenciesChanged {
                    try recordDependencyActivityChangesUnlocked(
                        taskID:taskID,projectID:projectID,
                        before:originalPlanning.predecessor_ids,
                        after:savedPlanning.predecessor_ids,
                        correlationID:correlationID,occurredAt:auditStamp
                    )
                }
            }
            return ProjectTeamEditorMutation(
                planning:try projectPlanningUnlocked(projectID:projectID),
                teamDirectory:try teamDirectoryUnlocked()
            )
        } }
    }
    @discardableResult public func setTaskStage(taskID:Int64,stageID:Int64?) throws -> TaskPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let current = try taskPlanningUnlocked(taskID:taskID)
            let result = try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:stageID,startDate:current.start_date,dueDate:current.due_date,
                manualBlockReason:current.manual_block_reason
            )
            if current.stage_id != result.stage_id {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                    targetID:String(taskID),details:["operation":"setStage"],
                    activityAction:.stageChanged,changedFields:[
                        "stageID":ActivityFieldChange(
                            oldValue:current.stage_id.map(String.init),
                            newValue:result.stage_id.map(String.init)
                        )
                    ]
                )
            }
            return result
        } }
    }
    @discardableResult public func setTaskSchedule(taskID:Int64,startDate:String,
                                                   dueDate:String) throws -> TaskPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let current = try taskPlanningUnlocked(taskID:taskID)
            let result = try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:current.stage_id,startDate:startDate,dueDate:dueDate,
                manualBlockReason:current.manual_block_reason
            )
            if current.start_date != result.start_date || current.due_date != result.due_date {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                    targetID:String(taskID),details:["operation":"setSchedule"],
                    activityAction:.deadlineChanged,changedFields:[
                        "startDate":ActivityFieldChange(
                            oldValue:current.start_date,newValue:result.start_date
                        ),
                        "dueDate":ActivityFieldChange(
                            oldValue:current.due_date,newValue:result.due_date
                        )
                    ].filter { $0.value.oldValue != $0.value.newValue }
                )
            }
            return result
        } }
    }
    @discardableResult public func shiftTaskSchedule(taskID:Int64,byDays days:Int) throws -> TaskPlanning {
        try validID(taskID)
        guard (-365000...365000).contains(days) else {
            throw PlannerError.invalid("Сдвиг расписания выходит за допустимые границы.")
        }
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let current = try taskPlanningUnlocked(taskID:taskID)
            guard !current.due_date.isEmpty else {
                throw PlannerError.invalid("У задачи нет даты окончания для перемещения.")
            }
            func shifted(_ day:String) throws -> String {
                guard let date = PlannerClock.date(day),
                      let result = Calendar(identifier:.gregorian).date(byAdding:.day,value:days,to:date) else {
                    throw PlannerError.invalid("Не удалось сдвинуть дату задачи.")
                }
                return try Validation.day(PlannerClock.day(result))
            }
            let due = try shifted(current.due_date)
            let start = current.start_date.isEmpty ? "" : try shifted(current.start_date)
            let result = try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:current.stage_id,startDate:start,dueDate:due,
                manualBlockReason:current.manual_block_reason
            )
            if days != 0 {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                    targetID:String(taskID),details:["operation":"shiftSchedule","days":days],
                    activityAction:.deadlineChanged,changedFields:[
                        "startDate":ActivityFieldChange(
                            oldValue:current.start_date,newValue:result.start_date
                        ),
                        "dueDate":ActivityFieldChange(
                            oldValue:current.due_date,newValue:result.due_date
                        )
                    ].filter { $0.value.oldValue != $0.value.newValue }
                )
            }
            return result
        } }
    }
    @discardableResult public func setTaskManualBlockReason(taskID:Int64,reason:String) throws -> TaskPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let current = try taskPlanningUnlocked(taskID:taskID)
            let result = try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:current.stage_id,startDate:current.start_date,
                dueDate:current.due_date,manualBlockReason:reason
            )
            if current.manual_block_reason != result.manual_block_reason {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:projectID,targetKind:"task",
                    targetID:String(taskID),details:[
                        "operation":"setBlockReason",
                        "isBlocked":!result.manual_block_reason.isEmpty
                    ],activityAction:result.manual_block_reason.isEmpty ? .unblocked : .blocked,
                    changedFields:["isBlocked":ActivityFieldChange(
                        oldValue:String(!current.manual_block_reason.isEmpty),
                        newValue:String(!result.manual_block_reason.isEmpty)
                    )]
                )
            }
            return result
        } }
    }
    public func dependencies(taskID:Int64) throws -> [TaskDependency] {
        try validID(taskID)
        return try locked { try db.readTransaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            guard let project = try db.rows("SELECT project FROM tasks WHERE id=?",[.int(taskID)])
                .first?["project"] as? String else { throw PlannerError.invalid("Задача не найдена.") }
            readCheckpointForTesting?("dependencies.project")
            return try dependencyRowsUnlocked(projectName:project).filter { $0.task_id == taskID }
        } }
    }
    @discardableResult public func addTaskDependency(taskID:Int64,
                                                     predecessorID:Int64) throws -> TaskDependency {
        try validID(taskID); try validID(predecessorID)
        return try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let current = try taskPlanningUnlocked(taskID:taskID).predecessor_ids
            guard !current.contains(predecessorID) else {
                throw PlannerError.invalid("Такая зависимость уже существует.")
            }
            try replaceDependenciesUnlocked(taskID:taskID,predecessorIDs:current + [predecessorID])
            guard let row = try db.rows("""
            SELECT task_id,predecessor_task_id,created_at FROM task_dependencies
            WHERE task_id=? AND predecessor_task_id=?
            """,[.int(taskID),.int(predecessorID)]).first,
                  let createdAt = row["created_at"] as? String else {
                throw PlannerError.storage("Не удалось прочитать созданную зависимость.")
            }
            try recordProjectAuditUnlocked(
                action:.editTaskPlanning,projectID:projectID,targetKind:"taskDependency",
                targetID:"\(taskID):\(predecessorID)",details:["operation":"add"]
            )
            return TaskDependency(task_id:taskID,predecessor_task_id:predecessorID,
                                  created_at:createdAt)
        } }
    }
    public func removeTaskDependency(taskID:Int64,predecessorID:Int64) throws {
        try validID(taskID); try validID(predecessorID)
        try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(taskID)
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
            let current = try taskPlanningUnlocked(taskID:taskID).predecessor_ids
            guard current.contains(predecessorID) else {
                throw PlannerError.invalid("Зависимость задачи не найдена.")
            }
            try replaceDependenciesUnlocked(
                taskID:taskID,predecessorIDs:current.filter { $0 != predecessorID }
            )
            try recordProjectAuditUnlocked(
                action:.editTaskPlanning,projectID:projectID,targetKind:"taskDependency",
                targetID:"\(taskID):\(predecessorID)",details:["operation":"remove"]
            )
        } }
    }
    private func dependentTaskIDsUnlocked(predecessorIDs:Set<Int64>) throws -> Set<Int64> {
        var result:Set<Int64> = []
        for predecessorID in predecessorIDs.sorted() {
            let dependentIDs = try db.rows("""
            SELECT task_id FROM task_dependencies
            WHERE predecessor_task_id=?
            ORDER BY task_id
            """,[.int(predecessorID)]).compactMap { $0["task_id"] as? Int64 }
            result.formUnion(dependentIDs)
        }
        return result
    }
    @discardableResult private func clearProjectSpecificPlanningUnlocked(
        taskIDs:[Int64],sourceProjectID:Int64,stamp:String
    ) throws -> Set<Int64> {
        let dependentIDs = try dependentTaskIDsUnlocked(predecessorIDs:Set(taskIDs))
        for taskID in taskIDs {
            let commentVersions = try db.rows(
                "SELECT version FROM project_comments WHERE task_id=?",[.int(taskID)]
            ).compactMap { $0["version"] as? Int64 }
            for version in commentVersions {
                try requireDiscussionVersionCanAdvance(version)
            }
            _ = try removeNumericCommentLinkUnlocked(
                projectID:sourceProjectID,field:"task_links_json",id:taskID,stamp:stamp,
                authorizationAction:.editProjectTasks
            )
            // The same comment can be both task-scoped and explicitly link
            // that task. Re-check after the link mutation so the following
            // detach cannot overflow the version counter.
            for row in try db.rows(
                "SELECT version FROM project_comments WHERE task_id=?",[.int(taskID)]
            ) {
                if let version = row["version"] as? Int64 {
                    try requireDiscussionVersionCanAdvance(version)
                }
            }
            // A task-scoped cursor cannot follow a task across a project
            // boundary. Personal watch/read state is intentionally discarded;
            // project-level state and the discussion bodies remain in source.
            try db.run("""
            DELETE FROM project_discussion_states
            WHERE project_id=? AND scope_kind='task' AND scope_id=?
            """,[.int(sourceProjectID),.int(taskID)])
            try db.run("""
            UPDATE task_planning SET stage_id=NULL,updated_at=? WHERE task_id=?
            """,[.text(stamp),.int(taskID)])
            try db.run("""
            DELETE FROM task_planning
            WHERE task_id=? AND stage_id IS NULL AND start_date='' AND manual_block_reason=''
            """,[.int(taskID)])
            try db.run("""
            DELETE FROM task_dependencies WHERE task_id=? OR predecessor_task_id=?
            """,[.int(taskID),.int(taskID)])
            try db.run("DELETE FROM task_sprint_assignments WHERE task_id=?",[.int(taskID)])
            // Task comments are project discussions.  When a task crosses the
            // project boundary they stay with their source project and become
            // project-level comments instead of forming an invalid cross-project link.
            try db.run("""
            UPDATE project_comments SET task_id=NULL,updated_at=?,version=version+1
            WHERE task_id=?
            """,[.text(stamp),.int(taskID)])
        }
        return dependentIDs
    }
    private func prepareTeamAssignmentsForTaskMoveUnlocked(taskIDs:[Int64]) throws {
        for taskID in taskIDs {
            let active = try db.rows("""
            SELECT COUNT(*) AS count FROM project_team_assignments
            WHERE target_kind='task' AND target_id=? AND archived_at IS NULL
            """,[.int(taskID)]).first?["count"] as? Int64 ?? 0
            guard active == 0 else {
                throw PlannerError.invalid(
                    "Перед перемещением задачи в другой проект сними её командные назначения: \(active)."
                )
            }
        }
        for taskID in taskIDs {
            try db.run("""
            DELETE FROM project_team_assignments
            WHERE target_kind='task' AND target_id=?
            """,[.int(taskID)])
        }
    }
    private func taskRows() throws -> [[String:Any]] {
        try db.rows("""
        SELECT tasks.*,task_hierarchy.parent_task_id,
               task_hierarchy.position AS subtask_position
        FROM tasks
        LEFT JOIN task_hierarchy ON task_hierarchy.child_task_id=tasks.id
        ORDER BY CASE tasks.status WHEN 'todo' THEN 0 ELSE 1 END,
                 tasks.priority,tasks.id DESC
        """)
    }
    private func decodedTasks() throws -> [PlannerTask] {
        try taskRows().map { try decode(PlannerTask.self,row:$0) }
    }
    private func visibleTasks(from tasks:[PlannerTask]) -> [PlannerTask] {
        let byID = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,$0) })
        return tasks.filter { task in
            guard task.status != "archived" else { return false }
            guard let parentID = task.parent_task_id else { return true }
            return byID[parentID]?.status != "archived"
        }
    }
    public func tasks(includeArchived:Bool = false) throws -> [PlannerTask] {
        try locked {
            let visibleProjectIDs = try readableProjectIDsUnlocked()
            let visibleNames:Set<String> = Set(try db.rows("SELECT id,name FROM projects").compactMap { row -> String? in
                guard let id = row["id"] as? Int64,visibleProjectIDs.contains(id) else { return nil }
                return row["name"] as? String
            })
            let result = try decodedTasks().filter { visibleNames.contains($0.project) }
            return includeArchived ? result : visibleTasks(from:result)
        }
    }
    /// Root tasks are the units counted as projects' top-level work. Children
    /// remain available through `tasks` and `subtasks` for presentation.
    public func rootTasks(includeArchived:Bool = false) throws -> [PlannerTask] {
        try tasks(includeArchived:includeArchived).filter { $0.parent_task_id == nil }
    }
    public func task(id:Int64,includeArchived:Bool = false) throws -> PlannerTask? {
        try validID(id)
        return try locked {
            let all = try decodedTasks()
            guard all.contains(where:{ $0.id == id }) else { return nil }
            let projectID = try projectIDForTaskUnlocked(id)
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            let available = includeArchived ? all : visibleTasks(from:all)
            return available.first { $0.id == id }
        }
    }
    /// Returns direct children in their stable persisted order. When archived
    /// rows are excluded, children of an archived parent are hidden as well.
    public func subtasks(of parentID:Int64,includeArchived:Bool = false) throws -> [PlannerTask] {
        try validID(parentID)
        return try locked {
            let projectID = try projectIDForTaskUnlocked(parentID)
            try requireAuthorizationUnlocked(.viewProject,projectID:projectID)
            let all = try decodedTasks()
            guard all.contains(where:{ $0.id == parentID }) else {
                throw PlannerError.invalid("Родительская задача не найдена.")
            }
            let available = includeArchived ? all : visibleTasks(from:all)
            return available.filter { $0.parent_task_id == parentID }.sorted {
                ($0.subtask_position ?? .max,$0.id) < ($1.subtask_position ?? .max,$1.id)
            }
        }
    }
    public func progress(id:Int64) throws -> TaskProgress {
        let children = try subtasks(of:id)
        return TaskProgress(completed:children.count(where:{ $0.status == "done" }),total:children.count)
    }
    private func messagesUnlocked(limit:Int) throws -> [ChatMessage] {
        let rows = try db.rows(
            "SELECT * FROM messages ORDER BY id DESC LIMIT ?",
            [.int(Int64(max(1,min(limit,10000))))]
        )
        return try rows.reversed().map { raw in
            var row = raw; var drafts: [[String:Any]] = []
            guard let id = row["id"] as? Int64 else {
                throw PlannerError.storage("Повреждён идентификатор сообщения.")
            }
            for draft in try db.rows("SELECT * FROM drafts WHERE message_id=? ORDER BY id",[.int(id)]) {
                guard let text = draft["task_json"] as? String else {
                    throw PlannerError.storage("Повреждён черновик.")
                }
                drafts.append([
                    "id":draft["id"] ?? NSNull(),"status":draft["status"] ?? NSNull(),
                    "task_id":draft["task_id"] ?? NSNull(),
                    "task":try JSONSerialization.jsonObject(with:Data(text.utf8))
                ])
            }
            row["drafts"] = drafts
            return try decode(ChatMessage.self,row:row)
        }
    }
    public func messages(limit:Int = 80) throws -> [ChatMessage] {
        try locked {
            guard currentAuthorizationPrincipal == .localAdministrator else { return [] }
            return try db.readTransaction { try messagesUnlocked(limit:limit) }
        }
    }
    @discardableResult public func addMessage(role:String, content:String, drafts:[TaskInput] = []) throws -> Int64 {
        guard ["user","assistant","notice"].contains(role) else { throw PlannerError.invalid("Неизвестная роль сообщения.") }
        let content = try Validation.text(content,name:"Сообщение",limit:role == "user" ? 4000 : 8000,required:true)
        guard drafts.count <= 8, drafts.isEmpty || role == "assistant" else { throw PlannerError.invalid("Некорректные предложения задач.") }
        let drafts = try drafts.map { try $0.validated() }
        return try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            try db.run("INSERT INTO messages(role,content,created_at) VALUES(?,?,?)",[.text(role),.text(content),.text(PlannerClock.now())])
            let id = db.lastID
            for t in drafts {
                try db.run("INSERT INTO drafts(message_id,task_json) VALUES(?,?)",[.int(id),.text(try json(t))])
            }
            let activitySource:ActivityLogSource
            switch role {
            case "assistant": activitySource = .automation
            case "notice": activitySource = .system
            default: activitySource = .localUser
            }
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceData,projectID:nil,targetKind:"message",
                targetID:String(id),details:["operation":"create","draftCount":drafts.count],
                activitySource:activitySource
            )
            return id
        } }
    }
    @discardableResult public func addTask(_ input:TaskInput, draftID:Int64? = nil) throws -> Int64 {
        let proposedTask = try input.validated()
        return try locked { try db.transaction {
            if let draftID {
                try requireAuthorizationUnlocked(.manageWorkspaceData)
                try validID(draftID)
                guard let d = try db.rows("SELECT * FROM drafts WHERE id=?",[.int(draftID)]).first else {
                    throw PlannerError.invalid("Черновик не найден.")
                }
                if d["status"] as? String == "saved", let id = d["task_id"] as? Int64 { return id }
                guard d["status"] as? String == "pending" else { throw PlannerError.invalid("Этот черновик уже отклонён.") }
            }
            let stamp = PlannerClock.now()
            var task = proposedTask
            let project = try ensureProject(named:task.project,stamp:stamp)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:project.id)
            guard !project.isArchived else {
                throw PlannerError.invalid("Проект в архиве доступен только для чтения. Сначала восстанови проект.")
            }
            task.project = project.name
            try db.run("INSERT INTO tasks(title,project,result,minutes,priority,due_date,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                       [.text(task.title),.text(task.project),.text(task.result),.int(Int64(task.minutes)),.int(Int64(task.priority)),
                        .text(task.due_date),.text(stamp),.text(stamp)])
            let id = db.lastID
            try event(id,kind:"created",details:try json(task))
            if let draftID {
                try db.run("UPDATE drafts SET status='saved',task_id=?,task_json=? WHERE id=?",
                           [.int(id),.text(try json(task)),.int(draftID)])
            }
            try recordProjectAuditUnlocked(
                action:.editProjectTasks,projectID:project.id,targetKind:"task",
                targetID:String(id),details:["operation":"create"]
            )
            return id
        } }
    }
    private func directChildIDs(of parentID:Int64) throws -> [Int64] {
        try db.rows("""
        SELECT child_task_id FROM task_hierarchy
        WHERE parent_task_id=? ORDER BY position,child_task_id
        """,[.int(parentID)]).compactMap { $0["child_task_id"] as? Int64 }
    }
    private func parentID(of taskID:Int64) throws -> Int64? {
        try db.rows("SELECT parent_task_id FROM task_hierarchy WHERE child_task_id=?",[.int(taskID)])
            .first?["parent_task_id"] as? Int64
    }
    private func replaceChildren(of parentID:Int64,with orderedIDs:[Int64]) throws {
        try db.run("DELETE FROM task_hierarchy WHERE parent_task_id=?",[.int(parentID)])
        for (position,childID) in orderedIDs.enumerated() {
            try db.run(
                "INSERT INTO task_hierarchy(child_task_id,parent_task_id,position) VALUES(?,?,?)",
                [.int(childID),.int(parentID),.int(Int64(position))]
            )
        }
    }
    private func insertionPosition(_ requested:Int?,count:Int) throws -> Int {
        let position = requested ?? count
        guard (0...count).contains(position) else {
            throw PlannerError.invalid("Позиция подзадачи выходит за границы списка.")
        }
        return position
    }
    private func reopenDoneParentIfNeeded(_ parentID:Int64) throws {
        guard let status = try db.rows("SELECT status FROM tasks WHERE id=?",[.int(parentID)])
            .first?["status"] as? String else {
            throw PlannerError.invalid("Родительская задача не найдена.")
        }
        guard status == "done" else { return }
        let stamp = PlannerClock.now()
        try db.run(
            "UPDATE tasks SET status='todo',updated_at=?,completed_at=NULL WHERE id=?",
            [.text(stamp),.int(parentID)]
        )
        try event(parentID,kind:"status",details:try json(["from":"done","to":"todo","reason":"todo_subtask"]))
        try invalidatePlansAffectedByStatusTransition(
            taskID:parentID,from:"done",to:"todo",descendantIDs:[]
        )
        try recordProjectAuditUnlocked(
            action:.editProjectTasks,projectID:try projectIDForTaskUnlocked(parentID),
            targetKind:"task",targetID:String(parentID),
            details:["operation":"autoReopenParent","reason":"todoSubtask"],
            activityAction:.statusChanged,
            changedFields:[
                "status":ActivityFieldChange(oldValue:"done",newValue:"todo")
            ]
        )
    }
    private func hierarchyEvent(_ taskID:Int64,from oldParent:Int64?,to newParent:Int64?,position:Int?) throws {
        let details:[String:Any] = [
            "from_parent_id":oldParent.map { NSNumber(value:$0) } ?? NSNull(),
            "to_parent_id":newParent.map { NSNumber(value:$0) } ?? NSNull(),
            "position":position.map { NSNumber(value:$0) } ?? NSNull()
        ]
        let data = try JSONSerialization.data(withJSONObject:details,options:[.sortedKeys])
        try event(taskID,kind:"hierarchy",details:String(decoding:data,as:UTF8.self))
    }
    /// Adds a direct child. Its project is inherited from the root parent.
    @discardableResult public func addSubtask(_ input:TaskInput,to parentID:Int64,
                                               at requestedPosition:Int? = nil) throws -> Int64 {
        try validID(parentID)
        return try locked { try db.transaction {
            guard let parent = try db.rows("SELECT project,status FROM tasks WHERE id=?",[.int(parentID)]).first,
                  let project = parent["project"] as? String,
                  let parentStatus = parent["status"] as? String else {
                throw PlannerError.invalid("Родительская задача не найдена.")
            }
            let projectID = try projectIDForTaskUnlocked(parentID)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:projectID)
            guard try self.parentID(of:parentID) == nil else {
                throw PlannerError.invalid("Подзадача не может содержать собственные подзадачи.")
            }
            guard parentStatus != "archived" else {
                throw PlannerError.invalid("Нельзя добавить подзадачу в архивную задачу.")
            }
            try requireWritableProject(named:project)
            var candidate = input
            candidate.project = project
            let task = try candidate.validated()
            var children = try directChildIDs(of:parentID)
            let position = try insertionPosition(requestedPosition,count:children.count)
            let stamp = PlannerClock.now()
            _ = try ensureProject(named:task.project,stamp:stamp)
            try db.run("INSERT INTO tasks(title,project,result,minutes,priority,due_date,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                       [.text(task.title),.text(task.project),.text(task.result),.int(Int64(task.minutes)),.int(Int64(task.priority)),
                        .text(task.due_date),.text(stamp),.text(stamp)])
            let id = db.lastID
            children.insert(id,at:position)
            try replaceChildren(of:parentID,with:children)
            try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(parentID)])
            try event(id,kind:"created",details:try json(task))
            try hierarchyEvent(id,from:nil,to:parentID,position:position)
            try reopenDoneParentIfNeeded(parentID)
            // Turning a formerly schedulable task into a container changes plan
            // membership even when that plan did not reference the new child yet.
            try invalidatePlans(Set([parentID]))
            try recordProjectAuditUnlocked(
                action:.editProjectTasks,projectID:projectID,targetKind:"task",
                targetID:String(id),details:["operation":"createSubtask","parentID":parentID]
            )
            return id
        } }
    }
    /// Reparents or reorders a leaf task. Passing `nil` promotes it to a root.
    public func moveSubtask(id:Int64,to newParentID:Int64?,at requestedPosition:Int? = nil) throws {
        try validID(id)
        if let newParentID { try validID(newParentID) }
        guard newParentID != id else { throw PlannerError.invalid("Задача не может быть подзадачей самой себя.") }
        try locked { try db.transaction {
            guard let taskRow = try db.rows("SELECT project,status FROM tasks WHERE id=?",[.int(id)]).first,
                  let oldProject = taskRow["project"] as? String,
                  let taskStatus = taskRow["status"] as? String else {
                throw PlannerError.invalid("Задача не найдена.")
            }
            let sourceProjectID = try projectIDForTaskUnlocked(id)
            let sourceSprintID = try taskSprintUnlocked(taskID:id)?.sprintID
            let sourceCommentIDs = try db.rows(
                "SELECT id FROM project_comments WHERE task_id=? ORDER BY created_at,rowid",[.int(id)]
            ).compactMap { ($0["id"] as? String).flatMap(TeamEntityID.init(storageValue:)) }
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:sourceProjectID)
            try requireWritableProject(named:oldProject)
            guard try directChildIDs(of:id).isEmpty else {
                throw PlannerError.invalid("Задачу с подзадачами нельзя сделать подзадачей другой задачи.")
            }
            let oldParentID = try parentID(of:id)
            var newProject = oldProject
            var destinationProjectID = sourceProjectID
            if let newParentID {
                guard let parent = try db.rows("SELECT project,status FROM tasks WHERE id=?",[.int(newParentID)]).first,
                      let project = parent["project"] as? String,
                      let status = parent["status"] as? String else {
                    throw PlannerError.invalid("Новая родительская задача не найдена.")
                }
                guard try parentID(of:newParentID) == nil else {
                    throw PlannerError.invalid("Подзадача не может содержать собственные подзадачи.")
                }
                guard status != "archived" else {
                    throw PlannerError.invalid("Нельзя переместить подзадачу в архивную задачу.")
                }
                destinationProjectID = try projectIDForTaskUnlocked(newParentID)
                try requireAuthorizationUnlocked(.editProjectTasks,projectID:destinationProjectID)
                try requireWritableProject(named:project)
                let dependency = try db.rows("""
                SELECT 1 AS found FROM task_dependencies
                WHERE (task_id=? AND predecessor_task_id=?)
                   OR (task_id=? AND predecessor_task_id=?)
                LIMIT 1
                """,[.int(id),.int(newParentID),.int(newParentID),.int(id)])
                guard dependency.isEmpty else {
                    throw PlannerError.invalid("Нельзя сделать зависимые задачи родителем и подзадачей.")
                }
                newProject = project
            } else if requestedPosition != nil {
                throw PlannerError.invalid("Для корневой задачи позиция подзадачи не используется.")
            }
            if oldParentID == newParentID, let parentID = newParentID {
                let current = try directChildIDs(of:parentID)
                var reordered = try directChildIDs(of:parentID).filter { $0 != id }
                let position = try insertionPosition(requestedPosition,count:reordered.count)
                reordered.insert(id,at:position)
                guard reordered != current else { return }
                try replaceChildren(of:parentID,with:reordered)
                try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(PlannerClock.now()),.int(parentID)])
                try hierarchyEvent(id,from:oldParentID,to:newParentID,position:position)
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:sourceProjectID,targetKind:"task",
                    targetID:String(id),details:["operation":"reorderWithinParent"]
                )
                return
            }
            guard oldParentID != nil || newParentID != nil else { return }

            if let oldParentID {
                let remaining = try directChildIDs(of:oldParentID).filter { $0 != id }
                try replaceChildren(of:oldParentID,with:remaining)
            }
            var finalPosition:Int?
            if let newParentID {
                var target = try directChildIDs(of:newParentID).filter { $0 != id }
                let position = try insertionPosition(requestedPosition,count:target.count)
                target.insert(id,at:position)
                try replaceChildren(of:newParentID,with:target)
                finalPosition = position
            }
            let stamp = PlannerClock.now()
            var dependencyAffectedTaskIDs:Set<Int64> = []
            if newProject != oldProject {
                try prepareTeamAssignmentsForTaskMoveUnlocked(taskIDs:[id])
                try db.run("UPDATE tasks SET project=?,updated_at=? WHERE id=?",[.text(newProject),.text(stamp),.int(id)])
                dependencyAffectedTaskIDs = try clearProjectSpecificPlanningUnlocked(
                    taskIDs:[id],sourceProjectID:sourceProjectID,stamp:stamp
                )
            } else {
                try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(id)])
            }
            for parentID in Set([oldParentID,newParentID].compactMap { $0 }) {
                try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(parentID)])
            }
            try hierarchyEvent(id,from:oldParentID,to:newParentID,position:finalPosition)
            if taskStatus == "todo", let newParentID { try reopenDoneParentIfNeeded(newParentID) }
            let hierarchyTaskIDs = Set([id] + [oldParentID,newParentID].compactMap { $0 })
            if newProject != oldProject {
                try invalidateProjectPlans(
                    projectNames:[oldProject,newProject],
                    taskIDs:hierarchyTaskIDs.union(dependencyAffectedTaskIDs)
                )
            } else {
                // A hierarchy change can make an omitted former parent a
                // schedulable leaf, or turn an omitted new parent into a
                // container. Payload-only invalidation cannot observe either
                // transition, so rebuild this project's filtered/global plans.
                try invalidateEligibilityPlans(hierarchyTaskIDs)
            }
            let correlationID = TeamEntityID().storageValue
            let auditStamp = PlannerClock.now()
            let details:[String:Any] = [
                "operation":"moveSubtask","sourceProjectID":sourceProjectID,
                "destinationProjectID":destinationProjectID,"correlationID":correlationID
            ]
            try recordProjectAuditUnlocked(
                action:.editProjectTasks,projectID:sourceProjectID,targetKind:"task",
                targetID:String(id),details:details,occurredAt:auditStamp
            )
            if destinationProjectID != sourceProjectID {
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:destinationProjectID,targetKind:"task",
                    targetID:String(id),details:details,occurredAt:auditStamp
                )
                if let sourceSprintID {
                    let sprintDetails:[String:Any] = [
                        "operation":"clearSprintForProjectMove",
                        "sourceProjectID":sourceProjectID,
                        "destinationProjectID":destinationProjectID,
                        "correlationID":correlationID
                    ]
                    let sprintChanges = [
                        "sprintID":ActivityFieldChange(
                            oldValue:sourceSprintID.storageValue,newValue:nil
                        )
                    ]
                    for projectID in [sourceProjectID,destinationProjectID] {
                        try recordProjectAuditUnlocked(
                            action:.editProjectTasks,projectID:projectID,targetKind:"task",
                            targetID:String(id),details:sprintDetails,occurredAt:auditStamp,
                            activityAction:.sprintChanged,changedFields:sprintChanges
                        )
                    }
                }
                for commentID in sourceCommentIDs {
                    try recordProjectAuditUnlocked(
                        action:.editProjectTasks,projectID:sourceProjectID,targetKind:"comment",
                        targetID:commentID.storageValue,details:[
                            "operation":"detachCommentForProjectMove",
                            "sourceProjectID":sourceProjectID,
                            "destinationProjectID":destinationProjectID,
                            "correlationID":correlationID
                        ],occurredAt:auditStamp,activityAction:.commentUpdated,
                        changedFields:[
                            "taskID":ActivityFieldChange(oldValue:String(id),newValue:nil)
                        ]
                    )
                }
            }
        } }
    }
    /// Reorders all non-archived children. Archived children remain anchored in
    /// their saved slots so restoring one also restores its previous position.
    public func reorderSubtasks(parentID:Int64,orderedIDs:[Int64]) throws {
        try validID(parentID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список подзадач содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
            guard !(try db.rows("SELECT 1 AS found FROM tasks WHERE id=?",[.int(parentID)]).isEmpty) else {
                throw PlannerError.invalid("Родительская задача не найдена.")
            }
            let projectID = try projectIDForTaskUnlocked(parentID)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:projectID)
            try requireWritableProjectForTask(parentID)
            let current = try directChildIDs(of:parentID)
            let activeIDs = try db.rows("""
            SELECT h.child_task_id FROM task_hierarchy h
            JOIN tasks ON tasks.id=h.child_task_id
            WHERE h.parent_task_id=? AND tasks.status!='archived'
            ORDER BY h.position,h.child_task_id
            """,[.int(parentID)]).compactMap { $0["child_task_id"] as? Int64 }
            guard Set(activeIDs) == Set(orderedIDs),activeIDs.count == orderedIDs.count else {
                throw PlannerError.invalid("Для изменения порядка нужно передать все неархивные подзадачи ровно по одному разу.")
            }
            var nextVisible = orderedIDs.makeIterator()
            let activeSet = Set(activeIDs)
            let merged = current.map { childID in
                guard activeSet.contains(childID),let replacement = nextVisible.next() else { return childID }
                return replacement
            }
            guard current != merged else { return }
            try replaceChildren(of:parentID,with:merged)
            try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(PlannerClock.now()),.int(parentID)])
            let details = try json(["ordered_ids":merged])
            try event(parentID,kind:"subtasks_reordered",details:details)
            try recordProjectAuditUnlocked(
                action:.editProjectTasks,projectID:projectID,targetKind:"task",
                targetID:String(parentID),details:["operation":"reorderSubtasks"]
            )
        } }
    }
    public func deleteTask(id:Int64) throws {
        try validID(id)
        try locked { try db.transaction {
            guard let before = try db.rows("SELECT * FROM tasks WHERE id=?",[.int(id)]).first else {
                throw PlannerError.invalid("Задача не найдена.")
            }
            let projectID = try projectIDForTaskUnlocked(id)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:projectID)
            try requireWritableProjectForTask(id)
            guard try directChildIDs(of:id).isEmpty else {
                throw PlannerError.invalid("Сначала удали или вынеси подзадачи из этой задачи.")
            }
            let oldParentID = try parentID(of:id)
            let dependencyAffectedTaskIDs = try dependentTaskIDsUnlocked(predecessorIDs:[id])
            let removedSprintID = try taskSprintUnlocked(taskID:id)?.sprintID
            let removedCommentIDs = try db.rows(
                "SELECT id FROM project_comments WHERE task_id=? ORDER BY created_at,rowid",[.int(id)]
            ).compactMap { ($0["id"] as? String).flatMap(TeamEntityID.init(storageValue:)) }
            let auditStamp = PlannerClock.now(),correlationID = TeamEntityID().storageValue
            for row in try db.rows(
                "SELECT version FROM project_comments WHERE task_id=?",[.int(id)]
            ) {
                if let version = row["version"] as? Int64 {
                    try requireDiscussionVersionCanAdvance(version)
                }
            }
            _ = try removeNumericCommentLinkUnlocked(
                projectID:projectID,field:"task_links_json",id:id,stamp:auditStamp,
                authorizationAction:.editProjectTasks,correlationID:correlationID
            )
            for row in try db.rows(
                "SELECT version FROM project_comments WHERE task_id=?",[.int(id)]
            ) {
                if let version = row["version"] as? Int64 {
                    try requireDiscussionVersionCanAdvance(version)
                }
            }
            try db.run("""
            UPDATE project_comments SET task_id=NULL,updated_at=?,version=version+1
            WHERE task_id=?
            """,[.text(auditStamp),.int(id)])
            try db.run("""
            DELETE FROM project_discussion_states
            WHERE project_id=? AND scope_kind='task' AND scope_id=?
            """,[.int(projectID),.int(id)])
            try db.run("""
            DELETE FROM project_team_assignments WHERE target_kind='task' AND target_id=?
            """,[.int(id)])
            try db.run("DELETE FROM tasks WHERE id=?",[.int(id)])
            if let oldParentID {
                let remaining = try directChildIDs(of:oldParentID)
                try replaceChildren(of:oldParentID,with:remaining)
                try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(PlannerClock.now()),.int(oldParentID)])
            }
            try db.run("UPDATE drafts SET status='discarded',task_id=NULL WHERE task_id=?",[.int(id)])
            let data = try JSONSerialization.data(withJSONObject:before,options:[.sortedKeys])
            try event(id,kind:"deleted",details:String(decoding:data,as:UTF8.self))
            try invalidatePlans([id])
            let eligibilityChangedTaskIDs = dependencyAffectedTaskIDs.union(
                [oldParentID].compactMap { $0 }
            )
            try invalidateEligibilityPlans(eligibilityChangedTaskIDs)
            let auditDetails:[String:Any] = [
                "operation":"delete","correlationID":correlationID
            ]
            if let removedSprintID {
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:projectID,targetKind:"task",
                    targetID:String(id),details:auditDetails,occurredAt:auditStamp,
                    activityAction:.sprintChanged,changedFields:[
                        "sprintID":ActivityFieldChange(
                            oldValue:removedSprintID.storageValue,newValue:nil
                        )
                    ]
                )
            }
            for commentID in removedCommentIDs {
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:projectID,targetKind:"comment",
                    targetID:commentID.storageValue,details:auditDetails,occurredAt:auditStamp,
                    activityAction:.commentUpdated,changedFields:[
                        "taskID":ActivityFieldChange(oldValue:String(id),newValue:nil)
                    ]
                )
            }
            try recordProjectAuditUnlocked(
                action:.editProjectTasks,projectID:projectID,targetKind:"task",
                targetID:String(id),details:auditDetails,occurredAt:auditStamp
            )
        } }
    }
    private func event(_ id:Int64,kind:String,details:String) throws {
        try db.run("INSERT INTO events(task_id,kind,details,created_at) VALUES(?,?,?,?)",
                   [.int(id),.text(kind),.text(details),.text(PlannerClock.now())])
    }
    private func invalidateProjectPlans(projectNames:Set<String>,taskIDs:Set<Int64>) throws {
        guard !projectNames.isEmpty || !taskIDs.isEmpty else { return }
        var affectedDays:[String] = []
        for row in try db.rows("SELECT day,plan_json FROM plans ORDER BY day") {
            guard let rowDay = row["day"] as? String, let raw = row["plan_json"] as? String else {
                throw PlannerError.storage("Повреждена запись плана. Задача и планы не изменены.")
            }
            guard let plan = try? decoder.decode(DayPlan.self,from:Data(raw.utf8)) else {
                // Plans are a rebuildable cache. Remove malformed cache rows in the
                // same transaction so they cannot block an unrelated mutation.
                affectedDays.append(rowDay)
                continue
            }
            let containsTask = plan.blocks.contains(where:{ $0.task_id.map(taskIDs.contains) == true }) ||
                plan.remaining.contains(where:{ taskIDs.contains($0.task_id) })
            let projectMembershipChanged = !projectNames.isEmpty &&
                (plan.project.isEmpty || projectNames.contains(plan.project))
            if containsTask || projectMembershipChanged { affectedDays.append(rowDay) }
        }
        // Always bind the SQLite row key. The embedded plan.day may itself be stale.
        for day in affectedDays { try db.run("DELETE FROM plans WHERE day=?",[.text(day)]) }
    }
    private func invalidatePlans(_ taskIDs:Set<Int64>,includingProjectPlans:Bool = false) throws {
        guard !taskIDs.isEmpty else { return }
        let affectedProjects:Set<String>
        if includingProjectPlans {
            affectedProjects = Set(try db.rows("SELECT id,project FROM tasks").compactMap { row in
                guard let id = row["id"] as? Int64,taskIDs.contains(id) else { return nil }
                return row["project"] as? String
            })
        } else {
            affectedProjects = []
        }
        try invalidateProjectPlans(projectNames:affectedProjects,taskIDs:taskIDs)
    }
    private func invalidateEligibilityPlans(_ taskIDs:Set<Int64>) throws {
        try invalidatePlans(taskIDs,includingProjectPlans:true)
    }
    private func invalidatePlans(_ taskID:Int64) throws { try invalidatePlans([taskID]) }
    private func invalidatePlansAffectedByStatusTransition(
        taskID:Int64,from oldStatus:String,to newStatus:String,descendantIDs:[Int64]
    ) throws {
        var eligibilityChangedTaskIDs:Set<Int64> = []
        if (oldStatus == "archived") != (newStatus == "archived") {
            eligibilityChangedTaskIDs.formUnion(descendantIDs)
            eligibilityChangedTaskIDs.insert(taskID)
        }
        if (oldStatus == "done") != (newStatus == "done") {
            eligibilityChangedTaskIDs.formUnion(
                try dependentTaskIDsUnlocked(predecessorIDs:[taskID])
            )
        }
        guard !eligibilityChangedTaskIDs.isEmpty else { return }
        // A dependent which was omitted from a cached plan cannot be found by
        // scanning the plan payload. Invalidate the affected project filters
        // (and global plans) whenever a predecessor crosses the done boundary.
        try invalidateEligibilityPlans(eligibilityChangedTaskIDs)
    }
    private func updateTaskUnlocked(id:Int64,task proposedTask:TaskInput,allowsArchived:Bool) throws {
        let lookup = allowsArchived
            ? "SELECT * FROM tasks WHERE id=?"
            : "SELECT * FROM tasks WHERE id=? AND status!='archived'"
        guard let before = try db.rows(lookup,[.int(id)]).first else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        guard let previousProject = before["project"] as? String else {
            throw PlannerError.storage("Повреждён проект задачи.")
        }
        let sourceProjectID = try projectIDForTaskUnlocked(id)
        try requireWritableProject(named:previousProject)
        let children = try directChildIDs(of:id)
        let stamp = PlannerClock.now()
        var task = proposedTask
        let destinationProject = try ensureProject(named:task.project,stamp:stamp)
        guard !destinationProject.isArchived else {
            throw PlannerError.invalid("Проект в архиве доступен только для чтения. Сначала восстанови проект.")
        }
        task.project = destinationProject.name
        if task.project != previousProject, try parentID(of:id) != nil {
            throw PlannerError.invalid("Проект вложенной задачи определяется её родительской задачей.")
        }
        let existingPlanning = try taskPlanningUnlocked(taskID:id)
        _ = try validatedPlanningValues(
            startDate:existingPlanning.start_date,dueDate:task.due_date,
            manualBlockReason:existingPlanning.manual_block_reason
        )
        let currentInput = try decode(PlannerTask.self,row:before).input
        guard currentInput != task else { return }
        if task.project != previousProject {
            try prepareTeamAssignmentsForTaskMoveUnlocked(taskIDs:children + [id])
        }
        try db.run("UPDATE tasks SET title=?,project=?,result=?,minutes=?,priority=?,due_date=?,updated_at=? WHERE id=?",
                   [.text(task.title),.text(task.project),.text(task.result),.int(Int64(task.minutes)),.int(Int64(task.priority)),
                    .text(task.due_date),.text(stamp),.int(id)])
        if task.project != previousProject {
            for childID in children {
                try db.run("UPDATE tasks SET project=?,updated_at=? WHERE id=?",[.text(task.project),.text(stamp),.int(childID)])
                try event(childID,kind:"project_inherited",details:try json(["from":previousProject,"to":task.project]))
            }
            let movedTaskIDs = Set(children + [id])
            let dependencyAffectedTaskIDs = try clearProjectSpecificPlanningUnlocked(
                taskIDs:movedTaskIDs.sorted(),sourceProjectID:sourceProjectID,stamp:stamp
            )
            try invalidateProjectPlans(
                projectNames:[previousProject,task.project],
                taskIDs:movedTaskIDs.union(dependencyAffectedTaskIDs)
            )
        } else {
            try invalidatePlans(Set(children + [id]))
        }
        let after = try JSONSerialization.jsonObject(with:encoder.encode(task))
        let details = try JSONSerialization.data(withJSONObject:["before":before,"after":after])
        try event(id,kind:"edited",details:String(decoding:details,as:UTF8.self))
    }
    private func setTaskStatusUnlocked(id:Int64,status:String) throws {
        guard ["todo","done","archived"].contains(status) else {
            throw PlannerError.invalid("Неизвестный статус задачи.")
        }
        guard let old = try db.rows("SELECT status FROM tasks WHERE id=?",[.int(id)]).first?["status"] as? String else {
            throw PlannerError.invalid("Задача не найдена.")
        }
        try requireWritableProjectForTask(id)
        if old == status { return }
        let children = try directChildIDs(of:id)
        if status == "done",!children.isEmpty {
            let pending = try db.rows("""
            SELECT 1 AS found FROM tasks
            WHERE id IN (SELECT child_task_id FROM task_hierarchy WHERE parent_task_id=?)
              AND status='todo' LIMIT 1
            """,[.int(id)])
            guard pending.isEmpty else {
                throw PlannerError.invalid("Сначала заверши все активные подзадачи.")
            }
        }
        let stamp = PlannerClock.now()
        try db.run("UPDATE tasks SET status=?,updated_at=?,completed_at=? WHERE id=?",
                   [.text(status),.text(stamp),status == "done" ? .text(stamp) : .null,.int(id)])
        try event(id,kind:"status",details:try json(["from":old,"to":status]))
        try invalidatePlansAffectedByStatusTransition(
            taskID:id,from:old,to:status,descendantIDs:children
        )
        if let parentID = try parentID(of:id) {
            try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(stamp),.int(parentID)])
            if status == "todo" { try reopenDoneParentIfNeeded(parentID) }
        }
    }
    private func blockingPredecessorIDsUnlocked(taskID:Int64) throws -> [Int64] {
        try db.rows("""
        SELECT dependency.predecessor_task_id
        FROM task_dependencies dependency
        JOIN tasks predecessor ON predecessor.id=dependency.predecessor_task_id
        WHERE dependency.task_id=? AND predecessor.status!='done'
        ORDER BY dependency.predecessor_task_id
        """,[.int(taskID)]).compactMap { $0["predecessor_task_id"] as? Int64 }
    }
    private func applyTaskStateChangeUnlocked(id:Int64,change:TaskStateChange) throws {
        let activatesTask:Bool
        switch change {
        case .archived:activatesTask = false
        case .inProgress,.testing,.blocked,.completed,.restored:activatesTask = true
        }
        if activatesTask,let parentID = try parentID(of:id),
           let parentStatus = try db.rows("SELECT status FROM tasks WHERE id=?",[.int(parentID)]).first?["status"] as? String,
           parentStatus == "archived" {
            throw PlannerError.invalid("Сначала восстанови родительскую задачу из архива.")
        }

        let blockingIDs = try blockingPredecessorIDsUnlocked(taskID:id)
        func updatePlanning(reason:String,workflowState:ProjectWorkflowState?) throws {
            let planning = try taskPlanningUnlocked(taskID:id)
            _ = try writeTaskPlanningUnlocked(
                taskID:id,stageID:planning.stage_id,startDate:planning.start_date,
                dueDate:planning.due_date,manualBlockReason:reason
            )
            if let workflowState {
                var details = try taskPlanningUnlocked(taskID:id).detailsInput
                details.state = workflowState
                try writeTaskPlanningDetailsUnlocked(taskID:id,input:details)
            }
        }

        switch change {
        case .inProgress:
            guard blockingIDs.isEmpty else {
                throw PlannerError.invalid("Сначала заверши или убери незавершённые зависимости задачи.")
            }
            try setTaskStatusUnlocked(id:id,status:"todo")
            try updatePlanning(reason:"",workflowState:.in_progress)
        case .testing:
            guard blockingIDs.isEmpty else {
                throw PlannerError.invalid("Сначала заверши или убери незавершённые зависимости задачи.")
            }
            try setTaskStatusUnlocked(id:id,status:"todo")
            try updatePlanning(reason:"",workflowState:.testing)
        case .blocked(let proposedReason):
            let reason = try Validation.text(proposedReason,name:"Причина блокировки",limit:600)
            guard !reason.isEmpty || !blockingIDs.isEmpty else {
                throw PlannerError.invalid("Укажи причину блокировки.")
            }
            try setTaskStatusUnlocked(id:id,status:"todo")
            try updatePlanning(reason:reason,workflowState:nil)
        case .completed:
            try setTaskStatusUnlocked(id:id,status:"done")
            try updatePlanning(reason:"",workflowState:nil)
        case .archived:
            try setTaskStatusUnlocked(id:id,status:"archived")
        case .restored:
            guard let status = try db.rows(
                "SELECT status FROM tasks WHERE id=? LIMIT 1",[.int(id)]
            ).first?["status"] as? String,status == "archived" else {
                throw PlannerError.invalid("Задача не находится в архиве.")
            }
            try setTaskStatusUnlocked(id:id,status:"todo")
        }
    }
    /// Changes only the concise task state. Unlike `updateTask`, this operation
    /// never writes a caller-captured TaskInput and therefore cannot roll back a
    /// newer title, estimate, priority or deadline queued immediately before it.
    public func changeTaskState(id:Int64,change:TaskStateChange) throws {
        try validID(id)
        try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(id)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:projectID)
            let beforeTask = try db.rows("SELECT * FROM tasks WHERE id=?",[.int(id)]).first
                .map { try decode(PlannerTask.self,row:$0) }
            let beforePlanning = try taskPlanningUnlocked(taskID:id)
            try applyTaskStateChangeUnlocked(id:id,change:change)
            let afterTask = try db.rows("SELECT * FROM tasks WHERE id=?",[.int(id)]).first
                .map { try decode(PlannerTask.self,row:$0) }
            let afterPlanning = try taskPlanningUnlocked(taskID:id)
            if beforeTask != afterTask || beforePlanning != afterPlanning {
                let delta = planningActivityChanges(
                    before:beforePlanning,after:afterPlanning,
                    beforeTask:beforeTask,afterTask:afterTask
                )
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:projectID,targetKind:"task",
                    targetID:String(id),details:["operation":"changeState"],
                    activityAction:delta.action,changedFields:delta.changes
                )
            }
        } }
    }
    public func updateTask(id:Int64,input:TaskInput,stateChange:TaskStateChange? = nil) throws {
        try validID(id); let task = try input.validated()
        try locked { try db.transaction {
            let sourceProjectID = try projectIDForTaskUnlocked(id)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:sourceProjectID)
            let destinationRows = try caseInsensitiveProjectMatches(task.project)
            if let exact = try projectRow(named:task.project).map(decodedProject) {
                try requireAuthorizationUnlocked(.editProjectTasks,projectID:exact.id)
            } else if destinationRows.count == 1 {
                try requireAuthorizationUnlocked(.editProjectTasks,projectID:destinationRows[0].id)
            } else if destinationRows.isEmpty {
                try requireAuthorizationUnlocked(.createProject)
            }
            let beforeTask = try db.rows("SELECT * FROM tasks WHERE id=?",[.int(id)]).first
                .map { try decode(PlannerTask.self,row:$0) }
            let beforePlanning = try taskPlanningUnlocked(taskID:id)
            let inheritedChildIDs = try directChildIDs(of:id)
            let sprintAssignmentsBefore = try Dictionary(uniqueKeysWithValues:
                ([id] + inheritedChildIDs).compactMap { taskID -> (Int64,TeamEntityID)? in
                    try taskSprintUnlocked(taskID:taskID).map { (taskID,$0.sprintID) }
                }
            )
            var commentIDsBefore:[Int64:[TeamEntityID]] = [:]
            for taskID in [id] + inheritedChildIDs {
                let values = try db.rows(
                    "SELECT id FROM project_comments WHERE task_id=? ORDER BY created_at,rowid",
                    [.int(taskID)]
                ).compactMap { ($0["id"] as? String).flatMap(TeamEntityID.init(storageValue:)) }
                if !values.isEmpty { commentIDsBefore[taskID] = values }
            }
            try updateTaskUnlocked(id:id,task:task,allowsArchived:stateChange != nil)
            if let stateChange { try applyTaskStateChangeUnlocked(id:id,change:stateChange) }
            let destinationProjectID = try projectIDForTaskUnlocked(id)
            let afterTask = try db.rows("SELECT * FROM tasks WHERE id=?",[.int(id)]).first
                .map { try decode(PlannerTask.self,row:$0) }
            let afterPlanning = try taskPlanningUnlocked(taskID:id)
            if beforeTask != afterTask || beforePlanning != afterPlanning {
                let correlationID = TeamEntityID().storageValue
                let auditStamp = PlannerClock.now()
                let details:[String:Any] = [
                    "operation":"update","sourceProjectID":sourceProjectID,
                    "destinationProjectID":destinationProjectID,"correlationID":correlationID
                ]
                var delta = planningActivityChanges(
                    before:beforePlanning,after:afterPlanning,
                    beforeTask:beforeTask,afterTask:afterTask
                )
                if let beforeTask,let afterTask,beforeTask.project != afterTask.project {
                    delta.changes["projectID"] = ActivityFieldChange(
                        oldValue:String(sourceProjectID),newValue:String(destinationProjectID)
                    )
                    delta.action = .moved
                }
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:sourceProjectID,targetKind:"task",
                    targetID:String(id),details:details,occurredAt:auditStamp,
                    activityAction:delta.action,changedFields:delta.changes
                )
                if sourceProjectID != destinationProjectID {
                    try recordProjectAuditUnlocked(
                        action:.editProjectTasks,projectID:destinationProjectID,targetKind:"task",
                        targetID:String(id),details:details,occurredAt:auditStamp,
                        activityAction:delta.action,changedFields:delta.changes
                    )
                    let inheritedChanges = [
                        "projectID":ActivityFieldChange(
                            oldValue:String(sourceProjectID),newValue:String(destinationProjectID)
                        )
                    ]
                    let inheritedDetails:[String:Any] = [
                        "operation":"inheritProjectFromParent","parentID":id,
                        "sourceProjectID":sourceProjectID,
                        "destinationProjectID":destinationProjectID,
                        "correlationID":correlationID
                    ]
                    for childID in inheritedChildIDs {
                        try recordProjectAuditUnlocked(
                            action:.editProjectTasks,projectID:sourceProjectID,targetKind:"task",
                            targetID:String(childID),details:inheritedDetails,occurredAt:auditStamp,
                            activityAction:.moved,changedFields:inheritedChanges
                        )
                        try recordProjectAuditUnlocked(
                            action:.editProjectTasks,projectID:destinationProjectID,targetKind:"task",
                            targetID:String(childID),details:inheritedDetails,occurredAt:auditStamp,
                            activityAction:.moved,changedFields:inheritedChanges
                        )
                    }
                    for taskID in sprintAssignmentsBefore.keys.sorted() {
                        guard let sprintID = sprintAssignmentsBefore[taskID] else { continue }
                        let sprintDetails:[String:Any] = [
                            "operation":"clearSprintForProjectMove",
                            "sourceProjectID":sourceProjectID,
                            "destinationProjectID":destinationProjectID,
                            "correlationID":correlationID
                        ]
                        let sprintChanges = [
                            "sprintID":ActivityFieldChange(
                                oldValue:sprintID.storageValue,newValue:nil
                            )
                        ]
                        for projectID in [sourceProjectID,destinationProjectID] {
                            try recordProjectAuditUnlocked(
                                action:.editProjectTasks,projectID:projectID,targetKind:"task",
                                targetID:String(taskID),details:sprintDetails,
                                occurredAt:auditStamp,activityAction:.sprintChanged,
                                changedFields:sprintChanges
                            )
                        }
                    }
                    for taskID in commentIDsBefore.keys.sorted() {
                        for commentID in commentIDsBefore[taskID] ?? [] {
                            try recordProjectAuditUnlocked(
                                action:.editProjectTasks,projectID:sourceProjectID,
                                targetKind:"comment",targetID:commentID.storageValue,
                                details:[
                                    "operation":"detachCommentForProjectMove",
                                    "sourceProjectID":sourceProjectID,
                                    "destinationProjectID":destinationProjectID,
                                    "correlationID":correlationID
                                ],occurredAt:auditStamp,activityAction:.commentUpdated,
                                changedFields:[
                                    "taskID":ActivityFieldChange(
                                        oldValue:String(taskID),newValue:nil
                                    )
                                ]
                            )
                        }
                    }
                }
            }
        } }
    }
    public func setStatus(id:Int64,status:String) throws {
        try validID(id)
        try locked { try db.transaction {
            let projectID = try projectIDForTaskUnlocked(id)
            try requireAuthorizationUnlocked(.editProjectTasks,projectID:projectID)
            let before = try db.rows(
                "SELECT status FROM tasks WHERE id=? LIMIT 1",[.int(id)]
            ).first?["status"] as? String
            try setTaskStatusUnlocked(id:id,status:status)
            if before != status {
                let activityAction:ActivityLogAction
                if status == "archived" { activityAction = .archived }
                else if before == "archived" { activityAction = .restored }
                else { activityAction = .statusChanged }
                try recordProjectAuditUnlocked(
                    action:.editProjectTasks,projectID:projectID,targetKind:"task",
                    targetID:String(id),details:["operation":"setStatus","status":status],
                    activityAction:activityAction,changedFields:[
                        "status":ActivityFieldChange(oldValue:before,newValue:status)
                    ]
                )
            }
        } }
    }
    public func discardDraft(id:Int64) throws {
        try validID(id)
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            guard let status = try db.rows(
                "SELECT status FROM drafts WHERE id=? LIMIT 1",[.int(id)]
            ).first?["status"] as? String,status == "pending" else { return }
            try db.run("UPDATE drafts SET status='discarded' WHERE id=?",[.int(id)])
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceData,projectID:nil,targetKind:"draft",
                targetID:String(id),details:["operation":"discard"]
            )
        } }
    }
    private func planUnlocked(day:String) throws -> DayPlan? {
        guard let raw = try db.rows(
            "SELECT plan_json FROM plans WHERE day=?",[.text(day)]
        ).first?["plan_json"] as? String else { return nil }
        return try decoder.decode(DayPlan.self,from:Data(raw.utf8))
    }
    /// Resolves every project named or referenced by task identity in a saved
    /// plan. `nil` means the payload is stale/corrupt and therefore must never
    /// be exposed through a restricted principal.
    private func projectIDsReferencedByPlanUnlocked(_ plan:DayPlan) throws -> Set<Int64>? {
        var projectNames = Set<String>()
        if !plan.project.isEmpty { projectNames.insert(plan.project) }
        for block in plan.blocks {
            if let project = block.project,!project.isEmpty { projectNames.insert(project) }
        }
        let taskIDs = Set(plan.blocks.compactMap(\.task_id) + plan.remaining.map(\.task_id))
        for taskID in taskIDs {
            guard let project = try db.rows(
                "SELECT project FROM tasks WHERE id=? LIMIT 1",[.int(taskID)]
            ).first?["project"] as? String else { return nil }
            projectNames.insert(project)
        }
        var result = Set<Int64>()
        for name in projectNames {
            guard let project = try projectRow(named:name).map(decodedProject) else { return nil }
            result.insert(project.id)
        }
        return result
    }
    private func planIsReadableUnlocked(_ plan:DayPlan) throws -> Bool {
        if currentAuthorizationPrincipal == .localAdministrator { return true }
        guard let projectIDs = try projectIDsReferencedByPlanUnlocked(plan),!projectIDs.isEmpty else {
            return false
        }
        for projectID in projectIDs where
            !(try authorizationDecisionUnlocked(for:.viewProject,projectID:projectID)).isAllowed {
            return false
        }
        return true
    }
    /// A saved plan may outlive one of the projects or tasks referenced by its
    /// JSON payload.  Such rows, and genuinely workspace-wide empty plans,
    /// have no safe project scope and can therefore only be replaced or
    /// removed by the local workspace administrator.
    private func authorizeSavedPlanMutationUnlocked(
        day:String
    ) throws -> (plan:DayPlan?,projectIDs:Set<Int64>,usesWorkspaceScope:Bool)? {
        guard let raw = try db.rows(
            "SELECT plan_json FROM plans WHERE day=? LIMIT 1",[.text(day)]
        ).first?["plan_json"] as? String else { return nil }
        guard let plan = try? decoder.decode(DayPlan.self,from:Data(raw.utf8)),
              plan.day == day else {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            return (nil,[],true)
        }
        guard let projectIDs = try projectIDsReferencedByPlanUnlocked(plan) else {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            return (nil,[],true)
        }
        guard !projectIDs.isEmpty else {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            return (plan,[],true)
        }
        for projectID in projectIDs.sorted() {
            try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
        }
        return (plan,projectIDs,false)
    }
    private func dayPlansAreSemanticallyEqual(_ lhs:DayPlan,_ rhs:DayPlan) -> Bool {
        var lhs = lhs
        lhs.saved_at = rhs.saved_at
        return lhs == rhs
    }
    public func plan(day:String) throws -> DayPlan? {
        let day = try Validation.day(day)
        return try locked {
            guard let plan = try planUnlocked(day:day) else { return nil }
            return try planIsReadableUnlocked(plan) ? plan : nil
        }
    }
    public func snapshot(day:String,messageLimit:Int = 80) throws -> PlannerStoreSnapshot {
        let day = try Validation.day(day)
        return try locked { try db.readTransaction {
            let visibleProjectIDs = try readableProjectIDsUnlocked()
            let projects = try db.rows(projectSelectSQL+" ORDER BY projects.name,projects.id")
                .map(decodedProject).filter { visibleProjectIDs.contains($0.id) }
            readCheckpointForTesting?("snapshot.projects")
            let materials = try db.rows(
                "SELECT * FROM project_materials ORDER BY project_id,position,id"
            ).map(decodedProjectMaterial).filter { visibleProjectIDs.contains($0.project_id) }
            let visibleNames = Set(projects.map(\.name))
            let allTasks = try decodedTasks().filter { visibleNames.contains($0.project) }
            let dayPlan:DayPlan?
            if let plan = try planUnlocked(day:day),try planIsReadableUnlocked(plan) {
                dayPlan = plan
            } else { dayPlan = nil }
            return PlannerStoreSnapshot(
                projects:projects,
                project_materials:materials,
                project_planning:try allProjectPlanningUnlocked()
                    .filter { visibleProjectIDs.contains($0.project.id) },
                tasks:allTasks,
                messages:currentAuthorizationPrincipal == .localAdministrator
                    ? try messagesUnlocked(limit:messageLimit) : [],
                day_plan:dayPlan,
                team_directory:try teamDirectoryUnlocked()
            )
        } }
    }
    private func taskIsEligibleForDayPlan(_ task:PlannerTask,day:String) throws -> Bool {
        guard let projectRow = try projectRow(named:task.project) else {
            throw PlannerError.storage("Для задачи не найден проект.")
        }
        let project = try decodedProject(projectRow)
        guard project.state == .active,!project.isArchived else { return false }
        let planning = try taskPlanningUnlocked(taskID:task.id)
        guard planning.manual_block_reason.isEmpty else { return false }
        guard planning.start_date.isEmpty || planning.start_date <= day else { return false }
        guard planning.state != .backlog,planning.state != .paused else { return false }
        guard planning.schedule_mode != .milestone else { return false }
        let effectiveStageID:Int64?
        if let stageID = planning.stage_id {
            effectiveStageID = stageID
        } else if let parentID = task.parent_task_id {
            effectiveStageID = try taskPlanningUnlocked(taskID:parentID).stage_id
        } else {
            effectiveStageID = nil
        }
        if let stageID = effectiveStageID {
            guard let row = try db.rows("""
            SELECT COALESCE(controls.state,'automatic') AS state
            FROM project_stages stages
            LEFT JOIN project_stage_controls controls ON controls.stage_id=stages.id
            WHERE stages.id=? LIMIT 1
            """,[.int(stageID)]).first,
                  let rawState = row["state"] as? String,
                  let state = ProjectStageState(rawValue:rawState) else {
                throw PlannerError.storage("Повреждена связь задачи с этапом проекта.")
            }
            guard state == .automatic || state == .active else { return false }
        }
        let unfinishedPredecessor = try db.rows("""
        SELECT 1 AS found
        FROM task_dependencies dependency
        JOIN tasks predecessor ON predecessor.id=dependency.predecessor_task_id
        WHERE dependency.task_id=? AND predecessor.status!='done'
        LIMIT 1
        """,[.int(task.id)])
        return unfinishedPredecessor.isEmpty
    }
    @discardableResult public func savePlan(_ settings:PlanSettings) throws -> DayPlan {
        try locked { try db.transaction {
            let day = try Validation.day(settings.day)
            // Authorize the row which is about to be replaced before looking
            // at the requested destination scope.  Without this check a
            // project member could overwrite a same-day plan owned by a
            // project they are not allowed to edit.
            let previous = try authorizeSavedPlanMutationUnlocked(day:day)
            let allowedProjectIDs:Set<Int64>
            if !settings.project.isEmpty {
                guard let project = try projectRow(named:settings.project).map(decodedProject) else {
                    throw PlannerError.invalid("Проект плана не найден.")
                }
                try requireAuthorizationUnlocked(.editTaskPlanning,projectID:project.id)
                allowedProjectIDs = [project.id]
            } else if currentAuthorizationPrincipal == .localAdministrator {
                allowedProjectIDs = try readableProjectIDsUnlocked()
            } else {
                let readable = try readableProjectIDsUnlocked()
                allowedProjectIDs = try Set(readable.filter {
                    try authorizationDecisionUnlocked(
                        for:.editTaskPlanning,projectID:$0
                    ).isAllowed
                })
                if allowedProjectIDs.isEmpty {
                    if let projectID = readable.sorted().first {
                        try requireAuthorizationUnlocked(.editTaskPlanning,projectID:projectID)
                    }
                    throw PlannerError.authorizationDenied(deniedDecision(
                        action:.editTaskPlanning,projectID:nil,code:.membershipMissing,
                        reason:"Нет доступного проекта, задачи которого можно планировать."
                    ))
                }
            }
            let allowedNames = Set(try db.rows("SELECT id,name FROM projects").compactMap {
                row -> String? in
                guard let id = row["id"] as? Int64,allowedProjectIDs.contains(id) else { return nil }
                return row["name"] as? String
            })
            let visible = visibleTasks(from:try decodedTasks().filter {
                allowedNames.contains($0.project) &&
                    (settings.project.isEmpty || $0.project == settings.project)
            })
            let containerIDs = Set(visible.compactMap(\.parent_task_id))
            let candidates = visible.filter {
                $0.status == "todo" && !containerIDs.contains($0.id)
            }
            let tasks = try candidates.filter { try taskIsEligibleForDayPlan($0,day:day) }
            let plan = try Scheduler.make(tasks:tasks,settings:settings)
            guard let referencedProjectIDs = try projectIDsReferencedByPlanUnlocked(plan) else {
                throw PlannerError.storage("Не удалось определить область нового плана дня.")
            }
            let newUsesWorkspaceScope = referencedProjectIDs.isEmpty
            if newUsesWorkspaceScope {
                // A truly global empty plan cannot inherit permissions from a
                // project.  Keep it in the workspace-administrator scope.
                try requireAuthorizationUnlocked(.manageWorkspaceData)
            }
            if let previousPlan = previous?.plan,
               dayPlansAreSemanticallyEqual(previousPlan,plan) {
                return previousPlan
            }
            try db.run("INSERT INTO plans(day,plan_json) VALUES(?,?) ON CONFLICT(day) DO UPDATE SET plan_json=excluded.plan_json",
                       [.text(plan.day),.text(try json(plan))])
            // A replacement affects both sides of a cross-project move.  Log
            // the union once per project and correlate the rows so each feed
            // retains a complete, non-duplicated history.
            let auditProjectIDs = previous?.projectIDs.union(referencedProjectIDs)
                ?? referencedProjectIDs
            let workspaceEventRequired = (previous?.usesWorkspaceScope ?? false) ||
                newUsesWorkspaceScope
            let auditStamp = PlannerClock.now()
            let eventCount = auditProjectIDs.count + (workspaceEventRequired ? 1 : 0)
            let correlationID = eventCount > 1 ? TeamEntityID().storageValue : nil
            var auditDetails:[String:Any] = [
                "operation":"save","allProjects":settings.project.isEmpty
            ]
            if let correlationID { auditDetails["correlationID"] = correlationID }
            if workspaceEventRequired {
                try recordProjectAuditUnlocked(
                    action:.manageWorkspaceData,projectID:nil,targetKind:"dayPlan",
                    targetID:plan.day,details:auditDetails,occurredAt:auditStamp,
                    workspaceID:defaultWorkspaceIDUnlocked()
                )
            }
            for projectID in auditProjectIDs.sorted() {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:projectID,targetKind:"dayPlan",
                    targetID:plan.day,details:auditDetails,
                    occurredAt:auditStamp
                )
            }
            return plan
        } }
    }
    public func deletePlan(day:String) throws {
        let day = try Validation.day(day)
        try locked { try db.transaction {
            guard let scope = try authorizeSavedPlanMutationUnlocked(day:day) else {
                if currentAuthorizationPrincipal != .localAdministrator {
                    try requireAuthorizationUnlocked(.manageWorkspaceData)
                }
                return
            }
            try db.run("DELETE FROM plans WHERE day=?",[.text(day)])
            let auditStamp = PlannerClock.now()
            if scope.usesWorkspaceScope {
                try recordProjectAuditUnlocked(
                    action:.manageWorkspaceData,projectID:nil,targetKind:"dayPlan",
                    targetID:day,details:["operation":"delete"],occurredAt:auditStamp,
                    workspaceID:defaultWorkspaceIDUnlocked()
                )
            }
            for projectID in scope.projectIDs.sorted() {
                try recordProjectAuditUnlocked(
                    action:.editTaskPlanning,projectID:projectID,targetKind:"dayPlan",
                    targetID:day,details:["operation":"delete"],occurredAt:auditStamp
                )
            }
        } }
    }
    private static func recoveryStamp(_ date:Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier:.gregorian)
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT:0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        return formatter.string(from:date)
    }
    private static func recoveryDate(_ value:String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier:.gregorian)
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT:0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        formatter.isLenient = false
        return formatter.date(from:value)
    }
    private static func automaticBackupDate(_ url:URL) -> Date? {
        let name = url.lastPathComponent
        let prefix = "automatic-",suffix = ".sqlite3"
        guard name.hasPrefix(prefix),name.hasSuffix(suffix) else { return nil }
        let rest = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        guard rest.count > 20 else { return nil }
        let stamp = String(rest.prefix(19))
        guard rest.dropFirst(19).first == "-" else { return nil }
        return recoveryDate(stamp)
    }
    @discardableResult public func createAutomaticBackupIfNeeded(
        in directory:URL,policy:AutomaticBackupPolicy = .standard,now:Date = Date()
    ) throws -> AutomaticBackupResult {
        guard directory.isFileURL,policy.minimumInterval >= 0,policy.minimumInterval.isFinite,
              (1...365).contains(policy.maximumCount) else {
            throw PlannerError.invalid("Некорректная политика автоматических резервных копий.")
        }
        return try locked {
            try validateSQLiteFileIdentity(fileIdentity,at:url)
            let sourceMetadata = try pathMetadata(at:url)
            guard sourceMetadata.mode == mode_t(S_IFREG),sourceMetadata.links == 1 else {
                throw PlannerError.storage("Файл базы имеет дополнительные ссылки. Автоматическая копия отменена.")
            }
            try SecureDestination.ensurePrivateDirectory(at:directory)
            let fm = FileManager.default
            let existing = try fm.contentsOfDirectory(
                at:directory,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles]
            ).compactMap { candidate -> (URL,Date)? in
                guard SecureDestination.isOwnedRegularFile(at:candidate),
                      let date = Self.automaticBackupDate(candidate) else { return nil }
                return (candidate,date)
            }.sorted { lhs,rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.lastPathComponent > rhs.0.lastPathComponent
            }
            func prune(_ candidates:[(URL,Date)]) -> [URL] {
                var removed:[URL] = []
                for item in candidates.dropFirst(policy.maximumCount) {
                    guard SecureDestination.isOwnedRegularFile(at:item.0) else { continue }
                    do { try fm.removeItem(at:item.0); removed.append(item.0) }
                    catch { /* Retention is best effort; never discard a valid fresh backup. */ }
                }
                return removed
            }
            // A timestamp in a managed-looking filename is not proof that a
            // usable backup exists.  Ignore future dates after a wall-clock
            // rollback and validate the newest eligible snapshot before it may
            // suppress creation of a fresh backup. A valid snapshot from a
            // previous database generation is not current for this store.
            if let latest = existing.first(where:{ $0.1 <= now }),
               now.timeIntervalSince(latest.1) < policy.minimumInterval,
               let preview = try? Self.inspectSQLiteRestore(at:latest.0),
               case .valid(let databaseID) = try db.databaseIDState(),
               preview.summary.databaseID == databaseID {
                // Retention is independent from snapshot creation. In
                // particular, lowering maximumCount must take effect even while
                // the newest valid snapshot is still inside minimumInterval.
                // The snapshot which just passed semantic validation must be
                // retained even when a future-dated or otherwise unusable
                // managed-looking file sorts ahead of it.  Put the protected
                // snapshot first before applying count-based retention.
                let retentionOrder = [latest] + existing.filter { $0.0 != latest.0 }
                if !prune(retentionOrder).isEmpty {
                    try SecureDestination.syncDirectory(at:directory)
                }
                return .skipped(latest:latest.0)
            }
            let destination = directory.appendingPathComponent(
                "automatic-\(Self.recoveryStamp(now))-\(UUID().uuidString).sqlite3"
            )
            try db.backup(to:destination)
            do {
                let candidate = try PlannerStore(url:destination,backupBeforeNative:false)
                _ = try candidate.validateRecoveryCandidate()
            } catch {
                if SecureDestination.isOwnedRegularFile(at:destination) {
                    try? fm.removeItem(at:destination)
                }
                throw PlannerError.storage("Автоматическая копия не прошла проверку: \(error.localizedDescription)")
            }
            let retained = [(destination,now)] + existing
            let removed = prune(retained)
            try SecureDestination.syncDirectory(at:directory)
            return .created(url:destination,removed:removed)
        }
    }

    private static func withPreparedSQLiteCandidate<T>(
        _ source:URL,excluding excludedIdentity:SQLiteFileIdentity? = nil,
        expectedByteCount:Int64? = nil,expectedSHA256:String? = nil,
        checkpoint:(@Sendable (String) throws -> Void)? = nil,
        _ body:(PlannerStore,Int,RegularFileCopy) throws -> T
    ) throws -> T {
        guard source.isFileURL else { throw PlannerError.invalid("Выбери локальный файл SQLite.") }
        guard (expectedByteCount == nil) == (expectedSHA256 == nil) else {
            throw PlannerError.invalid("Для проверки SQLite нужны одновременно размер и SHA-256.")
        }
        if let expectedByteCount,let expectedSHA256 {
            guard expectedByteCount >= 0,
                  expectedSHA256.count == 64,
                  expectedSHA256.allSatisfy({ $0.isHexDigit }) else {
                throw PlannerError.invalid("Некорректный отпечаток подтверждённой SQLite-копии.")
            }
        }
        let sourceIdentity = try sqliteFileIdentity(at:source)
        if sourceIdentity == excludedIdentity {
            throw PlannerError.invalid("Рабочую базу нельзя использовать как собственную резервную копию.")
        }
        guard try !sqliteSidecarsExist(nextTo:source) else {
            throw PlannerError.storage("Выбран активный файл SQLite. Сначала создай согласованную резервную копию.")
        }
        try checkpoint?("candidate.afterSidecarPreflight")
        let fm = FileManager.default
        let temporaryDirectory = fm.temporaryDirectory.appendingPathComponent(
            "AndreyPlanner-restore-\(UUID().uuidString)",isDirectory:true
        )
        try fm.createDirectory(at:temporaryDirectory,withIntermediateDirectories:false,
                               attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:temporaryDirectory) }
        let stagedURL = temporaryDirectory.appendingPathComponent("candidate.sqlite3")
        let copied = try SecureDestination.withExclusiveFile(at:stagedURL) { descriptor in
            try SecureDestination.copyContents(of:source,to:descriptor)
        }
        guard copied.identity == sourceIdentity else {
            throw PlannerError.storage("Файл резервной копии был заменён перед чтением.")
        }
        try validateSQLiteFileIdentity(sourceIdentity,at:source)
        guard try !sqliteSidecarsExist(nextTo:source) else {
            throw PlannerError.storage(
                "Во время чтения выбранной SQLite появился WAL или журнал; используй согласованную резервную копию."
            )
        }
        if let expectedByteCount,let expectedSHA256,
           (copied.size != expectedByteCount || copied.sha256 != expectedSHA256.lowercased()) {
            throw PlannerError.storage(
                "Файл SQLite изменился после предварительной проверки. Подтверди восстановление заново."
            )
        }
        // The staged copy is private and disposable. Open it read-write so a
        // snapshot whose source used WAL can create its own empty sidecars while
        // SQLite normalizes the copied database before migration/validation.
        let raw = try SQLiteConnection(url:stagedURL,create:false)
        let sourceVersion = (try raw.rows("PRAGMA user_version").first?["user_version"] as? Int64) ?? -1
        guard (0...plannerSchemaVersion).contains(sourceVersion) else {
            throw PlannerError.storage("Версия выбранной базы не поддерживается этим планировщиком.")
        }
        let candidate = try PlannerStore(url:stagedURL,backupBeforeNative:false)
        _ = try candidate.validateRecoveryCandidate()
        return try body(candidate,Int(sourceVersion),copied)
    }
    public static func inspectSQLiteRestore(at source:URL) throws -> SQLiteRestorePreview {
        try withPreparedSQLiteCandidate(source) { candidate,sourceVersion,copied in
            let summary = try candidate.validateRecoveryCandidate()
            return SQLiteRestorePreview(
                sourceVersion:sourceVersion,finalVersion:Int(plannerSchemaVersion),
                requiresMigration:sourceVersion != Int(plannerSchemaVersion),summary:summary,
                sourceByteCount:copied.size,sourceSHA256:copied.sha256
            )
        }
    }
    private static func recoveryDirectory(for databaseURL:URL,requested:URL?) throws -> URL {
        let directory = requested ?? databaseURL.deletingLastPathComponent()
            .appendingPathComponent("Backups/Recovery",isDirectory:true)
        guard directory.isFileURL else { throw PlannerError.invalid("Каталог восстановления должен быть локальным.") }
        try SecureDestination.ensurePrivateDirectory(at:directory)
        return directory
    }
    private static func emergencyURL(in directory:URL,now:Date = Date()) -> URL {
        directory.appendingPathComponent(
            "before-restore-\(recoveryStamp(now))-\(UUID().uuidString).sqlite3"
        )
    }
    private static let sqliteSidecarSuffixes = ["-wal","-shm","-journal"]
    private static func sqliteSidecarsExist(nextTo targetURL:URL) throws -> Bool {
        for suffix in sqliteSidecarSuffixes {
            let sidecar = URL(fileURLWithPath:targetURL.path+suffix)
            if try SecureDestination.regularMetadataIfPresent(at:sidecar) != nil { return true }
        }
        return false
    }
    private static func validatePhysicalSQLiteSnapshot(at url:URL) throws {
        // Recovery snapshots are private app-owned files. A read-write handle is
        // required for a consistent backup whose persisted journal mode is WAL,
        // because SQLite may need to create fresh empty sidecars while opening it.
        let snapshot = try SQLiteConnection(url:url,create:false)
        try snapshot.validatePhysicalIntegrity()
    }
    private static func writeCurrentNativeMarker(database:SQLiteConnection,databaseURL:URL) throws {
        guard case .valid(let databaseID) = try database.databaseIDState() else {
            throw PlannerError.storage("После восстановления отсутствует идентификатор базы.")
        }
        let marker = databaseURL.deletingLastPathComponent().appendingPathComponent(".native-v16-initialized")
        try nativeMarkerData(databaseID:databaseID).write(to:marker,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:marker.path)
        try SecureDestination.syncDirectory(at:marker.deletingLastPathComponent())
    }
    private func writeCurrentNativeMarker() throws {
        try Self.writeCurrentNativeMarker(database:db,databaseURL:url)
    }
    private func appendRecoveryActivity() throws {
        try locked { try db.transaction {
            try recordProjectAuditUnlocked(
                action:.manageWorkspaceData,projectID:nil,targetKind:"workspace",
                details:["operation":"restore"],activitySource:.recovery,
                activityAction:.restored
            )
        } }
    }
    private func replaceLiveDatabase(with candidate:PlannerStore,
                                     emergencyDirectory requested:URL?) throws -> SQLiteRestoreResult {
        try locked {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            return try db.withRecoveryWriterExclusion {
                try validateSQLiteFileIdentity(fileIdentity,at:url)
                let metadata = try pathMetadata(at:url)
                guard metadata.mode == mode_t(S_IFREG),metadata.links == 1 else {
                    throw PlannerError.storage("Рабочая база имеет дополнительные ссылки. Восстановление отменено.")
                }
                let directory = try Self.recoveryDirectory(for:url,requested:requested)
                let emergency = Self.emergencyURL(in:directory)
                try db.backup(to:emergency)
                do {
                    try Self.validatePhysicalSQLiteSnapshot(at:emergency)
                } catch {
                    if SecureDestination.isOwnedRegularFile(at:emergency) { try? FileManager.default.removeItem(at:emergency) }
                    throw PlannerError.storage("Аварийная копия физически повреждена; рабочая база не изменена: \(error.localizedDescription)")
                }
                try recoveryCheckpointForTesting?("restore.afterEmergencyBackup")
                do {
                    try db.replaceContents(from:candidate.db)
                    try recoveryCheckpointForTesting?("restore.afterReplace")
                    try validateSQLiteFileIdentity(fileIdentity,at:url)
                    let summary = try validateRecoveryCandidateUnlocked()
                    try writeCurrentNativeMarker()
                    return SQLiteRestoreResult(emergencyBackupURL:emergency,restored:summary)
                } catch {
                    let restoreError = error
                    do {
                        let rollback = try SQLiteConnection(url:emergency,create:false)
                        try rollback.validatePhysicalIntegrity()
                        try db.replaceContents(from:rollback)
                        try validateSQLiteFileIdentity(fileIdentity,at:url)
                        try db.validatePhysicalIntegrity()
                        try writeCurrentNativeMarker()
                    } catch {
                        throw PlannerError.storage(
                            "Восстановление и автоматический откат не удались. Не изменяй файлы и используй аварийную копию \(emergency.path). Ошибка отката: \(error.localizedDescription)"
                        )
                    }
                    throw PlannerError.storage(
                        "Восстановление отменено, исходная база возвращена из аварийной копии \(emergency.path): \(restoreError.localizedDescription)"
                    )
                }
            }
        }
    }
    @discardableResult public func restoreSQLite(
        from source:URL,emergencyDirectory:URL? = nil,
        expectedByteCount:Int64? = nil,expectedSHA256:String? = nil
    ) throws -> SQLiteRestoreResult {
        try Self.withPreparedSQLiteCandidate(
            source,excluding:fileIdentity,expectedByteCount:expectedByteCount,
            expectedSHA256:expectedSHA256,checkpoint:recoveryCheckpointForTesting
        ) { candidate,_,_ in
            try candidate.appendRecoveryActivity()
            return try replaceLiveDatabase(with:candidate,emergencyDirectory:emergencyDirectory)
        }
    }
    /// Recovery entry point used when normal `PlannerStore` initialization has
    /// failed and the UI therefore has no live store instance.  A valid SQLite
    /// target still uses the online backup API; an unreadable target is first
    /// preserved byte-for-byte and then replaced through its anchored inode.
    @discardableResult public static func restoreSQLite(
        at targetURL:URL,from source:URL,emergencyDirectory:URL? = nil,
        expectedByteCount:Int64? = nil,expectedSHA256:String? = nil,
        authorizationPrincipal:ProjectAuthorizationPrincipal = .localAdministrator
    ) throws -> SQLiteRestoreResult {
        guard authorizationPrincipal == .localAdministrator else {
            throw PlannerError.authorizationDenied(ProjectAuthorizationDecision(
                action:.manageWorkspaceData,principal:authorizationPrincipal,projectID:nil,
                isAllowed:false,reasonCode:.administratorRequired,
                reason:"Восстановление всей базы доступно только локальному администратору."
            ))
        }
        guard targetURL.isFileURL else { throw PlannerError.invalid("Рабочая база должна быть локальным файлом.") }
        let targetIdentity = try sqliteFileIdentity(at:targetURL)
        let targetMetadata = try pathMetadata(at:targetURL)
        guard targetMetadata.mode == mode_t(S_IFREG),targetMetadata.links == 1 else {
            throw PlannerError.storage("Рабочая база заменена ссылкой или имеет дополнительные жёсткие ссылки.")
        }
        return try withPreparedSQLiteCandidate(
            source,excluding:targetIdentity,expectedByteCount:expectedByteCount,
            expectedSHA256:expectedSHA256
        ) { candidate,_,_ in
            try candidate.appendRecoveryActivity()
            let directory = try recoveryDirectory(for:targetURL,requested:emergencyDirectory)
            let emergency = emergencyURL(in:directory)

            // Probe read-only first. A read-write open is allowed only after
            // SQLite has proved that the main file and any WAL form a readable,
            // physically consistent snapshot. This avoids SQLite truncating an
            // unrelated/stale sidecar next to a non-database file.
            let sqliteIsReadable:Bool
            do {
                var probe:SQLiteConnection? = try SQLiteConnection(
                    url:targetURL,create:false,readOnly:true
                )
                probe!.setBusyTimeout(milliseconds:0)
                try probe!.validatePhysicalIntegrity()
                try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
                probe = nil
                sqliteIsReadable = true
            } catch let probeError {
                // A raw fallback is acceptable only when SQLite cannot open the
                // main file and no journal/WAL evidence exists. Sidecars are
                // never copied, renamed or unlinked based on path metadata.
                guard try !sqliteSidecarsExist(nextTo:targetURL) else {
                    throw PlannerError.storage(
                        "Рабочую SQLite не удалось открыть, а рядом есть WAL или журнал. " +
                        "Восстановление остановлено без изменений: \(probeError.localizedDescription)"
                    )
                }
                sqliteIsReadable = false
            }

            if sqliteIsReadable {
                let liveConnection = try SQLiteConnection(url:targetURL,create:false)
                return try liveConnection.withRecoveryWriterExclusion(connectionWillClose:true) {
                try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
                try liveConnection.backup(to:emergency)
                do {
                    try validatePhysicalSQLiteSnapshot(at:emergency)
                } catch {
                    if SecureDestination.isOwnedRegularFile(at:emergency) {
                        try? FileManager.default.removeItem(at:emergency)
                    }
                    throw PlannerError.storage(
                        "Аварийная копия SQLite не прошла физическую проверку; рабочая база не изменена: \(error.localizedDescription)"
                    )
                }

                let restoredSummary = try candidate.validateRecoveryCandidate()
                do {
                    try liveConnection.replaceContents(from:candidate.db)
                    try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
                    try liveConnection.validatePhysicalIntegrity()
                    try writeCurrentNativeMarker(database:liveConnection,databaseURL:targetURL)
                    return SQLiteRestoreResult(emergencyBackupURL:emergency,restored:restoredSummary)
                } catch {
                    let restoreError = error
                    do {
                        let emergencyConnection = try SQLiteConnection(url:emergency,create:false)
                        try emergencyConnection.validatePhysicalIntegrity()
                        try liveConnection.replaceContents(from:emergencyConnection)
                        try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
                        try liveConnection.validatePhysicalIntegrity()
                        try writeCurrentNativeMarker(database:liveConnection,databaseURL:targetURL)
                    } catch {
                        throw PlannerError.storage(
                            "Восстановление и автоматический откат не удались. Сохрани аварийную копию \(emergency.path). Ошибка отката: \(error.localizedDescription)"
                        )
                    }
                    throw PlannerError.storage(
                        "Восстановление отменено; исходная база возвращена из аварийной копии \(emergency.path): \(restoreError.localizedDescription)"
                    )
                }
                }
            }

            // SQLite could not parse/open the main file and no sidecars were
            // present. Preserve its exact bytes before the anchored raw fallback.
            let copiedMetadata = try SecureDestination.withExclusiveFile(at:emergency) { descriptor in
                try SecureDestination.copyContents(of:targetURL,to:descriptor)
            }
            guard copiedMetadata.identity == targetIdentity else {
                throw PlannerError.storage("Рабочая база была заменена перед созданием аварийной копии.")
            }
            try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
            guard try !sqliteSidecarsExist(nextTo:targetURL) else {
                if SecureDestination.isOwnedRegularFile(at:emergency) {
                    try? FileManager.default.removeItem(at:emergency)
                }
                throw PlannerError.storage(
                    "Во время подготовки появился WAL или журнал SQLite; восстановление остановлено без изменений."
                )
            }
            var restoredStore:PlannerStore?
            do {
                try SecureDestination.replaceRawContents(
                    of:targetURL,expectedIdentity:targetIdentity,with:candidate.url
                )
                try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
                restoredStore = try PlannerStore(url:targetURL,backupBeforeNative:false)
                let summary = try restoredStore!.validateRecoveryCandidate()
                try restoredStore!.writeCurrentNativeMarker()
                restoredStore = nil
                return SQLiteRestoreResult(emergencyBackupURL:emergency,restored:summary)
            } catch {
                let restoreError = error
                restoredStore = nil
                do {
                    guard try !sqliteSidecarsExist(nextTo:targetURL) else {
                        throw PlannerError.storage(
                            "После сбоя появился служебный файл SQLite; небезопасный побайтовый откат остановлен."
                        )
                    }
                    try SecureDestination.replaceRawContents(
                        of:targetURL,expectedIdentity:targetIdentity,with:emergency
                    )
                    try validateSQLiteFileIdentity(targetIdentity,at:targetURL)
                } catch {
                    throw PlannerError.storage(
                        "Восстановление и автоматический откат не удались. Сохрани аварийную копию \(emergency.path). Ошибка отката: \(error.localizedDescription)"
                    )
                }
                throw PlannerError.storage(
                    "Восстановление отменено; исходный файл возвращён из аварийной копии \(emergency.path): \(restoreError.localizedDescription)"
                )
            }
        }
    }
    private static func parseJSONImport(_ data:Data) throws -> ParsedPlannerJSON {
        guard !data.isEmpty,data.count <= 100 * 1024 * 1024 else {
            throw PlannerError.storage("JSON должен занимать от 1 байта до 100 МБ.")
        }
        let object:Any
        do { object = try JSONSerialization.jsonObject(with:data,options:[]) }
        catch { throw PlannerError.storage("Не удалось прочитать JSON: \(error.localizedDescription)") }
        guard let root = object as? [String:Any] else {
            throw PlannerError.storage("Корень JSON должен быть объектом экспорта Планировщика.")
        }
        let version = Int(try strictJSONInteger(root["schema_version"] as Any,field:"schema_version"))
        guard (8...plannerJSONFormatVersion).contains(version) else {
            throw PlannerError.storage("Поддерживается импорт JSON версий 8–\(plannerJSONFormatVersion).")
        }
        guard let exportedAt = root["exported_at"] as? String,PlannerClock.timestampDate(exportedAt) != nil else {
            throw PlannerError.storage("В JSON отсутствует корректное время экспорта.")
        }
        let tableNames:Set<String>
        switch version {
        case 8: tableNames = plannerJSONV8Tables
        case 9: tableNames = plannerJSONV9Tables
        case 10: tableNames = plannerJSONV10Tables
        case 11: tableNames = plannerJSONV11Tables
        case 12: tableNames = plannerJSONV12Tables
        case 13: tableNames = plannerJSONV13Tables
        case 14: tableNames = plannerJSONV14Tables
        case 15: tableNames = plannerJSONV15Tables
        case 16: tableNames = plannerJSONV16Tables
        default: throw PlannerError.storage("Версия JSON не поддерживается.")
        }
        var expectedKeys = tableNames.union(["project_materials","schema_version","exported_at"])
        if version >= 9 {
            expectedKeys.insert("format")
            guard root["format"] as? String == plannerJSONFormatName else {
                throw PlannerError.storage("JSON не является экспортом Планировщика.")
            }
        }
        let sourceDatabaseID:String?
        if let rawDatabaseID = root["database_id"] {
            guard let databaseID = rawDatabaseID as? String,isValidDatabaseID(databaseID) else {
                throw PlannerError.storage("JSON содержит некорректный идентификатор исходной базы.")
            }
            sourceDatabaseID = databaseID.lowercased()
            expectedKeys.insert("database_id")
        } else {
            sourceDatabaseID = nil
        }
        guard Set(root.keys) == expectedKeys else {
            let unexpected = Set(root.keys).subtracting(expectedKeys).sorted()
            let missing = expectedKeys.subtracting(root.keys).sorted()
            let detail = !missing.isEmpty ? "Отсутствуют: \(missing.joined(separator:", "))." :
                "Неизвестные поля: \(unexpected.joined(separator:", "))."
            throw PlannerError.storage("JSON имеет несовместимый состав. \(detail)")
        }
        var tables:[String:[[String:Any]]] = [:]
        var totalRows = 0
        for table in tableNames.sorted() {
            guard let rows = root[table] as? [[String:Any]] else {
                throw PlannerError.storage("Таблица \(table) в JSON должна быть массивом объектов.")
            }
            totalRows += rows.count
            guard totalRows <= 1_000_000 else {
                throw PlannerError.storage("JSON содержит слишком много строк.")
            }
            tables[table] = rows
        }
        guard let materials = root["project_materials"] as? [[String:Any]] else {
            throw PlannerError.storage("project_materials в JSON должен быть массивом объектов.")
        }
        totalRows += materials.count
        guard totalRows <= 1_000_000 else { throw PlannerError.storage("JSON содержит слишком много строк.") }
        let materialKeys:Set<String> = [
            "id","project_id","display_name","content_type","byte_size","file_identity",
            "position","created_at","updated_at"
        ]
        var materialPositions:[Int64:Set<Int64>] = [:]
        for row in materials {
            guard Set(row.keys) == materialKeys,
                  let displayName = row["display_name"] as? String,
                  let contentType = row["content_type"] as? String,
                  let identity = row["file_identity"] as? String,
                  let created = row["created_at"] as? String,PlannerClock.timestampDate(created) != nil,
                  let updated = row["updated_at"] as? String,PlannerClock.timestampDate(updated) != nil else {
                throw PlannerError.storage("В JSON повреждены безопасные метаданные материала.")
            }
            let id = try strictJSONInteger(row["id"] as Any,field:"project_materials.id")
            let projectID = try strictJSONInteger(row["project_id"] as Any,field:"project_materials.project_id")
            let byteSize = try strictJSONInteger(row["byte_size"] as Any,field:"project_materials.byte_size")
            let position = try strictJSONInteger(row["position"] as Any,field:"project_materials.position")
            guard id > 0,projectID > 0,byteSize >= 0,position >= 0,
                  (try? Validation.text(displayName,name:"Имя файла",limit:255,required:true)) == displayName,
                  (try? Validation.text(contentType,name:"Тип файла",limit:255)) == contentType,
                  (try? Validation.text(identity,name:"Идентификатор файла",limit:1024,required:true)) == identity,
                  materialPositions[projectID,default:[]].insert(position).inserted else {
                throw PlannerError.storage("Метаданные материалов в JSON не являются каноническими.")
            }
        }
        for positions in materialPositions.values where positions != Set(0..<Int64(positions.count)) {
            throw PlannerError.storage("Порядок материалов в JSON содержит пропуск.")
        }
        var warnings:[String] = []
        if version >= 16 {
            var materialProjectByID:[Int64:Int64] = [:]
            for row in materials {
                let id = try strictJSONInteger(row["id"] as Any,field:"project_materials.id")
                let projectID = try strictJSONInteger(
                    row["project_id"] as Any,field:"project_materials.project_id"
                )
                guard materialProjectByID.updateValue(projectID,forKey:id) == nil else {
                    throw PlannerError.storage("JSON содержит повторяющийся материал.")
                }
            }
            var removedCommentMaterialLinks = 0
            tables["project_comments"] = try (tables["project_comments"] ?? []).map { value in
                var row = value
                guard let json = row["material_links_json"] as? String,
                      let data = json.data(using:.utf8),
                      let refs = try? JSONDecoder().decode([Int64].self,from:data),
                      refs.count <= 100,
                      Set(refs).count == refs.count,
                      String(decoding:try JSONEncoder().encode(refs),as:UTF8.self) == json else {
                    throw PlannerError.storage("Ссылки комментария на материалы повреждены.")
                }
                let projectID = try strictJSONInteger(
                    row["project_id"] as Any,field:"project_comments.project_id"
                )
                guard refs.allSatisfy({ materialProjectByID[$0] == projectID }) else {
                    throw PlannerError.storage(
                        "Комментарий ссылается на отсутствующий материал или материал другого проекта."
                    )
                }
                removedCommentMaterialLinks += refs.count
                row["material_links_json"] = "[]"
                return row
            }
            if removedCommentMaterialLinks > 0 {
                warnings.append(
                    "Связи комментариев с материалами (\(removedCommentMaterialLinks)) удалены: JSON не содержит переносимых файлов."
                )
            }
        }
        if !materials.isEmpty {
            warnings.append("Связи с \(materials.count) материалами не импортируются из JSON; используй SQLite-копию или архив проекта с файлами.")
        }
        if version == 8 {
            var notes:[Int64:(body:String,updated:String)] = [:]
            for row in tables["project_notes"] ?? [] {
                let id = try strictJSONInteger(row["id"] as Any,field:"project_notes.id")
                guard let body = row["body"] as? String,let updated = row["updated_at"] as? String else {
                    throw PlannerError.storage("В JSON повреждена архивная заметка.")
                }
                notes[id] = (body,updated)
            }
            var synthesized:[[String:Any]] = []
            for row in tables["project_note_details"] ?? [] where row["status"] as? String == "archived" {
                let noteID = try strictJSONInteger(row["note_id"] as Any,field:"project_note_details.note_id")
                guard let note = notes[noteID] else {
                    throw PlannerError.storage("Архивная заметка в JSON не найдена.")
                }
                synthesized.append([
                    "note_id":NSNumber(value:noteID),
                    "previous_status":note.body.isEmpty ? "draft" : "active",
                    "archived_at":note.updated
                ])
            }
            if !synthesized.isEmpty {
                warnings.append("JSON v8 не хранит предыдущий статус архивных заметок; он восстановлен как черновик или активный по legacy-правилу.")
            }
            tables["project_note_archive_states"] = synthesized
        }
        if version < 10 {
            // Project archival was introduced by JSON v10. Older exports
            // contain only visible projects, so the faithful legacy default is
            // an empty lifecycle archive rather than a guessed state.
            tables["project_archive_states"] = []
        }
        if version < 16 {
            tables["project_discussion_states"] = []
            if version == 15 {
                tables["project_comments"] = (tables["project_comments"] ?? []).map { legacy in
                    var row = legacy
                    row["parent_comment_id"] = NSNull()
                    row["mentions_json"] = "[]"
                    row["member_links_json"] = "[]"
                    row["task_links_json"] = "[]"
                    row["stage_links_json"] = "[]"
                    row["material_links_json"] = "[]"
                    row["edited_at"] = NSNull()
                    row["deleted_at"] = NSNull()
                    return row
                }
            }
        }
        if version < 11 {
            warnings.append(
                "Командные связи отсутствуют в JSON v\(version); legacy-ответственные будут преобразованы в локальных участников с сохранением исходных строк."
            )
        } else if version == 11 {
            warnings.append(
                "Командный граф JSON v11 будет дополнен из legacy-полей; существующие UUID-связи останутся приоритетными."
            )
        }
        let legacyTeamNamespace:String
        if let sourceDatabaseID {
            legacyTeamNamespace = sourceDatabaseID
        } else {
            // Historical JSON did not carry database_id. Hash its canonical
            // content without exported_at so two exports of unchanged data do
            // not invent different migrated member UUIDs merely due to time.
            var stableRoot = root
            stableRoot.removeValue(forKey:"exported_at")
            let stableData = try JSONSerialization.data(
                withJSONObject:stableRoot,options:[.sortedKeys,.withoutEscapingSlashes]
            )
            legacyTeamNamespace = SHA256.hash(data:stableData)
                .map { String(format:"%02x",$0) }.joined()
        }
        return ParsedPlannerJSON(
            version:version,tables:tables,omittedMaterials:materials.count,
            warnings:warnings,legacyTeamNamespace:legacyTeamNamespace
        )
    }
    private static func sqlValue(_ value:Any,signature:SQLiteColumnSignature,
                                 table:String) throws -> SQLValue {
        if value is NSNull {
            let nullable:Set<String> = [
                "tasks.completed_at","drafts.task_id","events.task_id",
                "project_notes.stage_id","task_planning.stage_id",
                "team_workspaces.archived_at","team_members.avatar_data",
                "team_members.archived_at","project_team_scopes.archived_at",
                "project_memberships.archived_at","project_team_assignments.archived_at",
                "project_audit_events.project_id","project_audit_events.actor_member_id",
                "project_audit_events.target_id","activity_log.project_id",
                "activity_log.actor_member_id","activity_log.entity_id",
                "activity_log.correlation_id","project_comments.task_id",
                "project_comments.parent_comment_id","project_comments.author_member_id",
                "project_comments.edited_at","project_comments.deleted_at",
                "project_discussion_states.member_id",
                "project_discussion_states.last_read_at",
                "project_discussion_states.last_read_comment_id",
                "project_sprints.archived_previous_state"
            ]
            guard nullable.contains("\(table).\(signature.name)") else {
                throw PlannerError.storage("Поле \(table).\(signature.name) не может быть null.")
            }
            return .null
        }
        switch signature.type {
        case "INTEGER":return .int(try strictJSONInteger(value,field:"\(table).\(signature.name)"))
        case "TEXT":
            guard let text = value as? String else {
                throw PlannerError.storage("Поле \(table).\(signature.name) должно быть строкой.")
            }
            return .text(text)
        case "BLOB":
            guard let encoded = value as? String,let data = Data(base64Encoded:encoded),
                  !data.isEmpty,data.count <= 2 * 1024 * 1024 else {
                throw PlannerError.storage("Поле \(table).\(signature.name) содержит некорректные двоичные данные.")
            }
            return .blob(data)
        default:throw PlannerError.storage("JSON содержит неподдерживаемый тип поля.")
        }
    }
    private static func insertJSON(
        _ parsed:ParsedPlannerJSON,into candidate:PlannerStore,legacyTeamNamespace:String
    ) throws {
        try candidate.db.transaction {
            // A fresh current store bootstraps one workspace. JSON is a complete
            // replacement, so remove that bootstrap before replaying its graph.
            try candidate.db.run("DELETE FROM activity_log")
            try candidate.db.run("DELETE FROM project_team_assignments")
            try candidate.db.run("DELETE FROM project_memberships")
            try candidate.db.run("DELETE FROM project_team_scopes")
            try candidate.db.run("DELETE FROM team_members")
            try candidate.db.run("DELETE FROM team_workspaces")
            for table in plannerJSONImportOrder {
                guard let signatures = plannerSchema[table] else {
                    throw PlannerError.storage("Для таблицы \(table) отсутствует описание импорта.")
                }
                let columns = signatures.map(\.name)
                let expected = Set(columns)
                for row in parsed.tables[table] ?? [] {
                    guard Set(row.keys) == expected else {
                        throw PlannerError.storage("Строка таблицы \(table) имеет несовместимый состав полей.")
                    }
                    let values = try signatures.map { signature -> SQLValue in
                        guard let value = row[signature.name] else {
                            throw PlannerError.storage("В таблице \(table) отсутствует поле \(signature.name).")
                        }
                        return try sqlValue(value,signature:signature,table:table)
                    }
                    let placeholders = Array(repeating:"?",count:columns.count).joined(separator:",")
                    try candidate.db.run(
                        "INSERT INTO \(table)(\(columns.joined(separator:","))) VALUES(\(placeholders))",values
                    )
                }
            }
            if parsed.version == 13 {
                let memberNames = Dictionary(uniqueKeysWithValues:try candidate.db.rows(
                    "SELECT id,display_name FROM team_members"
                ).compactMap { row -> (String,String)? in
                    guard let id = row["id"] as? String,
                          let name = row["display_name"] as? String else { return nil }
                    return (id,name)
                })
                for row in parsed.tables["project_audit_events"] ?? [] {
                    guard let id = row["id"] as? String,
                          let workspaceID = row["workspace_id"] as? String,
                          let rawActorKind = row["actor_kind"] as? String,
                          let actorKind = ProjectAuditActorKind(rawValue:rawActorKind),
                          let rawAuthorization = row["action"] as? String,
                          ProjectAuthorizationAction(rawValue:rawAuthorization) != nil,
                          let targetKind = row["target_kind"] as? String,
                          let occurredAt = row["occurred_at"] as? String,
                          let canonicalOccurredAt = PlannerClock.canonicalTimestamp(occurredAt),
                          let detailsJSON = row["details_json"] as? String,
                          let details = try JSONSerialization.jsonObject(
                            with:Data(detailsJSON.utf8)
                          ) as? [String:Any] else {
                        throw PlannerError.storage("JSON v13 содержит повреждённый журнал действий.")
                    }
                    let entity = activityEntityKind(for:targetKind)
                    let operation = details["operation"] as? String ?? "update"
                    let actorMemberID = row["actor_member_id"] as? String
                    let actorName:String
                    switch actorKind {
                    case .member:
                        guard let actorMemberID,let name = memberNames[actorMemberID] else {
                            throw PlannerError.storage("JSON v13 содержит неизвестного автора действия.")
                        }
                        actorName = name
                    case .localAdministrator: actorName = "Локальный администратор"
                    case .system: actorName = "Система"
                    }
                    let correlationID = (details["correlationID"] as? String).flatMap {
                        TeamEntityID(storageValue:$0)?.storageValue
                    }
                    try candidate.db.run("""
                    INSERT INTO activity_log(
                      id,workspace_id,project_id,actor_member_id,actor_display_name,actor_kind,
                      authorization_action,entity_kind,entity_id,activity_action,source,
                      occurred_at,changed_fields_json,correlation_id
                    ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """,[
                        .text(id),.text(workspaceID),
                        (row["project_id"] as? NSNumber).map { .int($0.int64Value) } ?? .null,
                        actorMemberID.map(SQLValue.text) ?? .null,.text(actorName),.text(rawActorKind),
                        .text(rawAuthorization),.text(entity.rawValue),
                        (row["target_id"] as? String).map(SQLValue.text) ?? .null,
                        .text(activityAction(for:operation,entity:entity,details:details).rawValue),
                        .text(ActivityLogSource.migration.rawValue),.text(canonicalOccurredAt),
                        .text(try canonicalActivityChanges(safeActivityChanges(from:details))),
                        correlationID.map(SQLValue.text) ?? .null
                    ])
                }
            }
            if parsed.version < 11 {
                let workspaceID = migratedTeamEntityID(
                    "andreyplanner:\(legacyTeamNamespace):workspace:primary"
                ).storageValue,stamp = PlannerClock.now()
                try candidate.db.run("""
                INSERT INTO team_workspaces(id,name,created_at,updated_at,version,archived_at)
                VALUES(?,?,?,?,1,NULL)
                """,[.text(workspaceID),.text("Моё пространство"),.text(stamp),.text(stamp)])
                try candidate.db.run("""
                INSERT INTO project_team_scopes(
                  project_id,workspace_id,created_at,updated_at,version,archived_at
                )
                SELECT id,?,created_at,updated_at,1,NULL FROM projects
                """,[.text(workspaceID)])
                try candidate.db.migrateLegacyTeamResponsibilitiesToV12(
                    identityNamespace:legacyTeamNamespace
                )
            } else if parsed.version == 11 {
                // JSON v11 predates the one-time legacy responsibility backfill.
                // Always run it: the migration routine treats an existing typed
                // target/responsibility as authoritative, so a partially adopted
                // team graph is completed without replacing any explicit UUID link.
                try candidate.db.migrateLegacyTeamResponsibilitiesToV12(
                    identityNamespace:legacyTeamNamespace
                )
            }
            // The imported candidate is now authoritative state. Persist
            // completion inside the same transaction so the first normal open
            // cannot reinterpret v12 fallback text or create a redundant backup.
            try candidate.db.run("""
            INSERT INTO app_metadata(key,value) VALUES(?, '1')
            ON CONFLICT(key) DO UPDATE SET value=excluded.value
            """,[.text(plannerLegacyTeamBackfillKey)])
        }
    }
    private static func withPreparedJSONCandidate<T>(
        _ data:Data,_ body:(PlannerStore,JSONImportPreview) throws -> T
    ) throws -> T {
        let parsed = try parseJSONImport(data)
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(
            "AndreyPlanner-json-import-\(UUID().uuidString)",isDirectory:true
        )
        try fm.createDirectory(at:directory,withIntermediateDirectories:false,
                               attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:directory) }
        let candidate = try PlannerStore(
            url:directory.appendingPathComponent("candidate.sqlite3"),backupBeforeNative:false
        )
        try insertJSON(
            parsed,into:candidate,legacyTeamNamespace:parsed.legacyTeamNamespace
        )
        let summary = try candidate.validateRecoveryCandidate()
        let preview = JSONImportPreview(
            formatVersion:parsed.version,summary:summary,
            omittedMaterialLinks:parsed.omittedMaterials,warnings:parsed.warnings
        )
        return try body(candidate,preview)
    }
    public static func inspectJSONImport(_ data:Data) throws -> JSONImportPreview {
        try withPreparedJSONCandidate(data) { _,preview in preview }
    }
    public func inspectJSONImport(_ data:Data) throws -> JSONImportPreview {
        try Self.inspectJSONImport(data)
    }
    @discardableResult public func replaceAllData(
        withJSON data:Data,emergencyDirectory:URL? = nil
    ) throws -> JSONImportResult {
        try Self.withPreparedJSONCandidate(data) { candidate,preview in
            try candidate.appendRecoveryActivity()
            let restored = try replaceLiveDatabase(with:candidate,emergencyDirectory:emergencyDirectory)
            return JSONImportResult(
                emergencyBackupURL:restored.emergencyBackupURL,imported:restored.restored,
                omittedMaterialLinks:preview.omittedMaterialLinks,warnings:preview.warnings
            )
        }
    }
    public func exportJSON() throws -> Data {
        try locked { try db.transaction {
            try requireAuthorizationUnlocked(.manageWorkspaceData)
            // Export format versions are independent from SQLite user_version.
            // Version 9 adds the previous state of archived project notes;
            // version 10 adds lifecycle-archived projects; version 11 adds
            // stable workspace members, memberships and responsibility links;
            // version 12 adds a source database namespace and treats the team
            // graph (including an empty graph) as authoritative; version 13
            // adds the legacy authorization audit, and version 14 replaces it
            // with the unified, source-aware and presentation-safe activity log.
            // Task end dates remain in tasks.due_date.
            // Security-scoped bookmarks and local absolute paths are deliberately
            // available only in the protected SQLite backup.
            var result:[String:Any] = [
                "format":plannerJSONFormatName,"schema_version":plannerJSONFormatVersion,
                "exported_at":PlannerClock.now()
            ]
            guard let databaseID = try db.rows(
                "SELECT value FROM app_metadata WHERE key='database_id' LIMIT 1"
            ).first?["value"] as? String,isValidDatabaseID(databaseID) else {
                throw PlannerError.storage("Не удалось определить идентификатор базы для JSON-экспорта.")
            }
            result["database_id"] = databaseID.lowercased()
            // Constant names only: no user text enters SQL identifiers.
            for table in plannerJSONImportOrder {
                if table == "team_members" {
                    result[table] = try db.rows("SELECT * FROM team_members").map { row in
                        var safe = row
                        if let data = safe["avatar_data"] as? Data {
                            safe["avatar_data"] = data.base64EncodedString()
                        }
                        return safe
                    }
                } else {
                    result[table] = try db.rows("SELECT * FROM \(table)")
                }
            }
            result["project_materials"] = try db.rows("""
            SELECT id,project_id,display_name,content_type,byte_size,file_identity,position,
                   created_at,updated_at
            FROM project_materials ORDER BY project_id,position,id
            """)
            return try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        } }
    }
    public func exportJSON(to destination:URL) throws { try SecureDestination.write(try exportJSON(),to:destination) }
    public func backup(to destination:URL) throws { try locked {
        try requireAuthorizationUnlocked(.manageWorkspaceData)
        try db.backup(to:destination)
    } }
}
