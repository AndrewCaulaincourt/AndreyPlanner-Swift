import Foundation
import XCTest
@testable import PlannerApp
@testable import PlannerCore

private final class ProjectArchiveRecorder:@unchecked Sendable {
    private let lock = NSLock()
    private var discardedStorage = 0
    private var inspectedURLsStorage:[URL] = []

    var discarded:Int {
        lock.lock(); defer { lock.unlock() }
        return discardedStorage
    }
    var inspectedURLs:[URL] {
        lock.lock(); defer { lock.unlock() }
        return inspectedURLsStorage
    }

    func discard(_ prepared:PreparedPortableProjectImport) {
        lock.lock(); discardedStorage += 1; lock.unlock()
        try? FileManager.default.removeItem(at:prepared.managedDirectory)
    }
    func inspect(_ url:URL) {
        lock.lock(); inspectedURLsStorage.append(url); lock.unlock()
    }
}

@MainActor final class ProjectArchiveAppModelTests:XCTestCase {
    func testFinderOpenBeforeModelAttachmentWaitsForStartupAndOnlyShowsPreview() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        let packageURL = directory.appendingPathComponent("source.andreyproject",isDirectory:true)
        let manifest = try archiveManifest()
        let recorder = ProjectArchiveRecorder()
        let model = AppModel(
            storeURL:databaseURL,
            projectArchiveFileClient:archiveClient(
                manifest:manifest,directory:directory,recorder:recorder
            ),
            automaticallyOpen:false
        )
        let delegate = PlannerAppDelegate()
        model.showOnboarding = true

        delegate.handleExternalDocumentURLs([packageURL,packageURL])
        delegate.attach(model:model)
        await Task.yield()

        XCTAssertFalse(model.showOnboarding,"A Finder archive must take presentation priority without being hidden behind onboarding.")
        XCTAssertEqual(model.pendingExternalProjectArchiveOpenCount,1)
        XCTAssertTrue(recorder.inspectedURLs.isEmpty)
        XCTAssertTrue(model.projectRecords.isEmpty)

        model.openStore()
        let previewed = await waitUntil {
            model.projectArchivePreview?.sourceURL == packageURL &&
                model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(previewed)
        XCTAssertEqual(recorder.inspectedURLs,[packageURL])
        XCTAssertEqual(model.pendingExternalProjectArchiveOpenCount,0)
        XCTAssertTrue(model.projectRecords.isEmpty,"Opening from Finder must not import before confirmation.")
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertNil(model.projectArchiveReport)
    }

    func testExternalOpenWaitsUntilRecoveryReportIsDismissed() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let packageURL = directory.appendingPathComponent("queued.andreyproject",isDirectory:true)
        let manifest = try archiveManifest()
        let recorder = ProjectArchiveRecorder()
        let model = AppModel(
            storeURL:directory.appendingPathComponent("planner.sqlite3"),
            projectArchiveFileClient:archiveClient(
                manifest:manifest,directory:directory,recorder:recorder
            )
        )
        let ready = await waitUntil {
            model.dataReady && model.recoveryActivity == .idle && model.pendingFileOperations == 0
        }
        XCTAssertTrue(ready)
        model.recoveryReport = AppRecoveryReport(
            kind:.jsonImport,
            summary:DatabaseSummary(
                sqliteVersion:10,databaseID:"recovery",projects:0,tasks:0,
                notes:0,materials:0,messages:0
            ),
            emergencyBackupURL:directory.appendingPathComponent("emergency.sqlite3"),
            warnings:[]
        )

        model.enqueueExternalProjectArchives([packageURL])
        try? await Task.sleep(nanoseconds:350_000_000)
        XCTAssertEqual(model.pendingExternalProjectArchiveOpenCount,1)
        XCTAssertTrue(recorder.inspectedURLs.isEmpty)
        XCTAssertNil(model.projectArchivePreview)

        model.dismissRecoveryReport()
        let previewed = await waitUntil {
            model.projectArchivePreview?.sourceURL == packageURL &&
                model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(previewed)
        XCTAssertEqual(recorder.inspectedURLs,[packageURL])
        XCTAssertTrue(model.projectRecords.isEmpty)
    }

    func testPortableProjectPreviewImportsAsNewProjectAndReloadsSnapshot() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        let packageURL = directory.appendingPathComponent("source.andreyproject",isDirectory:true)
        let manifest = try archiveManifest()
        let recorder = ProjectArchiveRecorder()
        let model = AppModel(
            storeURL:databaseURL,
            projectArchiveFileClient:archiveClient(
                manifest:manifest,directory:directory,recorder:recorder
            )
        )
        let becameReady = await waitUntil {
            model.dataReady && model.recoveryActivity == .idle &&
                model.pendingFileOperations == 0
        }
        XCTAssertTrue(becameReady)

        model.inspectProjectArchive(at:packageURL)
        let showedPreview = await waitUntil {
            model.projectArchivePreview != nil && model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(showedPreview)
        XCTAssertEqual(model.projectArchivePreview?.taskCount,1)
        XCTAssertEqual(model.projectArchiveImportName,"Платформа")

        model.projectArchiveImportName = "Платформа из архива"
        model.confirmProjectArchiveImport()
        let imported = await waitUntil {
            model.projectArchiveReport?.projectName == "Платформа из архива" &&
                model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(imported)
        XCTAssertEqual(model.projectRecords.map(\.name),["Платформа из архива"])
        XCTAssertEqual(model.tasks.map(\.title),["Собрать API"])
        XCTAssertEqual(model.pendingFileOperations,0)
        XCTAssertEqual(recorder.discarded,0)
    }

    func testFailedPortableProjectImportDiscardsPreparedManagedFiles() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let databaseURL = directory.appendingPathComponent("planner.sqlite3")
        let packageURL = directory.appendingPathComponent("source.andreyproject",isDirectory:true)
        let manifest = try archiveManifest()
        let recorder = ProjectArchiveRecorder()
        let model = AppModel(
            storeURL:databaseURL,
            projectArchiveFileClient:archiveClient(
                manifest:manifest,directory:directory,recorder:recorder
            )
        )
        let becameReady = await waitUntil {
            model.dataReady && model.recoveryActivity == .idle &&
                model.pendingFileOperations == 0
        }
        XCTAssertTrue(becameReady)
        model.inspectProjectArchive(at:packageURL)
        let showedPreview = await waitUntil { model.projectArchivePreview != nil }
        XCTAssertTrue(showedPreview)

        model.projectArchiveImportName = String(repeating:"Я",count:61)
        model.confirmProjectArchiveImport()
        let failed = await waitUntil {
            model.alert != nil && model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(failed)
        XCTAssertEqual(recorder.discarded,1)
        XCTAssertTrue(model.projectRecords.isEmpty)
        XCTAssertEqual(model.pendingFileOperations,0)
    }

    func testTeamArchiveUsesExplicitUUIDMappingAndNeverMatchesByName() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let packageURL = directory.appendingPathComponent("team.andreyproject",isDirectory:true)
        let manifest = try teamArchiveManifest()
        let recorder = ProjectArchiveRecorder()
        let model = AppModel(
            storeURL:directory.appendingPathComponent("planner.sqlite3"),
            projectArchiveFileClient:archiveClient(
                manifest:manifest,directory:directory,recorder:recorder
            )
        )
        let becameReady = await waitUntil {
            model.dataReady && model.projectArchiveActivity == .idle && model.pendingFileOperations == 0
        }
        XCTAssertTrue(becameReady)

        let localOwner = try await model.saveTeamMember(
            existing:nil,input:TeamMemberInput(displayName:"Локальный руководитель")
        )
        let sameNameButDifferentPerson = try await model.saveTeamMember(
            existing:nil,input:TeamMemberInput(displayName:"Разработчик из архива")
        )

        model.inspectProjectArchive(at:packageURL)
        let showedPreview = await waitUntil {
            model.projectArchivePreview?.teamMembers.count == 2 &&
                model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(showedPreview)
        XCTAssertNotNil(model.projectArchiveTeamWorkspaceID)
        XCTAssertEqual(model.projectArchiveTeamMemberChoice(for:1),.createNew)
        XCTAssertEqual(model.projectArchiveTeamMemberChoice(for:2),.createNew)

        model.setProjectArchiveTeamMemberChoice(.existing(localOwner.id),for:1)
        XCTAssertEqual(model.projectArchiveTeamMemberChoice(for:1),.existing(localOwner.id))
        XCTAssertEqual(
            model.projectArchiveTeamMemberChoice(for:2),.createNew,
            "An equal display name must not silently resolve to an existing UUID."
        )
        model.projectArchiveImportName = "Командный проект"
        model.confirmProjectArchiveImport()

        let imported = await waitUntil {
            model.projectArchiveReport?.projectName == "Командный проект" &&
                model.projectArchiveActivity == .idle
        }
        XCTAssertTrue(imported)
        let projectID = try XCTUnwrap(model.projectRecords.first(where:{ $0.name == "Командный проект" })?.id)
        let memberships = model.teamDirectory.memberships.filter {
            $0.projectID == projectID && !$0.metadata.isArchived
        }
        XCTAssertEqual(memberships.count,2)
        XCTAssertEqual(memberships.first(where:{ $0.memberID == localOwner.id })?.role,.owner)
        XCTAssertFalse(memberships.contains(where:{ $0.memberID == sameNameButDifferentPerson.id }))
        let importedDeveloperID = try XCTUnwrap(
            memberships.first(where:{ $0.memberID != localOwner.id })?.memberID
        )
        XCTAssertEqual(
            model.teamDirectory.members.first(where:{ $0.id == importedDeveloperID })?.displayName,
            "Разработчик из архива"
        )
        XCTAssertEqual(
            model.teamDirectory.members.filter { $0.displayName == "Разработчик из архива" }.count,2
        )
        XCTAssertNil(model.projectArchiveTeamWorkspaceID)
        XCTAssertTrue(model.projectArchiveTeamMemberChoices.isEmpty)
    }

    func testChangingArchiveWorkspaceAndDuplicateMemberChoiceStayUnambiguous() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let packageURL = directory.appendingPathComponent("team.andreyproject",isDirectory:true)
        let manifest = try teamArchiveManifest()
        let model = AppModel(
            storeURL:directory.appendingPathComponent("planner.sqlite3"),
            projectArchiveFileClient:archiveClient(
                manifest:manifest,directory:directory,recorder:ProjectArchiveRecorder()
            )
        )
        let becameReady = await waitUntil { model.dataReady && model.pendingFileOperations == 0 }
        XCTAssertTrue(becameReady)
        let member = try await model.saveTeamMember(
            existing:nil,input:TeamMemberInput(displayName:"Один UUID")
        )
        model.inspectProjectArchive(at:packageURL)
        let showedPreview = await waitUntil { model.projectArchivePreview?.teamMembers.count == 2 }
        XCTAssertTrue(showedPreview)

        model.setProjectArchiveTeamMemberChoice(.existing(member.id),for:1)
        model.setProjectArchiveTeamMemberChoice(.existing(member.id),for:2)
        XCTAssertEqual(model.projectArchiveTeamMemberChoice(for:1),.createNew)
        XCTAssertEqual(model.projectArchiveTeamMemberChoice(for:2),.existing(member.id))

        model.cancelProjectArchivePreview()
        XCTAssertNil(model.projectArchivePreview)
        XCTAssertNil(model.projectArchiveTeamWorkspaceID)
        XCTAssertTrue(model.projectArchiveTeamMemberChoices.isEmpty)
    }

    private func archiveManifest() throws -> PortableProjectArchiveManifest {
        let stamp = "2026-09-19T10:00:00Z"
        let record = PortableProjectRecord(
            project:PortableProject(
                input:ProjectInput(name:"Платформа"),created_at:stamp,updated_at:stamp
            ),
            tasks:[
                PortableProjectTask(
                    ref:1,input:TaskInput(title:"Собрать API",project:"Платформа"),
                    status:.todo,created_at:stamp,updated_at:stamp
                )
            ]
        )
        return try PortableProjectArchiveManifest(
            exported_at:stamp,record:record,material_payloads:[]
        ).validated()
    }

    private func teamArchiveManifest() throws -> PortableProjectArchiveManifest {
        let stamp = "2026-09-19T10:00:00Z"
        let record = PortableProjectRecord(
            project:PortableProject(
                input:ProjectInput(name:"Командный проект"),created_at:stamp,updated_at:stamp
            ),
            team:PortableProjectTeam(
                source_workspace_id:TeamEntityID(),
                members:[
                    PortableProjectTeamMember(
                        ref:1,source_member_id:TeamEntityID(),
                        display_name:"Руководитель из архива",accent:.blue,source_role:.owner
                    ),
                    PortableProjectTeamMember(
                        ref:2,source_member_id:TeamEntityID(),
                        display_name:"Разработчик из архива",accent:.teal,source_role:.member
                    )
                ],
                assignments:[
                    PortableProjectTeamAssignment(
                        target_kind:.project,member_ref:1,responsibility:.projectOwner
                    )
                ]
            )
        )
        return try PortableProjectArchiveManifest(
            exported_at:stamp,record:record,material_payloads:[]
        ).validated()
    }

    private func archiveClient(
        manifest:PortableProjectArchiveManifest,directory:URL,
        recorder:ProjectArchiveRecorder
    ) -> PortableProjectArchiveFileClient {
        PortableProjectArchiveFileClient(
            export:{ _,_,_,_ in manifest },
            inspect:{ url in
                recorder.inspect(url)
                return PortableProjectArchivePreview(packageURL:url,manifest:manifest)
            },
            prepareImport:{ _,managedRoot,_ in
                try FileManager.default.createDirectory(
                    at:managedRoot,withIntermediateDirectories:true
                )
                let preparedDirectory = managedRoot.appendingPathComponent(
                    "prepared-\(UUID().uuidString)",isDirectory:true
                )
                try FileManager.default.createDirectory(
                    at:preparedDirectory,withIntermediateDirectories:false
                )
                return PreparedPortableProjectImport(
                    manifest:manifest,managedDirectory:preparedDirectory,materialInputs:[:]
                )
            },
            discardImport:{ recorder.discard($0) }
        )
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "project-archive-app-model-\(UUID().uuidString)",isDirectory:true
        )
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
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
