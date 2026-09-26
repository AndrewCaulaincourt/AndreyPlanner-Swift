import XCTest
import Foundation
@testable import PlannerApp
import PlannerCore

final class PortableProjectArchiveFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "portable-project-files-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func fixture() throws -> (PortableProjectRecord, ProjectMaterial, Data) {
        let bytes = Data("portable material bytes".utf8)
        let source = directory.appendingPathComponent("requirements.txt")
        try bytes.write(to: source)
        let input = try ProjectMaterialFileClient.live.prepare(source)
        let stamp = "2026-09-19T10:00:00Z"
        let material = ProjectMaterial(
            id: 10, project_id: 20, input: input, position: 0,
            created_at: stamp, updated_at: stamp
        )
        let record = PortableProjectRecord(
            project: PortableProject(
                input: ProjectInput(name: "Платформа"),
                created_at: stamp, updated_at: stamp
            ),
            materials: [
                PortableProjectMaterial(
                    ref: 1, display_name: material.display_name,
                    content_type: material.content_type, byte_size: material.byte_size,
                    position: 0, created_at: stamp, updated_at: stamp
                )
            ]
        )
        return (record, material, bytes)
    }

    func testArchiveCopiesAndVerifiesMaterialWithoutLeakingSourcePath() throws {
        let (record, material, bytes) = try fixture()
        let destination = directory.appendingPathComponent("Платформа.andreyproject")

        let manifest = try PortableProjectArchiveFiles.export(
            record: record, sourceMaterials: [material], to: destination
        )
        let preview = try PortableProjectArchiveFiles.inspect(at: destination)

        XCTAssertEqual(preview.manifest, manifest)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("materials/000001.data")),
            bytes
        )
        let manifestText = try String(
            contentsOf: destination.appendingPathComponent("manifest.json"), encoding: .utf8
        )
        XCTAssertFalse(manifestText.contains(material.last_known_path))
        XCTAssertFalse(manifestText.contains(material.bookmark_data.base64EncodedString()))

        let managed = directory.appendingPathComponent("Imported Materials", isDirectory: true)
        let prepared = try PortableProjectArchiveFiles.prepareImport(
            from: destination, managedRoot: managed,
            prepareMaterial: ProjectMaterialFileClient.live.prepare
        )
        let imported = try XCTUnwrap(prepared.materialInputs[1])
        XCTAssertEqual(imported.display_name, material.display_name)
        XCTAssertEqual(imported.content_type, material.content_type)
        XCTAssertEqual(imported.byte_size, Int64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: imported.last_known_path)), bytes)
        XCTAssertTrue(imported.last_known_path.hasPrefix(prepared.managedDirectory.path + "/"))
    }

    func testArchiveRejectsTamperedAndSymbolicLinkPayloads() throws {
        let (record, material, bytes) = try fixture()
        let destination = directory.appendingPathComponent("tampered.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record: record, sourceMaterials: [material], to: destination
        )
        let payload = destination.appendingPathComponent("materials/000001.data")
        try Data(repeating:0x78,count:bytes.count).write(to: payload)
        XCTAssertThrowsError(try PortableProjectArchiveFiles.inspect(at: destination))

        try FileManager.default.removeItem(at: payload)
        try FileManager.default.createSymbolicLink(at: payload, withDestinationURL: material.lastKnownURL)
        XCTAssertThrowsError(try PortableProjectArchiveFiles.inspect(at: destination))
    }

    func testPrepareImportRemovesPartialCopiesWhenLaterChecksumFails() throws {
        var (record,firstMaterial,_) = try fixture()
        let secondBytes = Data("second portable material".utf8)
        let secondSource = directory.appendingPathComponent("second.txt")
        try secondBytes.write(to:secondSource)
        let secondInput = try ProjectMaterialFileClient.live.prepare(secondSource)
        let stamp = "2026-09-19T10:00:00Z"
        let secondMaterial = ProjectMaterial(
            id:11,project_id:firstMaterial.project_id,input:secondInput,position:1,
            created_at:stamp,updated_at:stamp
        )
        record.materials.append(PortableProjectMaterial(
            ref:2,display_name:secondMaterial.display_name,
            content_type:secondMaterial.content_type,byte_size:secondMaterial.byte_size,
            position:1,created_at:stamp,updated_at:stamp
        ))
        let package = directory.appendingPathComponent("partial-failure.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[firstMaterial,secondMaterial],to:package
        )
        try Data(repeating:0x78,count:secondBytes.count).write(
            to:package.appendingPathComponent("materials/000002.data")
        )
        let managedRoot = directory.appendingPathComponent("partial-managed",isDirectory:true)

        XCTAssertThrowsError(try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        ))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                at:managedRoot,includingPropertiesForKeys:nil
            ),[]
        )
    }

    func testArchiveRejectsHardLinkedPayloadAndUnexpectedEntry() throws {
        let (record, material, _) = try fixture()
        let hardLinked = directory.appendingPathComponent("hardlink.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[material],to:hardLinked
        )
        let payload = hardLinked.appendingPathComponent("materials/000001.data")
        try FileManager.default.removeItem(at:payload)
        try FileManager.default.linkItem(at:material.lastKnownURL,to:payload)
        XCTAssertThrowsError(try PortableProjectArchiveFiles.inspect(at:hardLinked))

        let extra = directory.appendingPathComponent("extra.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[material],to:extra
        )
        try Data().write(to:extra.appendingPathComponent(".DS_Store"))
        XCTAssertThrowsError(try PortableProjectArchiveFiles.inspect(at:extra))
    }

    func testImportRejectsSymbolicLinkManagedRootAndDiscardIsMarkerBound() throws {
        let (record,material,_) = try fixture()
        let package = directory.appendingPathComponent("source.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[material],to:package
        )
        let actualRoot = directory.appendingPathComponent("actual-root",isDirectory:true)
        try FileManager.default.createDirectory(at:actualRoot,withIntermediateDirectories:false)
        let symbolicRoot = directory.appendingPathComponent("linked-root",isDirectory:true)
        try FileManager.default.createSymbolicLink(at:symbolicRoot,withDestinationURL:actualRoot)
        XCTAssertThrowsError(try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:symbolicRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        ))

        let managed = directory.appendingPathComponent("managed",isDirectory:true)
        let prepared = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managed,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath:prepared.managedDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:prepared.managedDirectory
            .appendingPathComponent(".andreyplanner-import-pending").path))
        XCTAssertEqual(try Data(contentsOf:prepared.managedDirectory
            .appendingPathComponent(".andreyplanner-import-pending")),Data("pending\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath:prepared.managedDirectory
            .appendingPathComponent(".andreyplanner-import-managed").path))
        PortableProjectArchiveFiles.discardPreparedImport(prepared)
        XCTAssertFalse(FileManager.default.fileExists(atPath:prepared.managedDirectory.path))

        let finalized = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managed,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        PortableProjectArchiveFiles.finalizePreparedImport(finalized)
        XCTAssertFalse(FileManager.default.fileExists(atPath:finalized.managedDirectory
            .appendingPathComponent(".andreyplanner-import-pending").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:finalized.managedDirectory
            .appendingPathComponent(".andreyplanner-import-managed").path))
        XCTAssertEqual(try Data(contentsOf:finalized.managedDirectory
            .appendingPathComponent(".andreyplanner-import-managed")),Data("managed\n".utf8))
        PortableProjectArchiveFiles.discardPreparedImport(finalized)
        XCTAssertTrue(FileManager.default.fileExists(atPath:finalized.managedDirectory.path))
    }

    func testManagedCopyIsRemovedWithoutTouchingUserOwnedSource() throws {
        let (record,sourceMaterial,bytes) = try fixture()
        let package = directory.appendingPathComponent("managed-copy.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[sourceMaterial],to:package
        )
        let managedRoot = directory.appendingPathComponent("managed-copies",isDirectory:true)
        let prepared = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        PortableProjectArchiveFiles.finalizePreparedImport(prepared)
        let importedInput = try XCTUnwrap(prepared.materialInputs[1])
        let imported = ProjectMaterial(
            id:100,project_id:200,input:importedInput,position:0,
            created_at:"2026-09-19T10:00:00Z",updated_at:"2026-09-19T10:00:00Z"
        )

        XCTAssertTrue(PortableProjectArchiveFiles.removeManagedMaterialCopy(
            imported,from:managedRoot,unlessReferencedBy:[]
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath:imported.last_known_path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:prepared.managedDirectory.path))
        XCTAssertEqual(try Data(contentsOf:sourceMaterial.lastKnownURL),bytes)

        XCTAssertFalse(PortableProjectArchiveFiles.removeManagedMaterialCopy(
            sourceMaterial,from:managedRoot,unlessReferencedBy:[]
        ))
        XCTAssertEqual(try Data(contentsOf:sourceMaterial.lastKnownURL),bytes)
    }

    func testManagedCopyIsKeptWhileAnotherMaterialReferencesIt() throws {
        let (record,sourceMaterial,bytes) = try fixture()
        let package = directory.appendingPathComponent("shared-copy.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[sourceMaterial],to:package
        )
        let managedRoot = directory.appendingPathComponent("shared-managed",isDirectory:true)
        let prepared = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        PortableProjectArchiveFiles.finalizePreparedImport(prepared)
        let importedInput = try XCTUnwrap(prepared.materialInputs[1])
        let removedRelationship = ProjectMaterial(
            id:100,project_id:200,input:importedInput,position:0,
            created_at:"2026-09-19T10:00:00Z",updated_at:"2026-09-19T10:00:00Z"
        )
        let remainingRelationship = ProjectMaterial(
            id:101,project_id:201,input:importedInput,position:0,
            created_at:"2026-09-19T10:00:00Z",updated_at:"2026-09-19T10:00:00Z"
        )

        XCTAssertFalse(PortableProjectArchiveFiles.removeManagedMaterialCopy(
            removedRelationship,from:managedRoot,unlessReferencedBy:[remainingRelationship]
        ))
        XCTAssertEqual(
            try Data(contentsOf:URL(fileURLWithPath:importedInput.last_known_path)),bytes
        )
        XCTAssertTrue(PortableProjectArchiveFiles.removeManagedMaterialCopy(
            remainingRelationship,from:managedRoot,unlessReferencedBy:[]
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath:prepared.managedDirectory.path))
    }

    func testScavengerRemovesFinalizedOrphanAndKeepsReferencedImport() throws {
        let (record,material,_) = try fixture()
        let package = directory.appendingPathComponent("scavenge.andreyproject")
        _ = try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[material],to:package
        )
        let managedRoot = directory.appendingPathComponent("scavenge-root",isDirectory:true)
        let orphan = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        let referenced = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        let fresh = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        let interruptedButReferenced = try PortableProjectArchiveFiles.prepareImport(
            from:package,managedRoot:managedRoot,
            prepareMaterial:ProjectMaterialFileClient.live.prepare
        )
        PortableProjectArchiveFiles.finalizePreparedImport(orphan)
        PortableProjectArchiveFiles.finalizePreparedImport(referenced)
        let referencedPath = try XCTUnwrap(referenced.materialInputs[1]?.last_known_path)
        let interruptedPath = try XCTUnwrap(
            interruptedButReferenced.materialInputs[1]?.last_known_path
        )

        PortableProjectArchiveFiles.scavengeManagedImports(
            at:managedRoot,referencedMaterialPaths:[referencedPath,interruptedPath],
            olderThan:.distantPast
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath:orphan.managedDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:fresh.managedDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:interruptedButReferenced.managedDirectory
            .appendingPathComponent(".andreyplanner-import-pending").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:interruptedButReferenced.managedDirectory
            .appendingPathComponent(".andreyplanner-import-managed").path))

        let unexpected = managedRoot.appendingPathComponent(
            "unexpected.andreyproject-materials",isDirectory:true
        )
        try FileManager.default.createDirectory(at:unexpected,withIntermediateDirectories:false)
        let sentinel = unexpected.appendingPathComponent("sentinel.data")
        try Data("keep".utf8).write(to:sentinel)
        try Data("forged\n".utf8).write(
            to:unexpected.appendingPathComponent(".andreyplanner-import-managed")
        )
        let lookalikeInput = try ProjectMaterialFileClient.live.prepare(sentinel)
        let lookalike = ProjectMaterial(
            id:999,project_id:999,input:lookalikeInput,position:0,
            created_at:"2026-09-19T10:00:00Z",updated_at:"2026-09-19T10:00:00Z"
        )
        XCTAssertFalse(PortableProjectArchiveFiles.removeManagedMaterialCopy(
            lookalike,from:managedRoot,unlessReferencedBy:[]
        ))
        PortableProjectArchiveFiles.scavengeManagedImports(
            at:managedRoot,referencedMaterialPaths:[referencedPath,interruptedPath],
            olderThan:.distantFuture
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath:orphan.managedDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:fresh.managedDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:referenced.managedDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:referencedPath))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath:interruptedButReferenced.managedDirectory.path
        ))
        XCTAssertEqual(try Data(contentsOf:sentinel),Data("keep".utf8))
    }

    func testArchiveNeverOverwritesExistingDestination() throws {
        let (record, material, _) = try fixture()
        let destination = directory.appendingPathComponent("existing.andreyproject")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let sentinel = destination.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        XCTAssertThrowsError(try PortableProjectArchiveFiles.export(
            record: record, sourceMaterials: [material], to: destination
        ))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testExportRejectsSameSizeFileReplacementAfterResolution() throws {
        let (record, material, bytes) = try fixture()
        let source = material.lastKnownURL
        let replacement = directory.appendingPathComponent("replacement.txt")
        try Data(repeating:0x78,count:bytes.count).write(to:replacement)

        let destination = directory.appendingPathComponent("replaced.andreyproject")
        let staleResolution:ProjectMaterialFileClient.Resolve = { _ in
            // Simulate a pathname swap after bookmark resolution has already
            // accepted the saved file but before export opens the pathname.
            try? FileManager.default.removeItem(at:source)
            try? FileManager.default.moveItem(at:replacement,to:source)
            return ProjectMaterialFileResolution(
                availability:.available,url:source,refreshedInput:nil
            )
        }
        XCTAssertThrowsError(try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[material],to:destination,
            resolveMaterial:staleResolution
        ))
        let replacementInput = try ProjectMaterialFileClient.live.prepare(source)
        XCTAssertEqual(replacementInput.byte_size,material.byte_size)
        XCTAssertNotEqual(replacementInput.file_identity,material.file_identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath:destination.path))
    }

    func testExportRejectsInt64MaximumMaterialSizeWithoutOverflow() throws {
        let (baseRecord, baseMaterial, _) = try fixture()
        let stamp = "2026-09-19T10:00:00Z"
        var record = baseRecord
        record.materials = [
            PortableProjectMaterial(
                ref:1,display_name:baseMaterial.display_name,
                content_type:baseMaterial.content_type,
                byte_size:baseMaterial.byte_size,position:0,
                created_at:stamp,updated_at:stamp
            ),
            PortableProjectMaterial(
                ref:2,display_name:"oversized.bin",content_type:"public.data",
                byte_size:Int64.max,position:1,created_at:stamp,updated_at:stamp
            )
        ]
        let oversized = ProjectMaterial(
            id:11,project_id:baseMaterial.project_id,
            input:ProjectMaterialInput(
                display_name:"oversized.bin",content_type:"public.data",
                byte_size:Int64.max,bookmark_data:Data([0]),
                last_known_path:"/missing/oversized.bin",file_identity:"oversized"
            ),position:1,created_at:stamp,updated_at:stamp
        )

        XCTAssertThrowsError(try PortableProjectArchiveFiles.export(
            record:record,sourceMaterials:[baseMaterial,oversized],
            to:directory.appendingPathComponent("overflow.andreyproject")
        ))
    }

    func testInspectRejectsInt64MaximumMaterialSizeWithoutOverflow() throws {
        let stamp = "2026-09-19T10:00:00Z"
        let package = directory.appendingPathComponent(
            "malicious-overflow.andreyproject",isDirectory:true
        )
        let materials = package.appendingPathComponent("materials",isDirectory:true)
        try FileManager.default.createDirectory(at:materials,withIntermediateDirectories:true)
        var record = PortableProjectRecord(
            project:PortableProject(
                input:ProjectInput(name:"Переполнение"),created_at:stamp,updated_at:stamp
            )
        )
        record.materials = [
            PortableProjectMaterial(
                ref:1,display_name:"small.bin",content_type:"public.data",
                byte_size:1,position:0,created_at:stamp,updated_at:stamp
            ),
            PortableProjectMaterial(
                ref:2,display_name:"oversized.bin",content_type:"public.data",
                byte_size:Int64.max,position:1,created_at:stamp,updated_at:stamp
            )
        ]
        let manifest = PortableProjectArchiveManifest(
            exported_at:stamp,record:record,material_payloads:[
                PortableProjectMaterialPayload(
                    ref:1,byte_size:1,
                    sha256:"ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"
                ),
                PortableProjectMaterialPayload(
                    ref:2,byte_size:Int64.max,sha256:String(repeating:"a",count:64)
                )
            ]
        )
        try JSONEncoder().encode(manifest).write(
            to:package.appendingPathComponent("manifest.json")
        )
        try Data("a".utf8).write(to:materials.appendingPathComponent("000001.data"))
        try Data().write(to:materials.appendingPathComponent("000002.data"))

        XCTAssertThrowsError(try PortableProjectArchiveFiles.inspect(at:package))
    }
}

private extension ProjectMaterial {
    var lastKnownURL: URL { URL(fileURLWithPath: last_known_path) }
}
