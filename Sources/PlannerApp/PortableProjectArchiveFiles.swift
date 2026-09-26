import Foundation
import CryptoKit
import Darwin
#if canImport(PlannerCore)
import PlannerCore
#endif

enum PortableProjectArchiveFileError:Error,LocalizedError,Equatable,Sendable {
    case invalidPackage(String)
    case materialUnavailable(String)
    case fileSystem(String)

    var errorDescription:String? {
        switch self {
        case .invalidPackage(let text),.materialUnavailable(let text),.fileSystem(let text):return text
        }
    }
}

struct PortableProjectArchivePreview:Sendable {
    let packageURL:URL
    let manifest:PortableProjectArchiveManifest
}

struct PreparedPortableProjectImport:Sendable {
    let manifest:PortableProjectArchiveManifest
    let managedDirectory:URL
    let materialInputs:[Int:ProjectMaterialInput]
    let directoryDevice:UInt64?
    let directoryInode:UInt64?

    init(manifest:PortableProjectArchiveManifest,managedDirectory:URL,
         materialInputs:[Int:ProjectMaterialInput],directoryDevice:UInt64? = nil,
         directoryInode:UInt64? = nil) {
        self.manifest = manifest
        self.managedDirectory = managedDirectory
        self.materialInputs = materialInputs
        self.directoryDevice = directoryDevice
        self.directoryInode = directoryInode
    }
}

struct PortableProjectArchiveFileClient:@unchecked Sendable {
    typealias Export = @Sendable (
        PortableProjectRecord,[ProjectMaterial],URL,ProjectMaterialFileClient.Resolve
    ) throws -> PortableProjectArchiveManifest
    typealias Inspect = @Sendable (URL) throws -> PortableProjectArchivePreview
    typealias PrepareImport = @Sendable (URL,URL,ProjectMaterialFileClient.Prepare) throws -> PreparedPortableProjectImport
    typealias FinalizeImport = @Sendable (PreparedPortableProjectImport) -> Void
    typealias DiscardImport = @Sendable (PreparedPortableProjectImport) -> Void

    let export:Export
    let inspect:Inspect
    let prepareImport:PrepareImport
    let finalizeImport:FinalizeImport
    let discardImport:DiscardImport

    init(export:@escaping Export,inspect:@escaping Inspect,prepareImport:@escaping PrepareImport,
         finalizeImport:@escaping FinalizeImport = { PortableProjectArchiveFiles.finalizePreparedImport($0) },
         discardImport:@escaping DiscardImport) {
        self.export = export
        self.inspect = inspect
        self.prepareImport = prepareImport
        self.finalizeImport = finalizeImport
        self.discardImport = discardImport
    }

    static let live = PortableProjectArchiveFileClient(
        export:{ try PortableProjectArchiveFiles.export(
            record:$0,sourceMaterials:$1,to:$2,resolveMaterial:$3
        ) },
        inspect:{ try PortableProjectArchiveFiles.inspect(at:$0) },
        prepareImport:{ try PortableProjectArchiveFiles.prepareImport(
            from:$0,managedRoot:$1,prepareMaterial:$2
        ) },
        finalizeImport:{ PortableProjectArchiveFiles.finalizePreparedImport($0) },
        discardImport:{ PortableProjectArchiveFiles.discardPreparedImport($0) }
    )
}

/// Byte-level package handling. The database-independent manifest lives in
/// PlannerCore; this layer owns security-scoped source files and app-managed
/// imported copies.
enum PortableProjectArchiveFiles {
    private static let manifestName = "manifest.json"
    private static let materialsName = "materials"
    private static let pendingMarkerName = ".andreyplanner-import-pending"
    private static let managedMarkerName = ".andreyplanner-import-managed"
    private static let pendingMarkerData = Data("pending\n".utf8)
    private static let managedMarkerData = Data("managed\n".utf8)
    private static let maximumManifestBytes = 8 * 1024 * 1024
    private static let maximumMaterialCount = 10_000
    private static let maximumMaterialBytes:Int64 = 8 * 1024 * 1024 * 1024
    private static let maximumTotalMaterialBytes:Int64 = 32 * 1024 * 1024 * 1024

    private struct FileState:Equatable {
        let device:UInt64
        let inode:UInt64
        let size:Int64
        let links:UInt64
        let modifiedSeconds:Int64
        let modifiedNanoseconds:Int64
        let changedSeconds:Int64
        let changedNanoseconds:Int64
    }

    private static func failure(_ prefix:String,code:Int32 = errno) -> PortableProjectArchiveFileError {
        .fileSystem("\(prefix): \(String(cString:strerror(code))).")
    }

    private static func state(_ descriptor:Int32,requireSingleLink:Bool = true) throws -> FileState {
        var value = stat()
        guard Darwin.fstat(descriptor,&value) == 0 else { throw failure("Не удалось проверить файл") }
        guard mode_t(value.st_mode) & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw PortableProjectArchiveFileError.invalidPackage("Архив содержит не обычный файл.")
        }
        if requireSingleLink,value.st_nlink != 1 {
            throw PortableProjectArchiveFileError.invalidPackage(
                "Архив содержит файл с дополнительной жёсткой ссылкой."
            )
        }
        return FileState(
            device:UInt64(value.st_dev),inode:UInt64(value.st_ino),size:Int64(value.st_size),
            links:UInt64(value.st_nlink),modifiedSeconds:Int64(value.st_mtimespec.tv_sec),
            modifiedNanoseconds:Int64(value.st_mtimespec.tv_nsec),
            changedSeconds:Int64(value.st_ctimespec.tv_sec),
            changedNanoseconds:Int64(value.st_ctimespec.tv_nsec)
        )
    }

    private static func directoryState(_ descriptor:Int32) throws -> (device:UInt64,inode:UInt64) {
        var value = stat()
        guard Darwin.fstat(descriptor,&value) == 0 else { throw failure("Не удалось проверить каталог") }
        guard mode_t(value.st_mode) & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw PortableProjectArchiveFileError.invalidPackage("Ожидался обычный каталог.")
        }
        return (UInt64(value.st_dev),UInt64(value.st_ino))
    }

    private static func openDirectory(_ url:URL) throws -> Int32 {
        var descriptor:Int32 = -1,varError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { varError = EINVAL; return }
            descriptor = Darwin.open(path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 { varError = errno }
        }
        guard descriptor >= 0 else { throw failure("Не удалось открыть каталог",code:varError) }
        return descriptor
    }

    private static func openRegular(_ url:URL) throws -> Int32 {
        var descriptor:Int32 = -1,varError:Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { varError = EINVAL; return }
            descriptor = Darwin.open(path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 { varError = errno }
        }
        guard descriptor >= 0 else { throw failure("Не удалось открыть файл",code:varError) }
        return descriptor
    }

    private static func openChild(_ name:String,in parent:Int32,directory:Bool = false) throws -> Int32 {
        guard safeName(name) else {
            throw PortableProjectArchiveFileError.invalidPackage("Архив содержит небезопасное имя.")
        }
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : 0)
        let descriptor = name.withCString { Darwin.openat(parent,$0,flags) }
        guard descriptor >= 0 else { throw failure("Не удалось открыть содержимое архива") }
        return descriptor
    }

    private static func createFile(_ name:String,in parent:Int32) throws -> Int32 {
        guard safeName(name) else {
            throw PortableProjectArchiveFileError.invalidPackage("Небезопасное имя файла.")
        }
        let descriptor = name.withCString {
            Darwin.openat(parent,$0,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        }
        guard descriptor >= 0 else { throw failure("Не удалось создать файл") }
        return descriptor
    }

    private static func safeName(_ name:String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private static func entries(_ descriptor:Int32) throws -> Set<String> {
        let duplicate = Darwin.dup(descriptor)
        guard duplicate >= 0 else { throw failure("Не удалось прочитать каталог") }
        guard let stream = Darwin.fdopendir(duplicate) else {
            let code = errno
            _ = Darwin.close(duplicate)
            throw failure("Не удалось прочитать каталог",code:code)
        }
        defer { Darwin.closedir(stream) }
        var result:Set<String> = []
        errno = 0
        while let item = Darwin.readdir(stream) {
            let name = withUnsafePointer(to:&item.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to:CChar.self,capacity:Int(MAXNAMLEN)+1) {
                    String(cString:$0)
                }
            }
            if name != ".",name != ".." { result.insert(name) }
            errno = 0
        }
        guard errno == 0 else { throw failure("Не удалось полностью прочитать каталог") }
        return result
    }

    private static func readAll(_ descriptor:Int32,maximum:Int) throws -> Data {
        let before = try state(descriptor)
        guard before.size >= 0,before.size <= Int64(maximum) else {
            throw PortableProjectArchiveFileError.invalidPackage("Служебный файл архива слишком велик.")
        }
        var result = Data()
        result.reserveCapacity(Int(before.size))
        var buffer = [UInt8](repeating:0,count:64 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor,$0.baseAddress,$0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure("Не удалось прочитать архив")
            }
            if count == 0 { break }
            result.append(contentsOf:buffer[0..<count])
            guard result.count <= maximum else {
                throw PortableProjectArchiveFileError.invalidPackage("Служебный файл архива слишком велик.")
            }
        }
        guard try state(descriptor) == before else {
            throw PortableProjectArchiveFileError.invalidPackage("Архив изменился во время проверки.")
        }
        return result
    }

    private static func writeAll(_ data:Data,to descriptor:Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                let count = Darwin.write(
                    descriptor,bytes.baseAddress!.advanced(by:offset),bytes.count-offset
                )
                if count < 0 {
                    if errno == EINTR { continue }
                    throw failure("Не удалось записать архив")
                }
                guard count > 0 else {
                    throw PortableProjectArchiveFileError.fileSystem("Не удалось записать архив.")
                }
                offset += count
            }
        }
        guard Darwin.fsync(descriptor) == 0 else { throw failure("Не удалось сохранить файл") }
    }

    @discardableResult private static func copyAndHash(
        source:Int32,expectedSize:Int64,destination:Int32?,requireSingleLink:Bool
    ) throws -> String {
        let before = try state(source,requireSingleLink:requireSingleLink)
        guard expectedSize >= 0,expectedSize <= maximumMaterialBytes,before.size == expectedSize else {
            throw PortableProjectArchiveFileError.invalidPackage(
                "Размер материала не совпадает с описанием архива."
            )
        }
        var hasher = SHA256(),copied:Int64 = 0
        var buffer = [UInt8](repeating:0,count:128 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(source,$0.baseAddress,$0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure("Не удалось прочитать материал")
            }
            if count == 0 { break }
            copied += Int64(count)
            guard copied <= expectedSize else {
                throw PortableProjectArchiveFileError.invalidPackage("Материал изменился во время чтения.")
            }
            buffer.withUnsafeBytes {
                hasher.update(bufferPointer:UnsafeRawBufferPointer(rebasing:$0[0..<count]))
            }
            if let destination {
                var offset = 0
                while offset < count {
                    let written = buffer.withUnsafeBytes {
                        Darwin.write(destination,$0.baseAddress!.advanced(by:offset),count-offset)
                    }
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw failure("Не удалось записать материал")
                    }
                    guard written > 0 else {
                        throw PortableProjectArchiveFileError.fileSystem("Не удалось записать материал.")
                    }
                    offset += written
                }
            }
        }
        guard copied == expectedSize,
              try state(source,requireSingleLink:requireSingleLink) == before else {
            throw PortableProjectArchiveFileError.invalidPackage("Материал изменился во время чтения.")
        }
        if let destination,Darwin.fsync(destination) != 0 { throw failure("Не удалось сохранить материал") }
        return hasher.finalize().map { String(format:"%02x",$0) }.joined()
    }

    private static func createDirectory(_ name:String,in parent:Int32) throws {
        guard safeName(name) else {
            throw PortableProjectArchiveFileError.invalidPackage("Небезопасное имя каталога.")
        }
        let result = name.withCString { Darwin.mkdirat(parent,$0,0o700) }
        guard result == 0 else { throw failure("Не удалось создать каталог") }
    }

    private static func syncDirectory(_ descriptor:Int32) throws {
        guard Darwin.fsync(descriptor) == 0 else { throw failure("Не удалось сохранить каталог") }
    }

    private static func materialName(_ ref:Int) -> String { String(format:"%06d.data",ref) }

    private static func checkedMaterialTotal(_ total:Int64,adding bytes:Int64,
                                             message:String) throws -> Int64 {
        guard bytes >= 0,bytes <= maximumMaterialBytes else {
            throw PortableProjectArchiveFileError.invalidPackage(message)
        }
        let (newTotal,overflow) = total.addingReportingOverflow(bytes)
        guard !overflow,newTotal <= maximumTotalMaterialBytes else {
            throw PortableProjectArchiveFileError.invalidPackage(message)
        }
        return newTotal
    }

    private static func sourceURL(
        for material:ProjectMaterial,resolveMaterial:ProjectMaterialFileClient.Resolve
    ) throws -> URL {
        let resolution = resolveMaterial(material)
        guard resolution.availability == .available,let url = resolution.url else {
            throw PortableProjectArchiveFileError.materialUnavailable(
                "Материал «\(material.display_name)» недоступен. Выбери файл заново перед экспортом."
            )
        }
        return url
    }

    static func export(record proposedRecord:PortableProjectRecord,
                       sourceMaterials:[ProjectMaterial],to requestedDestination:URL,
                       resolveMaterial:ProjectMaterialFileClient.Resolve = ProjectMaterialFileClient.live.resolve) throws
        -> PortableProjectArchiveManifest {
        let record = try proposedRecord.validated()
        let sources = sourceMaterials.sorted { ($0.position,$0.id) < ($1.position,$1.id) }
        guard sources.count == record.materials.count,sources.count <= maximumMaterialCount else {
            throw PortableProjectArchiveFileError.invalidPackage(
                "Состав материалов проекта изменился перед экспортом."
            )
        }
        let destination = requestedDestination.pathExtension.lowercased() == "andreyproject"
            ? requestedDestination : requestedDestination.appendingPathExtension("andreyproject")
        guard destination.isFileURL,safeName(destination.lastPathComponent) else {
            throw PortableProjectArchiveFileError.fileSystem("Некорректное место сохранения архива.")
        }
        let parent = destination.deletingLastPathComponent()
        let parentFD = try openDirectory(parent)
        defer { _ = Darwin.close(parentFD) }
        let stagingName = ".andreyplanner-export-\(UUID().uuidString)"
        try createDirectory(stagingName,in:parentFD)
        let stagingFD = try openChild(stagingName,in:parentFD,directory:true)
        var materialsFD:Int32 = -1
        var published = false
        var payloadNames:[String] = []
        defer {
            if !published {
                if materialsFD >= 0 {
                    for name in payloadNames { _ = name.withCString { Darwin.unlinkat(materialsFD,$0,0) } }
                }
                _ = manifestName.withCString { Darwin.unlinkat(stagingFD,$0,0) }
                if materialsFD >= 0 { _ = Darwin.close(materialsFD); materialsFD = -1 }
                _ = materialsName.withCString { Darwin.unlinkat(stagingFD,$0,AT_REMOVEDIR) }
                _ = Darwin.close(stagingFD)
                _ = stagingName.withCString { Darwin.unlinkat(parentFD,$0,AT_REMOVEDIR) }
            } else {
                if materialsFD >= 0 { _ = Darwin.close(materialsFD); materialsFD = -1 }
                _ = Darwin.close(stagingFD)
            }
        }
        try createDirectory(materialsName,in:stagingFD)
        materialsFD = try openChild(materialsName,in:stagingFD,directory:true)
        var payloads:[PortableProjectMaterialPayload] = []
        var total:Int64 = 0
        for (metadata,sourceMaterial) in zip(record.materials,sources) {
            try Task.checkCancellation()
            guard metadata.display_name == sourceMaterial.display_name,
                  metadata.content_type == sourceMaterial.content_type,
                  metadata.byte_size == sourceMaterial.byte_size else {
                throw PortableProjectArchiveFileError.invalidPackage(
                    "Метаданные материала изменились перед экспортом."
                )
            }
            total = try checkedMaterialTotal(
                total,adding:metadata.byte_size,
                message:"Материалы проекта слишком велики для архива."
            )
            let url = try sourceURL(for:sourceMaterial,resolveMaterial:resolveMaterial)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let sourceFD = try openRegular(url)
            defer { _ = Darwin.close(sourceFD) }
            guard fileIdentity(sourceFD) == sourceMaterial.file_identity else {
                throw PortableProjectArchiveFileError.materialUnavailable(
                    "Материал «\(sourceMaterial.display_name)» был заменён. Выбери файл заново перед экспортом."
                )
            }
            let name = materialName(metadata.ref)
            let destinationFD = try createFile(name,in:materialsFD)
            payloadNames.append(name)
            let digest:String
            do {
                digest = try copyAndHash(
                    source:sourceFD,expectedSize:metadata.byte_size,
                    destination:destinationFD,requireSingleLink:false
                )
            } catch {
                _ = Darwin.close(destinationFD)
                throw error
            }
            _ = Darwin.close(destinationFD)
            payloads.append(PortableProjectMaterialPayload(
                ref:metadata.ref,byte_size:metadata.byte_size,sha256:digest
            ))
        }
        let manifest = try PortableProjectArchiveManifest(
            record:record,material_payloads:payloads
        ).validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        guard manifestData.count <= maximumManifestBytes else {
            throw PortableProjectArchiveFileError.invalidPackage("Описание архива слишком велико.")
        }
        let manifestFD = try createFile(manifestName,in:stagingFD)
        do { try writeAll(manifestData,to:manifestFD) }
        catch { _ = Darwin.close(manifestFD); throw error }
        _ = Darwin.close(manifestFD)
        try syncDirectory(materialsFD)
        try syncDirectory(stagingFD)
        let renameResult = stagingName.withCString { sourceName in
            destination.lastPathComponent.withCString { destinationName in
                Darwin.renameatx_np(parentFD,sourceName,parentFD,destinationName,UInt32(RENAME_EXCL))
            }
        }
        guard renameResult == 0 else {
            if errno == EEXIST {
                throw PortableProjectArchiveFileError.fileSystem(
                    "Файл с таким именем уже существует. Выбери другое имя."
                )
            }
            throw failure("Не удалось опубликовать архив проекта")
        }
        published = true
        // A failed directory fsync after an exclusive rename must not be
        // reported as a failed export: the package already exists and retrying
        // would be ambiguous. The package content itself was fully fsync'ed.
        _ = Darwin.fsync(parentFD)
        return manifest
    }

    private static func validatedPackage(
        at packageURL:URL,copyInto destinationFD:Int32? = nil,
        destinationCreated:((String)->Void)? = nil
    )
        throws -> (PortableProjectArchiveManifest,[Int:String]) {
        guard packageURL.isFileURL else {
            throw PortableProjectArchiveFileError.invalidPackage("Архив проекта должен находиться на этом Mac.")
        }
        let packageFD = try openDirectory(packageURL)
        defer { _ = Darwin.close(packageFD) }
        guard try entries(packageFD) == [manifestName,materialsName] else {
            throw PortableProjectArchiveFileError.invalidPackage("Архив содержит посторонние или отсутствующие файлы.")
        }
        let manifestFD = try openChild(manifestName,in:packageFD)
        let data:Data
        do { data = try readAll(manifestFD,maximum:maximumManifestBytes) }
        catch { _ = Darwin.close(manifestFD); throw error }
        _ = Darwin.close(manifestFD)
        let decoder = JSONDecoder()
        let manifest:PortableProjectArchiveManifest
        do { manifest = try decoder.decode(PortableProjectArchiveManifest.self,from:data) }
        catch {
            throw PortableProjectArchiveFileError.invalidPackage(
                "Не удалось прочитать описание архива проекта."
            )
        }
        try manifest.validated()
        guard manifest.material_payloads.count <= maximumMaterialCount else {
            throw PortableProjectArchiveFileError.invalidPackage("В архиве слишком много материалов.")
        }
        let materialsFD = try openChild(materialsName,in:packageFD,directory:true)
        defer { _ = Darwin.close(materialsFD) }
        let expected = Set(manifest.material_payloads.map { materialName($0.ref) })
        guard try entries(materialsFD) == expected else {
            throw PortableProjectArchiveFileError.invalidPackage("Набор материалов архива не совпадает с описанием.")
        }
        var copied:[Int:String] = [:],total:Int64 = 0
        for payload in manifest.material_payloads {
            try Task.checkCancellation()
            total = try checkedMaterialTotal(
                total,adding:payload.byte_size,
                message:"Материалы архива слишком велики."
            )
            let name = materialName(payload.ref)
            let sourceFD = try openChild(name,in:materialsFD)
            defer { _ = Darwin.close(sourceFD) }
            let destinationFileFD:Int32?
            if let destinationFD {
                destinationFileFD = try createFile(name,in:destinationFD)
                // Record ownership immediately after O_EXCL succeeds. This
                // lets the caller remove a partially copied file even when a
                // later payload or checksum fails before this method returns.
                destinationCreated?(name)
            } else {
                destinationFileFD = nil
            }
            let digest:String
            do {
                digest = try copyAndHash(
                    source:sourceFD,expectedSize:payload.byte_size,
                    destination:destinationFileFD,requireSingleLink:true
                )
            } catch {
                if let destinationFileFD { _ = Darwin.close(destinationFileFD) }
                throw error
            }
            if let destinationFileFD { _ = Darwin.close(destinationFileFD) }
            guard digest == payload.sha256 else {
                throw PortableProjectArchiveFileError.invalidPackage(
                    "Контрольная сумма материала архива не совпадает."
                )
            }
            copied[payload.ref] = name
        }
        if let destinationFD { try syncDirectory(destinationFD) }
        return (manifest,copied)
    }

    static func inspect(at packageURL:URL) throws -> PortableProjectArchivePreview {
        let (manifest,_) = try validatedPackage(at:packageURL)
        return PortableProjectArchivePreview(packageURL:packageURL,manifest:manifest)
    }

    private static func openOrCreateManagedRoot(_ root:URL) throws -> Int32 {
        guard root.isFileURL,safeName(root.lastPathComponent) else {
            throw PortableProjectArchiveFileError.fileSystem("Некорректная папка импортированных материалов.")
        }
        let parentFD = try openDirectory(root.deletingLastPathComponent())
        defer { _ = Darwin.close(parentFD) }
        var descriptor = root.lastPathComponent.withCString {
            Darwin.openat(parentFD,$0,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        if descriptor < 0,errno == ENOENT {
            try createDirectory(root.lastPathComponent,in:parentFD)
            try syncDirectory(parentFD)
            descriptor = root.lastPathComponent.withCString {
                Darwin.openat(parentFD,$0,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        guard descriptor >= 0 else { throw failure("Не удалось открыть хранилище материалов") }
        var info = stat()
        guard Darwin.fstat(descriptor,&info) == 0,
              mode_t(info.st_mode) & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == geteuid(),info.st_nlink >= 2 else {
            _ = Darwin.close(descriptor)
            throw PortableProjectArchiveFileError.fileSystem(
                "Хранилище импортированных материалов не прошло проверку безопасности."
            )
        }
        _ = Darwin.fchmod(descriptor,0o700)
        return descriptor
    }

    static func prepareImport(from packageURL:URL,managedRoot:URL,
                              prepareMaterial:ProjectMaterialFileClient.Prepare) throws
        -> PreparedPortableProjectImport {
        let rootFD = try openOrCreateManagedRoot(managedRoot)
        defer { _ = Darwin.close(rootFD) }
        let directoryName = "\(UUID().uuidString).andreyproject-materials"
        try createDirectory(directoryName,in:rootFD)
        let directoryFD = try openChild(directoryName,in:rootFD,directory:true)
        let identity = try directoryState(directoryFD)
        var succeeded = false
        var copiedNames:[String] = []
        defer {
            if !succeeded {
                for name in copiedNames { _ = name.withCString { Darwin.unlinkat(directoryFD,$0,0) } }
                _ = pendingMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
                _ = directoryName.withCString { Darwin.unlinkat(rootFD,$0,AT_REMOVEDIR) }
                _ = Darwin.fsync(rootFD)
            }
            _ = Darwin.close(directoryFD)
        }
        let markerFD = try createFile(pendingMarkerName,in:directoryFD)
        try writeAll(pendingMarkerData,to:markerFD)
        _ = Darwin.close(markerFD)
        let (manifest,copied) = try validatedPackage(
            at:packageURL,copyInto:directoryFD,
            destinationCreated:{ copiedNames.append($0) }
        )
        var inputs:[Int:ProjectMaterialInput] = [:]
        for metadata in manifest.record.materials {
            guard let name = copied[metadata.ref] else {
                throw PortableProjectArchiveFileError.invalidPackage("В архиве отсутствует материал проекта.")
            }
            let url = managedRoot.appendingPathComponent(directoryName,isDirectory:true)
                .appendingPathComponent(name,isDirectory:false)
            var input = try prepareMaterial(url)
            let checkFD = try openRegular(url)
            let digest:String
            do {
                let actual = try state(checkFD)
                guard actual.size == metadata.byte_size,
                      input.byte_size == metadata.byte_size,
                      input.file_identity == fileIdentity(checkFD) else {
                    throw PortableProjectArchiveFileError.invalidPackage(
                        "Импортированный материал изменился при подготовке."
                    )
                }
                digest = try copyAndHash(
                    source:checkFD,expectedSize:metadata.byte_size,
                    destination:nil,requireSingleLink:true
                )
            } catch {
                _ = Darwin.close(checkFD)
                throw error
            }
            _ = Darwin.close(checkFD)
            guard digest == manifest.material_payloads[metadata.ref-1].sha256 else {
                throw PortableProjectArchiveFileError.invalidPackage(
                    "Импортированный материал изменился после проверки."
                )
            }
            input.display_name = metadata.display_name
            input.content_type = metadata.content_type
            inputs[metadata.ref] = try input.validated()
        }
        try syncDirectory(directoryFD)
        try syncDirectory(rootFD)
        succeeded = true
        return PreparedPortableProjectImport(
            manifest:manifest,
            managedDirectory:managedRoot.appendingPathComponent(directoryName,isDirectory:true),
            materialInputs:inputs,directoryDevice:identity.device,directoryInode:identity.inode
        )
    }

    private static func fileIdentity(_ descriptor:Int32) -> String {
        var info = stat()
        guard Darwin.fstat(descriptor,&info) == 0 else { return "" }
        let birth = info.st_birthtimespec
        return "\(UInt64(info.st_dev)):\(UInt64(info.st_ino)):\(birth.tv_sec):\(birth.tv_nsec)"
    }

    static func finalizePreparedImport(_ prepared:PreparedPortableProjectImport) {
        guard let (rootFD,directoryFD) = try? verifiedPreparedDirectory(prepared) else { return }
        defer { _ = Darwin.close(directoryFD); _ = Darwin.close(rootFD) }
        // Publish durable ownership before removing the recovery marker. If
        // marker creation cannot be made durable, leave `pending` intact so a
        // later startup can retry without mistaking a lookalike directory for
        // app-owned data.
        guard validMarker(pendingMarkerName,data:pendingMarkerData,in:directoryFD) ||
                validMarker(managedMarkerName,data:managedMarkerData,in:directoryFD),
              establishManagedOwnership(in:directoryFD) else { return }
        _ = pendingMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
        _ = Darwin.fsync(directoryFD)
        _ = Darwin.fsync(rootFD)
    }

    private static func establishManagedOwnership(in directoryFD:Int32) -> Bool {
        guard let members = try? entries(directoryFD) else { return false }
        if members.contains(managedMarkerName) {
            return validMarker(managedMarkerName,data:managedMarkerData,in:directoryFD)
        }
        guard let markerFD = try? createFile(managedMarkerName,in:directoryFD) else { return false }
        var complete = false
        defer {
            _ = Darwin.close(markerFD)
            if !complete {
                _ = managedMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
            }
        }
        do {
            try writeAll(managedMarkerData,to:markerFD)
            try syncDirectory(directoryFD)
            complete = true
            return true
        } catch {
            return false
        }
    }

    private static func validMarker(_ name:String,data expected:Data,in directoryFD:Int32) -> Bool {
        guard let markerFD = try? openChild(name,in:directoryFD) else { return false }
        defer { _ = Darwin.close(markerFD) }
        guard (try? state(markerFD)) != nil,
              let data = try? readAll(markerFD,maximum:64) else { return false }
        return data == expected
    }

    static func discardPreparedImport(_ prepared:PreparedPortableProjectImport) {
        guard let (rootFD,directoryFD) = try? verifiedPreparedDirectory(prepared) else { return }
        defer { _ = Darwin.close(directoryFD); _ = Darwin.close(rootFD) }
        guard validMarker(pendingMarkerName,data:pendingMarkerData,in:directoryFD),
              let names = try? entries(directoryFD),names.contains(pendingMarkerName) else { return }
        let payloadNames = names.filter { $0 != pendingMarkerName }
        guard payloadNames.allSatisfy({ $0.hasSuffix(".data") }) else { return }
        for name in payloadNames {
            _ = name.withCString { Darwin.unlinkat(directoryFD,$0,0) }
        }
        _ = pendingMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
        _ = Darwin.fsync(directoryFD)
        _ = prepared.managedDirectory.lastPathComponent.withCString {
            Darwin.unlinkat(rootFD,$0,AT_REMOVEDIR)
        }
        _ = Darwin.fsync(rootFD)
    }

    /// Removes an app-owned material copy after its database relationship has
    /// already been removed or redirected. User-selected files are never
    /// touched: the path must point directly into a verified managed import
    /// directory and the open file must still have the identity stored in the
    /// database.
    @discardableResult static func removeManagedMaterialCopy(
        _ material:ProjectMaterial,from root:URL,
        unlessReferencedBy remainingMaterials:[ProjectMaterial]
    ) -> Bool {
        guard root.isFileURL else { return false }
        let materialURL = URL(fileURLWithPath:material.last_known_path).standardizedFileURL
        guard !remainingMaterials.contains(where:{
            URL(fileURLWithPath:$0.last_known_path).standardizedFileURL == materialURL
        }) else { return false }
        let directoryURL = materialURL.deletingLastPathComponent()
        guard directoryURL.deletingLastPathComponent().standardizedFileURL.path ==
                root.standardizedFileURL.path,
              directoryURL.lastPathComponent.hasSuffix(".andreyproject-materials"),
              safeName(directoryURL.lastPathComponent),safeName(materialURL.lastPathComponent),
              materialURL.lastPathComponent.hasSuffix(".data") else { return false }
        guard let rootFD = try? openDirectory(root) else { return false }
        defer { _ = Darwin.close(rootFD) }
        guard let directoryFD = try? openChild(
            directoryURL.lastPathComponent,in:rootFD,directory:true
        ) else { return false }
        var directoryIsOpen = true
        defer { if directoryIsOpen { _ = Darwin.close(directoryFD) } }
        guard let members = try? entries(directoryFD),
              members.contains(materialURL.lastPathComponent),
              (members.contains(pendingMarkerName) || members.contains(managedMarkerName)),
              members.allSatisfy({
                  $0 == pendingMarkerName || $0 == managedMarkerName || $0.hasSuffix(".data")
              }),
              (validMarker(pendingMarkerName,data:pendingMarkerData,in:directoryFD) ||
                validMarker(managedMarkerName,data:managedMarkerData,in:directoryFD)),
              let fileFD = try? openChild(materialURL.lastPathComponent,in:directoryFD) else {
            return false
        }
        let identityMatches = (try? state(fileFD)) != nil &&
            fileIdentity(fileFD) == material.file_identity
        _ = Darwin.close(fileFD)
        guard identityMatches else { return false }
        let unlinked = materialURL.lastPathComponent.withCString {
            Darwin.unlinkat(directoryFD,$0,0)
        }
        guard unlinked == 0 else { return false }
        _ = Darwin.fsync(directoryFD)

        guard var remaining = try? entries(directoryFD) else { return true }
        let ownershipMarkers:Set<String> = [pendingMarkerName,managedMarkerName]
        if remaining.subtracting(ownershipMarkers).isEmpty {
            _ = pendingMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
            _ = managedMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
            _ = Darwin.fsync(directoryFD)
            remaining.subtract(ownershipMarkers)
        }
        if remaining.isEmpty {
            _ = Darwin.close(directoryFD)
            directoryIsOpen = false
            _ = directoryURL.lastPathComponent.withCString {
                Darwin.unlinkat(rootFD,$0,AT_REMOVEDIR)
            }
        }
        _ = Darwin.fsync(rootFD)
        return true
    }

    private static func verifiedPreparedDirectory(_ prepared:PreparedPortableProjectImport) throws
        -> (Int32,Int32) {
        let rootFD = try openDirectory(prepared.managedDirectory.deletingLastPathComponent())
        do {
            let directoryFD = try openChild(
                prepared.managedDirectory.lastPathComponent,in:rootFD,directory:true
            )
            let actual = try directoryState(directoryFD)
            if let device = prepared.directoryDevice,actual.device != device {
                _ = Darwin.close(directoryFD); throw PortableProjectArchiveFileError.fileSystem("Каталог импорта был заменён.")
            }
            if let inode = prepared.directoryInode,actual.inode != inode {
                _ = Darwin.close(directoryFD); throw PortableProjectArchiveFileError.fileSystem("Каталог импорта был заменён.")
            }
            return (rootFD,directoryFD)
        } catch {
            _ = Darwin.close(rootFD)
            throw error
        }
    }

    /// Finalizes markers for directories already referenced by the database
    /// and removes old unreferenced imports, including finalized copies whose
    /// database relationship was later removed. It never follows a symlink
    /// and only touches private managed directories with the expected shape.
    static func scavengeManagedImports(at root:URL,referencedMaterialPaths:Set<String>,
                                       olderThan cutoff:Date = Date().addingTimeInterval(-86_400)) {
        guard FileManager.default.fileExists(atPath:root.path) else { return }
        guard let rootFD = try? openOrCreateManagedRoot(root),
              let names = try? entries(rootFD) else { return }
        defer { _ = Darwin.close(rootFD) }
        for name in names where name.hasSuffix(".andreyproject-materials") {
            guard let directoryFD = try? openChild(name,in:rootFD,directory:true) else { continue }
            defer { _ = Darwin.close(directoryFD) }
            guard let members = try? entries(directoryFD),
                  (members.contains(pendingMarkerName) || members.contains(managedMarkerName)),
                  members.allSatisfy({
                      $0 == pendingMarkerName || $0 == managedMarkerName || $0.hasSuffix(".data")
                  }),
                  (validMarker(pendingMarkerName,data:pendingMarkerData,in:directoryFD) ||
                    validMarker(managedMarkerName,data:managedMarkerData,in:directoryFD)) else {
                continue
            }
            let directoryPath = root.appendingPathComponent(name,isDirectory:true).path + "/"
            if referencedMaterialPaths.contains(where:{ $0.hasPrefix(directoryPath) }) {
                if members.contains(pendingMarkerName) {
                    guard establishManagedOwnership(in:directoryFD) else { continue }
                    _ = pendingMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
                    _ = Darwin.fsync(directoryFD)
                }
                continue
            }
            var info = stat()
            guard Darwin.fstat(directoryFD,&info) == 0,
                  Date(timeIntervalSince1970:TimeInterval(info.st_mtimespec.tv_sec)) < cutoff else { continue }
            let payloadNames = members.filter {
                $0 != pendingMarkerName && $0 != managedMarkerName
            }
            guard payloadNames.allSatisfy({ $0.hasSuffix(".data") }) else { continue }
            for member in payloadNames {
                _ = member.withCString { Darwin.unlinkat(directoryFD,$0,0) }
            }
            if members.contains(pendingMarkerName) {
                _ = pendingMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
            }
            if members.contains(managedMarkerName) {
                _ = managedMarkerName.withCString { Darwin.unlinkat(directoryFD,$0,0) }
            }
            _ = name.withCString { Darwin.unlinkat(rootFD,$0,AT_REMOVEDIR) }
        }
        _ = Darwin.fsync(rootFD)
    }
}
