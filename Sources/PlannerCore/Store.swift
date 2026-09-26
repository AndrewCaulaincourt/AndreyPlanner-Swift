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
private let plannerSchemaVersion:Int64 = 11
private let plannerMetadataTable = "app_metadata"
private let plannerJSONFormatVersion = 10
private let plannerJSONFormatName = "andreyplanner.full-export"
private let plannerJSONImportOrder = [
    "projects","project_details","project_archive_states","tasks","project_stages","project_stage_details",
    "project_stage_controls","task_hierarchy","project_notes","project_note_details",
    "project_note_archive_states","task_planning","task_planning_details",
    "task_dependencies","messages","drafts","plans","events"
]
private let plannerJSONV8Tables = Set(plannerJSONImportOrder.filter {
    $0 != "project_note_archive_states" && $0 != "project_archive_states"
})
private let plannerJSONV9Tables = Set(plannerJSONImportOrder.filter { $0 != "project_archive_states" })
private let plannerJSONV10Tables = Set(plannerJSONImportOrder)

private struct ParsedPlannerJSON {
    let version:Int
    let tables:[String:[[String:Any]]]
    let omittedMaterials:Int
    let warnings:[String]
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
    Data("AndreyPlanner native marker v11\ndatabase_id=\(databaseID)\n".utf8)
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
        case "tasks","messages","events","task_planning","project_details","project_archive_states","project_stage_details",
             "project_stage_controls","project_note_details","project_note_archive_states",
             "task_planning_details":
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
    private func validateProjectPlanningForeignKeyDefinitions(_ table:String) throws {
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
            if table == "task_hierarchy" { try validateTaskHierarchyForeignKeyDefinition() }
            if table == "project_materials" { try validateProjectMaterialsForeignKeyDefinition() }
            if ["project_details","project_archive_states","project_stages","project_stage_details","project_stage_controls","project_notes",
                "project_note_details","project_note_archive_states",
                "task_planning","task_planning_details","task_dependencies"].contains(table) {
                try validateProjectPlanningForeignKeyDefinitions(table)
            }
            try validateTableDDL(table)
            try validateIndexInventory(for:table)
        }
        // Version 0 may be an empty file left by sqlite3_open or an interrupted legacy
        // initialization. Only an exact subset of our schema is safe to complete.
        guard version == 0 ? existingTables.isSubset(of:expectedTables) : existingTables == expectedTables else {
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
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Deterministic concurrency checkpoint used only by @testable tests.
    var readCheckpointForTesting:(@Sendable (String) -> Void)?
    /// Deterministic failure checkpoint used only by @testable recovery tests.
    var recoveryCheckpointForTesting:(@Sendable (String) throws -> Void)?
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
        let marker = parent.appendingPathComponent(".native-v11-initialized")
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

            let databaseIDState = try db.databaseIDState()
            let databaseID:String?
            if case .valid(let value) = databaseIDState { databaseID = value }
            else { databaseID = nil }
            let repairDatabaseID = databaseID == nil
            let repairDraftIndex = !(try db.draftMessageIndexIsValid())
            let repairApplicationID = (try db.applicationID()) == 0
            let requiresDatabaseWrite = version < plannerSchemaVersion || repairDatabaseID ||
                repairDraftIndex || repairApplicationID || !hierarchyDependencies.isEmpty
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
        let stamp = stamp ?? PlannerClock.now()
        try db.run("INSERT INTO projects(name,created_at,updated_at) VALUES(?,?,?)",
                   [.text(name),.text(stamp),.text(stamp)])
        guard let row = try projectRow(id:db.lastID) else {
            throw PlannerError.storage("Не удалось прочитать созданный проект.")
        }
        return try decodedProject(row)
    }
    public func projects(includeArchived:Bool = true) throws -> [PlannerProject] {
        try locked {
            let filter = includeArchived ? "" : " WHERE archive.project_id IS NULL"
            return try db.rows(projectSelectSQL+filter+" ORDER BY projects.name,projects.id")
                .map(decodedProject)
        }
    }
    public func project(named name:String) throws -> PlannerProject? {
        let name = try Validation.text(name,name:"Проект",limit:60,required:true)
        return try locked { try projectRow(named:name).map(decodedProject) }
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
            guard !(try projectNameExists(input.name)) else {
                throw PlannerError.invalid("Проект с таким названием уже существует.")
            }
            let stamp = PlannerClock.now()
            try db.run("INSERT INTO projects(name,created_at,updated_at) VALUES(?,?,?)",[
                .text(input.name),.text(stamp),.text(stamp)
            ])
            let projectID = db.lastID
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
            return try projectPlanningUnlocked(projectID:projectID)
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
            try updateProjectUnlocked(id:id,input:input)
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
            return try projectPlanningUnlocked(projectID:id)
        } }
    }
    public func allProjectMaterials() throws -> [ProjectMaterial] {
        try locked {
            try db.rows("SELECT * FROM project_materials ORDER BY project_id,position,id")
                .map(decodedProjectMaterial)
        }
    }
    public func materials(projectID:Int64) throws -> [ProjectMaterial] {
        try validID(projectID)
        return try locked {
            guard try projectRow(id:projectID) != nil else { throw PlannerError.invalid("Проект не найден.") }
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
            try requireWritableProject(id:projectID)
            var nextPosition = (try db.rows(
                "SELECT COALESCE(MAX(position),-1)+1 AS next_position FROM project_materials WHERE project_id=?",
                [.int(projectID)]
            ).first?["next_position"] as? Int64) ?? 0
            var result:[ProjectMaterial] = []
            for input in inputs {
                let stamp = PlannerClock.now()
                if let existing = try db.rows(
                    "SELECT id FROM project_materials WHERE project_id=? AND file_identity=?",
                    [.int(projectID),.text(input.file_identity)]
                ).first?["id"] as? Int64 {
                    try db.run("""
                    UPDATE project_materials
                    SET display_name=?,content_type=?,byte_size=?,bookmark_data=?,last_known_path=?,updated_at=?
                    WHERE id=?
                    """,[.text(input.display_name),.text(input.content_type),.int(input.byte_size),
                           .blob(input.bookmark_data),.text(input.last_known_path),.text(stamp),.int(existing)])
                    guard let row = try db.rows("SELECT * FROM project_materials WHERE id=?",[.int(existing)]).first else {
                        throw PlannerError.storage("Не удалось прочитать обновлённый материал проекта.")
                    }
                    result.append(try decodedProjectMaterial(row))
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
                }
            }
            if !inputs.isEmpty {
                try db.run("UPDATE projects SET updated_at=? WHERE id=?",
                           [.text(PlannerClock.now()),.int(projectID)])
            }
            return result
        } }
    }
    @discardableResult public func refreshProjectMaterial(id:Int64,input:ProjectMaterialInput) throws -> ProjectMaterial {
        try validID(id)
        let input = try input.validated()
        return try locked { try db.transaction {
            guard let before = try db.rows("SELECT project_id FROM project_materials WHERE id=?",[.int(id)]).first,
                  let projectID = before["project_id"] as? Int64 else {
                throw PlannerError.invalid("Материал проекта не найден.")
            }
            try requireWritableProject(id:projectID)
            let duplicate = try db.rows(
                "SELECT id FROM project_materials WHERE project_id=? AND file_identity=? AND id<>? LIMIT 1",
                [.int(projectID),.text(input.file_identity),.int(id)]
            )
            guard duplicate.isEmpty else { throw PlannerError.invalid("Этот файл уже добавлен в проект.") }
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
            return try decodedProjectMaterial(row)
        } }
    }
    public func reorderProjectMaterials(projectID:Int64,orderedIDs:[Int64]) throws {
        try validID(projectID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список материалов содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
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
            try requireWritableProject(id:projectID)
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
                let stamp = PlannerClock.now()
                for (index,materialID) in following.enumerated() {
                    try db.run("UPDATE project_materials SET position=?,updated_at=? WHERE id=?",
                               [.int(position + Int64(index)),.text(stamp),.int(materialID)])
                }
            }
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",
                       [.text(PlannerClock.now()),.int(projectID)])
        } }
    }
    @discardableResult public func renameProject(id:Int64,to proposedName:String) throws -> PlannerProject {
        try validID(id)
        let name = try Validation.text(proposedName,name:"Проект",limit:60,required:true)
        return try locked { try db.transaction {
            guard let row = try projectRow(id:id) else { throw PlannerError.invalid("Проект не найден.") }
            var input = try decodedProject(row).input
            input.name = name
            // Read and write remain under one SQLite write reservation so a
            // concurrent metadata edit cannot be overwritten by stale input.
            return try updateProjectUnlocked(id:id,input:input).project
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
            guard try projectRow(id:projectID) != nil else { throw PlannerError.invalid("Проект не найден.") }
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
            try db.readTransaction { try taskPlanningUnlocked(taskID:taskID) }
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
            guard try projectRow(id:projectID) != nil else { throw PlannerError.invalid("Проект не найден.") }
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
        return try locked { try db.readTransaction { try projectPlanningUnlocked(projectID:projectID) } }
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
        try locked { try db.readTransaction { try allProjectPlanningUnlocked() } }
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

        let materials = storedMaterials.enumerated().map { index,material in
            PortableProjectMaterial(
                ref:index + 1,display_name:material.display_name,
                content_type:material.content_type,byte_size:material.byte_size,
                position:index,created_at:material.created_at,updated_at:material.updated_at
            )
        }
        let record = try PortableProjectRecord(
            project:PortableProject(
                input:planning.project.input,created_at:planning.project.created_at,
                updated_at:planning.project.updated_at
            ),
            stages:stages,tasks:tasks,dependencies:dependencies,
            notes:notes,materials:materials
        ).validated()
        return PortableProjectExport(record:record,sourceMaterials:storedMaterials)
    }
    /// Builds a project-scoped snapshot under one SQLite read transaction.
    /// Material bytes and security-scoped bookmark data remain App concerns.
    public func portableProjectRecord(projectID:Int64) throws -> PortableProjectRecord {
        try validID(projectID)
        return try locked {
            try db.readTransaction { try portableProjectExportUnlocked(projectID:projectID).record }
        }
    }
    /// Returns the safe manifest record and its local material handles from
    /// the same SQLite snapshot, preventing a metadata/bookmark race.
    public func portableProjectExport(projectID:Int64) throws -> PortableProjectExport {
        try validID(projectID)
        return try locked {
            try db.readTransaction { try portableProjectExportUnlocked(projectID:projectID) }
        }
    }
    /// Creates an independent, editable project from a consistent snapshot of
    /// the source. Relationships are remapped to fresh identifiers while file
    /// bookmarks continue to reference the same user-owned material files.
    /// The source project (including an archived source) is never modified.
    @discardableResult public func duplicateProject(
        projectID:Int64,proposedName:String? = nil
    ) throws -> PortableProjectImportResult {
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
        let stamp = PlannerClock.now()
        record.project.created_at = stamp
        record.project.updated_at = stamp
        return try importPortableProject(
            record,materialInputs:materialInputs,proposedName:requestedName
        )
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
        proposedName:String? = nil
    ) throws -> PortableProjectImportResult {
        let record = try proposedRecord.validated()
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
            try recoveryCheckpointForTesting?("portableImport.beforeCommit")
            let planning = try projectPlanningUnlocked(projectID:projectID)
            let importedMaterials = try db.rows(
                "SELECT * FROM project_materials WHERE project_id=? ORDER BY position,id",
                [.int(projectID)]
            ).map(decodedProjectMaterial)
            return PortableProjectImportResult(
                planning:planning,materials:importedMaterials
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
    @discardableResult public func createProjectStage(
        input proposedInput:ProjectStageInput,to projectID:Int64,at requestedPosition:Int? = nil
    ) throws -> ProjectStage {
        try validID(projectID)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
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
            try requireWritableProject(id:projectID)
            let affectedTaskIDs = try db.rows(
                "SELECT task_id FROM task_planning WHERE stage_id=? ORDER BY task_id",[.int(id)]
            ).compactMap { $0["task_id"] as? Int64 }
            let stamp = PlannerClock.now()
            try db.run("UPDATE project_notes SET stage_id=NULL,updated_at=? WHERE stage_id=?",
                       [.text(stamp),.int(id)])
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
        } }
    }
    public func reorderProjectStages(projectID:Int64,orderedIDs:[Int64]) throws {
        try validID(projectID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список этапов содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
            try requireWritableProject(id:projectID)
            let current = try projectStagesUnlocked(projectID:projectID).map(\.id)
            guard current.count == orderedIDs.count,Set(current) == Set(orderedIDs) else {
                throw PlannerError.invalid("Для изменения порядка передай все этапы проекта ровно по одному разу.")
            }
            guard current != orderedIDs else { return }
            let stamp = PlannerClock.now()
            try replaceProjectStages(projectID:projectID,orderedIDs:orderedIDs,stamp:stamp)
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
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
    @discardableResult public func addProjectNote(
        input proposedInput:ProjectNoteInput,to projectID:Int64,at requestedPosition:Int? = nil
    ) throws -> ProjectNote {
        try validID(projectID)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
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
        } }
    }
    @discardableResult public func updateProjectNote(
        id:Int64,input proposedInput:ProjectNoteInput,position requestedPosition:Int? = nil
    ) throws -> ProjectNote {
        try validID(id)
        let input = try proposedInput.validated()
        return try locked { try db.transaction {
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
            try requireWritableProject(id:projectID)
            guard original.is_pinned != isPinned else { return original }
            let stamp = PlannerClock.now()
            try db.run("UPDATE project_notes SET is_pinned=?,updated_at=? WHERE id=?",
                       [.int(isPinned ? 1 : 0),.text(stamp),.int(id)])
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
            guard let updated = try projectNotesUnlocked(projectID:projectID).first(where:{ $0.id == id }) else {
                throw PlannerError.storage("Не удалось прочитать изменённую заметку.")
            }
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
            return updated
        } }
    }
    public func reorderProjectNotes(projectID:Int64,orderedIDs:[Int64]) throws {
        try validID(projectID)
        guard orderedIDs.allSatisfy({ $0 > 0 }),Set(orderedIDs).count == orderedIDs.count else {
            throw PlannerError.invalid("Список заметок содержит неверные или повторяющиеся идентификаторы.")
        }
        try locked { try db.transaction {
            try requireWritableProject(id:projectID)
            let current = try projectNotesUnlocked(projectID:projectID).map(\.id)
            guard current.count == orderedIDs.count,Set(current) == Set(orderedIDs) else {
                throw PlannerError.invalid("Для изменения порядка передай все заметки проекта ровно по одному разу.")
            }
            guard current != orderedIDs else { return }
            let stamp = PlannerClock.now()
            try replaceProjectNotes(projectID:projectID,orderedIDs:orderedIDs,stamp:stamp)
            try db.run("UPDATE projects SET updated_at=? WHERE id=?",[.text(stamp),.int(projectID)])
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
            try requireWritableProject(id:projectID)
            let stamp = PlannerClock.now()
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
        } }
    }
    public func removeProjectNote(id:Int64) throws { try deleteProjectNote(id:id) }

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
    @discardableResult public func updateTaskPlanning(
        taskID:Int64,stageID:Int64?,startDate:String,dueDate:String,
        manualBlockReason:String,predecessorIDs:[Int64],
        details:TaskPlanningDetailsInput? = nil,remainingMinutes:Int? = nil,
        priority:Int? = nil
    ) throws -> ProjectPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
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
        } }
    }
    @discardableResult public func setTaskStage(taskID:Int64,stageID:Int64?) throws -> TaskPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let current = try taskPlanningUnlocked(taskID:taskID)
            return try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:stageID,startDate:current.start_date,dueDate:current.due_date,
                manualBlockReason:current.manual_block_reason
            )
        } }
    }
    @discardableResult public func setTaskSchedule(taskID:Int64,startDate:String,
                                                   dueDate:String) throws -> TaskPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let current = try taskPlanningUnlocked(taskID:taskID)
            return try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:current.stage_id,startDate:startDate,dueDate:dueDate,
                manualBlockReason:current.manual_block_reason
            )
        } }
    }
    @discardableResult public func shiftTaskSchedule(taskID:Int64,byDays days:Int) throws -> TaskPlanning {
        try validID(taskID)
        guard (-365000...365000).contains(days) else {
            throw PlannerError.invalid("Сдвиг расписания выходит за допустимые границы.")
        }
        return try locked { try db.transaction {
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
            return try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:current.stage_id,startDate:start,dueDate:due,
                manualBlockReason:current.manual_block_reason
            )
        } }
    }
    @discardableResult public func setTaskManualBlockReason(taskID:Int64,reason:String) throws -> TaskPlanning {
        try validID(taskID)
        return try locked { try db.transaction {
            let current = try taskPlanningUnlocked(taskID:taskID)
            return try writeTaskPlanningUnlocked(
                taskID:taskID,stageID:current.stage_id,startDate:current.start_date,
                dueDate:current.due_date,manualBlockReason:reason
            )
        } }
    }
    public func dependencies(taskID:Int64) throws -> [TaskDependency] {
        try validID(taskID)
        return try locked { try db.readTransaction {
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
            return TaskDependency(task_id:taskID,predecessor_task_id:predecessorID,
                                  created_at:createdAt)
        } }
    }
    public func removeTaskDependency(taskID:Int64,predecessorID:Int64) throws {
        try validID(taskID); try validID(predecessorID)
        try locked { try db.transaction {
            let current = try taskPlanningUnlocked(taskID:taskID).predecessor_ids
            guard current.contains(predecessorID) else {
                throw PlannerError.invalid("Зависимость задачи не найдена.")
            }
            try replaceDependenciesUnlocked(
                taskID:taskID,predecessorIDs:current.filter { $0 != predecessorID }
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
        taskIDs:[Int64],stamp:String
    ) throws -> Set<Int64> {
        let dependentIDs = try dependentTaskIDsUnlocked(predecessorIDs:Set(taskIDs))
        for taskID in taskIDs {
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
        }
        return dependentIDs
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
            let result = try decodedTasks()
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
        return try tasks(includeArchived:includeArchived).first { $0.id == id }
    }
    /// Returns direct children in their stable persisted order. When archived
    /// rows are excluded, children of an archived parent are hidden as well.
    public func subtasks(of parentID:Int64,includeArchived:Bool = false) throws -> [PlannerTask] {
        try validID(parentID)
        return try locked {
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
            try db.readTransaction { try messagesUnlocked(limit:limit) }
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
        let proposedTask = try input.validated()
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
            var task = proposedTask
            let project = try ensureProject(named:task.project,stamp:stamp)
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
            try requireWritableProject(named:oldProject)
            guard try directChildIDs(of:id).isEmpty else {
                throw PlannerError.invalid("Задачу с подзадачами нельзя сделать подзадачей другой задачи.")
            }
            let oldParentID = try parentID(of:id)
            var newProject = oldProject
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
                var reordered = try directChildIDs(of:parentID).filter { $0 != id }
                let position = try insertionPosition(requestedPosition,count:reordered.count)
                reordered.insert(id,at:position)
                try replaceChildren(of:parentID,with:reordered)
                try db.run("UPDATE tasks SET updated_at=? WHERE id=?",[.text(PlannerClock.now()),.int(parentID)])
                try hierarchyEvent(id,from:oldParentID,to:newParentID,position:position)
                return
            }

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
                try db.run("UPDATE tasks SET project=?,updated_at=? WHERE id=?",[.text(newProject),.text(stamp),.int(id)])
                dependencyAffectedTaskIDs = try clearProjectSpecificPlanningUnlocked(
                    taskIDs:[id],stamp:stamp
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
        } }
    }
    public func deleteTask(id:Int64) throws {
        try validID(id)
        try locked { try db.transaction {
            guard let before = try db.rows("SELECT * FROM tasks WHERE id=?",[.int(id)]).first else {
                throw PlannerError.invalid("Задача не найдена.")
            }
            try requireWritableProjectForTask(id)
            guard try directChildIDs(of:id).isEmpty else {
                throw PlannerError.invalid("Сначала удали или вынеси подзадачи из этой задачи.")
            }
            let oldParentID = try parentID(of:id)
            let dependencyAffectedTaskIDs = try dependentTaskIDsUnlocked(predecessorIDs:[id])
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
                taskIDs:movedTaskIDs.sorted(),stamp:stamp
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
            try applyTaskStateChangeUnlocked(id:id,change:change)
        } }
    }
    public func updateTask(id:Int64,input:TaskInput,stateChange:TaskStateChange? = nil) throws {
        try validID(id); let task = try input.validated()
        try locked { try db.transaction {
            try updateTaskUnlocked(id:id,task:task,allowsArchived:stateChange != nil)
            if let stateChange { try applyTaskStateChangeUnlocked(id:id,change:stateChange) }
        } }
    }
    public func setStatus(id:Int64,status:String) throws {
        try validID(id)
        try locked { try db.transaction {
            try setTaskStatusUnlocked(id:id,status:status)
        } }
    }
    public func discardDraft(id:Int64) throws {
        try validID(id)
        try locked { try db.run("UPDATE drafts SET status='discarded' WHERE id=? AND status='pending'",[.int(id)]) }
    }
    private func planUnlocked(day:String) throws -> DayPlan? {
        guard let raw = try db.rows(
            "SELECT plan_json FROM plans WHERE day=?",[.text(day)]
        ).first?["plan_json"] as? String else { return nil }
        return try decoder.decode(DayPlan.self,from:Data(raw.utf8))
    }
    public func plan(day:String) throws -> DayPlan? {
        let day = try Validation.day(day)
        return try locked { try planUnlocked(day:day) }
    }
    public func snapshot(day:String,messageLimit:Int = 80) throws -> PlannerStoreSnapshot {
        let day = try Validation.day(day)
        return try locked { try db.readTransaction {
            let projects = try db.rows(projectSelectSQL+" ORDER BY projects.name,projects.id").map(decodedProject)
            readCheckpointForTesting?("snapshot.projects")
            let materials = try db.rows(
                "SELECT * FROM project_materials ORDER BY project_id,position,id"
            ).map(decodedProjectMaterial)
            let allTasks = try decodedTasks()
            return PlannerStoreSnapshot(
                projects:projects,
                project_materials:materials,
                project_planning:try allProjectPlanningUnlocked(),
                tasks:allTasks,
                messages:try messagesUnlocked(limit:messageLimit),
                day_plan:try planUnlocked(day:day)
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
            let visible = visibleTasks(from:try decodedTasks())
            let containerIDs = Set(visible.compactMap(\.parent_task_id))
            let candidates = visible.filter {
                $0.status == "todo" && !containerIDs.contains($0.id)
            }
            let tasks = try candidates.filter { try taskIsEligibleForDayPlan($0,day:day) }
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
        let marker = databaseURL.deletingLastPathComponent().appendingPathComponent(".native-v11-initialized")
        try nativeMarkerData(databaseID:databaseID).write(to:marker,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:marker.path)
        try SecureDestination.syncDirectory(at:marker.deletingLastPathComponent())
    }
    private func writeCurrentNativeMarker() throws {
        try Self.writeCurrentNativeMarker(database:db,databaseURL:url)
    }
    private func replaceLiveDatabase(with candidate:PlannerStore,
                                     emergencyDirectory requested:URL?) throws -> SQLiteRestoreResult {
        try locked {
            try db.withRecoveryWriterExclusion {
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
            try replaceLiveDatabase(with:candidate,emergencyDirectory:emergencyDirectory)
        }
    }
    /// Recovery entry point used when normal `PlannerStore` initialization has
    /// failed and the UI therefore has no live store instance.  A valid SQLite
    /// target still uses the online backup API; an unreadable target is first
    /// preserved byte-for-byte and then replaced through its anchored inode.
    @discardableResult public static func restoreSQLite(
        at targetURL:URL,from source:URL,emergencyDirectory:URL? = nil,
        expectedByteCount:Int64? = nil,expectedSHA256:String? = nil
    ) throws -> SQLiteRestoreResult {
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
            throw PlannerError.storage("Корень JSON должен быть объектом экспорта AndreyPlanner.")
        }
        let version = Int(try strictJSONInteger(root["schema_version"] as Any,field:"schema_version"))
        guard (8...plannerJSONFormatVersion).contains(version) else {
            throw PlannerError.storage("Поддерживается импорт JSON версий 8, 9 и \(plannerJSONFormatVersion).")
        }
        guard let exportedAt = root["exported_at"] as? String,PlannerClock.timestampDate(exportedAt) != nil else {
            throw PlannerError.storage("В JSON отсутствует корректное время экспорта.")
        }
        let tableNames:Set<String>
        switch version {
        case 8: tableNames = plannerJSONV8Tables
        case 9: tableNames = plannerJSONV9Tables
        default: tableNames = plannerJSONV10Tables
        }
        var expectedKeys = tableNames.union(["project_materials","schema_version","exported_at"])
        if version >= 9 {
            expectedKeys.insert("format")
            guard root["format"] as? String == plannerJSONFormatName else {
                throw PlannerError.storage("JSON не является экспортом AndreyPlanner.")
            }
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
        return ParsedPlannerJSON(version:version,tables:tables,
                                 omittedMaterials:materials.count,warnings:warnings)
    }
    private static func sqlValue(_ value:Any,signature:SQLiteColumnSignature,
                                 table:String) throws -> SQLValue {
        if value is NSNull {
            let nullable:Set<String> = [
                "tasks.completed_at","drafts.task_id","events.task_id",
                "project_notes.stage_id","task_planning.stage_id"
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
        default:throw PlannerError.storage("JSON содержит неподдерживаемый тип поля.")
        }
    }
    private static func insertJSON(_ parsed:ParsedPlannerJSON,into candidate:PlannerStore) throws {
        try candidate.db.transaction {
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
        try insertJSON(parsed,into:candidate)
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
            let restored = try replaceLiveDatabase(with:candidate,emergencyDirectory:emergencyDirectory)
            return JSONImportResult(
                emergencyBackupURL:restored.emergencyBackupURL,imported:restored.restored,
                omittedMaterialLinks:preview.omittedMaterialLinks,warnings:preview.warnings
            )
        }
    }
    public func exportJSON() throws -> Data {
        try locked { try db.transaction {
            // Export format versions are independent from SQLite user_version.
            // Version 9 adds the previous state of archived project notes;
            // version 10 adds lifecycle-archived projects.
            // Task end dates remain in tasks.due_date.
            // Security-scoped bookmarks and local absolute paths are deliberately
            // available only in the protected SQLite backup.
            var result:[String:Any] = [
                "format":plannerJSONFormatName,"schema_version":plannerJSONFormatVersion,
                "exported_at":PlannerClock.now()
            ]
            // Constant names only: no user text enters SQL identifiers.
            for table in [
                "tasks","task_hierarchy","projects","project_details","project_archive_states","project_stages","project_stage_details",
                "project_stage_controls","project_notes","project_note_details","project_note_archive_states",
                "task_planning","task_planning_details",
                "task_dependencies","messages","drafts","plans","events"
            ] {
                result[table] = try db.rows("SELECT * FROM \(table)")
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
    public func backup(to destination:URL) throws { try locked { try db.backup(to:destination) } }
}
