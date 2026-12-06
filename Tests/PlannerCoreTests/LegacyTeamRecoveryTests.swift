import XCTest
import Foundation
import CSQLite
@testable import PlannerCore

final class LegacyTeamRecoveryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "legacy-team-recovery-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func databaseURL(_ name: String) -> URL {
        directory.appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("planner.sqlite3")
    }

    private func executeSQL(at url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 5_000)
        let rewindsBeforeAuditSchema = sql.range(
            of: #"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11|12)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let rewindsBeforeActivitySchema = sql.range(
            of: #"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11|12|13)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let rewindsBeforeDiscussionSchema = sql.range(
            of: #"PRAGMA\s+user_version\s*=\s*(?:0|[1-9]|10|11|12|13|14)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        var preparedSQL = rewindsBeforeDiscussionSchema ? """
        DROP TABLE IF EXISTS project_discussion_states;
        DROP TABLE IF EXISTS project_comments;
        DROP TABLE IF EXISTS task_sprint_assignments;
        DROP TABLE IF EXISTS project_sprints;

        """ : ""
        if rewindsBeforeActivitySchema {
            preparedSQL += "DROP TABLE IF EXISTS activity_log;\n"
        }
        if rewindsBeforeAuditSchema {
            preparedSQL += "DROP TABLE IF EXISTS project_audit_events;\n"
        }
        preparedSQL += sql
        guard sqlite3_exec(handle, preparedSQL, nil, nil, nil) == SQLITE_OK else {
            throw PlannerError.storage(String(cString: sqlite3_errmsg(handle)))
        }
    }

    private func integer(at url: URL, _ sql: String) throws -> Int64 {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            throw PlannerError.storage("Не удалось прочитать тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw PlannerError.storage(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw PlannerError.storage("Тестовый SQL не вернул строку.")
        }
        return sqlite3_column_int64(statement, 0)
    }

    @discardableResult
    private func addLegacyResponsibilities(
        to store: PlannerStore, includeStandaloneTypedMember: Bool = false
    ) throws -> (projectID: Int64, stageID: Int64, taskID: Int64, noteID: Int64) {
        let project = try store.createProject(input: ProjectInput(
            name: "Legacy-команда", goal: "Проверить безопасную миграцию",
            owner: "Мария Иванова"
        )).project
        let stage = try store.createProjectStage(
            input: ProjectStageInput(name: "Разработка", owner: "мария иванова"),
            to: project.id
        )
        let taskID = try store.addTask(TaskInput(
            title: "Собрать API", project: project.name, result: "Контракт готов"
        ))
        _ = try store.updateTaskPlanning(
            taskID: taskID, stageID: stage.id, startDate: "", dueDate: "",
            manualBlockReason: "", predecessorIDs: [],
            details: TaskPlanningDetailsInput(assignee: "МАРИЯ ИВАНОВА")
        )
        let note = try store.addProjectNote(
            input: ProjectNoteInput(
                title: "Синхронизация", body: "Зафиксировать решения", kind: .meeting,
                owner: "Ирина Петрова",
                participants: ["Мария Иванова", "ИРИНА ПЕТРОВА", "..."]
            ),
            to: project.id
        )
        if includeStandaloneTypedMember {
            _ = try store.createTeamMember(
                input: TeamMemberInput(displayName: "Явный участник", accent: .teal)
            )
        }
        return (project.id, stage.id, taskID, note.id)
    }

    private func teamIdentitySignature(_ value: TeamDirectory) -> [String] {
        let workspaces = value.workspaces.map {
            "workspace|\($0.id.storageValue)|\($0.name)|\($0.metadata.isArchived)"
        }
        let members = value.members.map {
            "member|\($0.id.storageValue)|\($0.workspaceID.storageValue)|" +
                "\($0.displayName)|\($0.metadata.isArchived)"
        }
        let scopes = value.projectScopes.map {
            "scope|\($0.projectID)|\($0.workspaceID.storageValue)|\($0.metadata.isArchived)"
        }
        let memberships = value.memberships.map {
            "membership|\($0.id.storageValue)|\($0.projectID)|" +
                "\($0.memberID.storageValue)|\($0.role.rawValue)|\($0.metadata.isArchived)"
        }
        let assignments = value.assignments.map {
            "assignment|\($0.id.storageValue)|\($0.projectID)|\($0.targetKind.rawValue)|" +
                "\($0.targetID)|\($0.memberID.storageValue)|\($0.responsibility.rawValue)|" +
                "\($0.metadata.isArchived)"
        }
        return (workspaces + members + scopes + memberships + assignments).sorted()
    }

    private func assertLegacyFallbacks(
        in store: PlannerStore,
        refs: (projectID: Int64, stageID: Int64, taskID: Int64, noteID: Int64),
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try store.projectPlanning(projectID: refs.projectID).project.owner,
            "Мария Иванова", file: file, line: line
        )
        XCTAssertEqual(
            try store.projectStages(projectID: refs.projectID)
                .first(where: { $0.id == refs.stageID })?.owner,
            "мария иванова", file: file, line: line
        )
        XCTAssertEqual(
            try store.taskPlanning(taskID: refs.taskID).assignee,
            "МАРИЯ ИВАНОВА", file: file, line: line
        )
        let note = try XCTUnwrap(
            store.projectNotes(projectID: refs.projectID).first { $0.id == refs.noteID },
            file: file, line: line
        )
        XCTAssertEqual(note.owner, "Ирина Петрова", file: file, line: line)
        XCTAssertEqual(
            note.participants, ["Мария Иванова", "ИРИНА ПЕТРОВА", "..."],
            file: file, line: line
        )
    }

    private func assertMigratedLegacyTeam(
        in store: PlannerStore,
        refs: (projectID: Int64, stageID: Int64, taskID: Int64, noteID: Int64),
        additionalMemberNames: Set<String> = [],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let snapshot = try store.teamDirectory()
        XCTAssertEqual(
            Set(snapshot.members.map(\.displayName)),
            Set(["Мария Иванова", "Ирина Петрова"]).union(additionalMemberNames),
            file: file, line: line
        )
        XCTAssertFalse(snapshot.members.contains { $0.displayName == "..." }, file: file, line: line)
        let maria = try XCTUnwrap(
            snapshot.members.first { $0.displayName == "Мария Иванова" },
            file: file, line: line
        )
        let irina = try XCTUnwrap(
            snapshot.members.first { $0.displayName == "Ирина Петрова" },
            file: file, line: line
        )
        let projectAssignments = snapshot.assignments.filter {
            $0.projectID == refs.projectID && $0.isActive
        }
        XCTAssertEqual(projectAssignments.count, 6, file: file, line: line)
        XCTAssertTrue(projectAssignments.contains {
            $0.targetKind == .project && $0.targetID == refs.projectID &&
                $0.responsibility == .projectOwner && $0.memberID == maria.id
        }, file: file, line: line)
        XCTAssertTrue(projectAssignments.contains {
            $0.targetKind == .stage && $0.targetID == refs.stageID &&
                $0.responsibility == .stageOwner && $0.memberID == maria.id
        }, file: file, line: line)
        XCTAssertTrue(projectAssignments.contains {
            $0.targetKind == .task && $0.targetID == refs.taskID &&
                $0.responsibility == .primaryAssignee && $0.memberID == maria.id
        }, file: file, line: line)
        XCTAssertTrue(projectAssignments.contains {
            $0.targetKind == .note && $0.targetID == refs.noteID &&
                $0.responsibility == .noteOwner && $0.memberID == irina.id
        }, file: file, line: line)
        XCTAssertEqual(
            Set(projectAssignments.filter {
                $0.targetKind == .note && $0.targetID == refs.noteID &&
                    $0.responsibility == .meetingParticipant
            }.map(\.memberID)),
            Set([maria.id, irina.id]), file: file, line: line
        )
        try assertLegacyFallbacks(in: store, refs: refs, file: file, line: line)
    }

    private func legacyPortableRecord(explicitEmptyTeam: Bool) -> PortableProjectRecord {
        let stamp = "2026-09-27T08:00:00Z"
        return PortableProjectRecord(
            project: PortableProject(
                input: ProjectInput(name: "Переносимый legacy", owner: "Мария Иванова"),
                created_at: stamp, updated_at: stamp
            ),
            stages: [
                PortableProjectStage(
                    ref: 1,
                    input: ProjectStageInput(name: "Разработка", owner: "мария иванова"),
                    position: 0, created_at: stamp, updated_at: stamp
                )
            ],
            tasks: [
                PortableProjectTask(
                    ref: 1,
                    input: TaskInput(title: "Собрать API", project: "Переносимый legacy"),
                    status: .todo,
                    planning: PortableTaskPlanning(
                        stage_ref: 1,
                        details: TaskPlanningDetailsInput(assignee: "МАРИЯ ИВАНОВА"),
                        created_at: stamp, updated_at: stamp
                    ),
                    created_at: stamp, updated_at: stamp
                )
            ],
            notes: [
                PortableProjectNote(
                    ref: 1, stage_ref: 1,
                    input: ProjectNoteInput(
                        title: "Синхронизация", body: "Зафиксировать решения", kind: .meeting,
                        owner: "Ирина Петрова",
                        participants: ["Мария Иванова", "ИРИНА ПЕТРОВА", "..."]
                    ),
                    position: 0, created_at: stamp, updated_at: stamp
                )
            ],
            team: explicitEmptyTeam ? PortableProjectTeam() : nil
        )
    }

    func testJSONV10V11BackfillIsDeterministicAndV12EmptyGraphIsAuthoritative() throws {
        let sourceURL = databaseURL("json-source")
        let source = try PlannerStore(url: sourceURL, backupBeforeNative: false)
        let refs = try addLegacyResponsibilities(to: source, includeStandaloneTypedMember: true)
        let currentData = try source.exportJSON()
        let currentRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: currentData) as? [String: Any]
        )
        XCTAssertEqual(currentRoot["schema_version"] as? Int, 16)
        let sourceDatabaseID = try XCTUnwrap(currentRoot["database_id"] as? String)
        XCTAssertEqual(sourceDatabaseID.count, 32)
        XCTAssertTrue(sourceDatabaseID.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        var invalidIdentityRoot = currentRoot
        invalidIdentityRoot["database_id"] = "not-a-database-id"
        XCTAssertThrowsError(try PlannerStore.inspectJSONImport(
            JSONSerialization.data(withJSONObject: invalidIdentityRoot, options: [.sortedKeys])
        ))

        for legacyVersion in [10, 11] {
            var root = currentRoot
            root["schema_version"] = legacyVersion
            root.removeValue(forKey: "activity_log")
            root.removeValue(forKey: "project_comments")
            root.removeValue(forKey: "project_discussion_states")
            root.removeValue(forKey: "project_sprints")
            root.removeValue(forKey: "task_sprint_assignments")
            if legacyVersion == 10 {
                for key in [
                    "team_workspaces", "team_members", "project_team_scopes",
                    "project_memberships", "project_team_assignments"
                ] {
                    root.removeValue(forKey: key)
                }
                // Old v10 exports did not carry database_id. Their canonical
                // fallback must still ignore exported_at.
                root.removeValue(forKey: "database_id")
            }
            var replayRoot = root
            replayRoot["exported_at"] = "2026-09-27T09:45:00Z"
            let payloads = try [root, replayRoot].map {
                try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
            }
            let preview = try PlannerStore.inspectJSONImport(payloads[0])
            XCTAssertEqual(preview.formatVersion, legacyVersion)
            XCTAssertTrue(preview.warnings.contains {
                legacyVersion == 10
                    ? $0.contains("Командные связи отсутствуют")
                    : $0.contains("UUID-связи")
            })

            var signatures: [[String]] = []
            for replay in 1...2 {
                let destinationURL = databaseURL("json-v\(legacyVersion)-\(replay)")
                var destination: PlannerStore? = try PlannerStore(
                    url: destinationURL, backupBeforeNative: false
                )
                _ = try destination!.replaceAllData(withJSON: payloads[replay - 1])
                try assertMigratedLegacyTeam(
                    in: destination!, refs: refs,
                    additionalMemberNames: legacyVersion == 11 ? ["Явный участник"] : []
                )
                signatures.append(teamIdentitySignature(try destination!.teamDirectory()))
                destination = nil

                let reopened = try PlannerStore(
                    url: destinationURL, backupBeforeNative: false
                )
                XCTAssertNil(
                    reopened.initialBackupURL,
                    "JSON import must persist the v12 backfill completion marker."
                )
                XCTAssertEqual(
                    teamIdentitySignature(try reopened.teamDirectory()), signatures.last
                )
            }
            XCTAssertEqual(signatures[0], signatures[1])
        }

        var v12Root = currentRoot
        v12Root["schema_version"] = 12
        v12Root.removeValue(forKey: "activity_log")
        v12Root.removeValue(forKey: "project_comments")
        v12Root.removeValue(forKey: "project_discussion_states")
        v12Root.removeValue(forKey: "project_sprints")
        v12Root.removeValue(forKey: "task_sprint_assignments")
        let v12Data = try JSONSerialization.data(withJSONObject: v12Root, options: [.sortedKeys])
        let v12URL = databaseURL("json-v12")
        var v12: PlannerStore? = try PlannerStore(url: v12URL, backupBeforeNative: false)
        let preview = try PlannerStore.inspectJSONImport(v12Data)
        XCTAssertEqual(preview.formatVersion, 12)
        XCTAssertFalse(preview.warnings.contains { $0.contains("legacy") })
        _ = try v12!.replaceAllData(withJSON: v12Data)
        let explicit = try v12!.teamDirectory()
        XCTAssertEqual(explicit.members.map(\.displayName), ["Явный участник"])
        XCTAssertTrue(explicit.memberships.isEmpty)
        XCTAssertTrue(explicit.assignments.isEmpty)
        try assertLegacyFallbacks(in: v12!, refs: refs)
        v12 = nil

        let reopenedV12 = try PlannerStore(url: v12URL, backupBeforeNative: false)
        XCTAssertNil(reopenedV12.initialBackupURL)
        XCTAssertEqual(
            teamIdentitySignature(try reopenedV12.teamDirectory()),
            teamIdentitySignature(explicit)
        )
    }

    func testPortableV1BackfillsLegacyResponsibilitiesAndExplicitEmptyV2DoesNot() throws {
        let legacyRecord = legacyPortableRecord(explicitEmptyTeam: false)
        var legacyManifest = PortableProjectArchiveManifest(
            archive_id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
            exported_at: "2026-09-27T08:30:00Z",
            record: legacyRecord, material_payloads: []
        )
        legacyManifest.format_version = 1
        legacyManifest.record.team = nil
        legacyManifest.record.activity = nil
        legacyManifest.record.comments = nil
        legacyManifest.record.sprints = nil
        legacyManifest.record.sprint_assignments = nil
        let legacyData = try JSONEncoder().encode(try legacyManifest.validated())
        let decodedLegacy = try JSONDecoder().decode(
            PortableProjectArchiveManifest.self, from: legacyData
        ).validated()
        XCTAssertNil(decodedLegacy.record.team)

        let v1Store = try PlannerStore(url: databaseURL("portable-v1"), backupBeforeNative: false)
        let v1 = try v1Store.importPortableProject(decodedLegacy.record, materialInputs: [:])
        let v1Refs = (
            projectID: v1.planning.project.id,
            stageID: try XCTUnwrap(v1.planning.stages.first?.id),
            taskID: try XCTUnwrap(v1.planning.tasks.first?.id),
            noteID: try XCTUnwrap(v1.planning.notes.first?.id)
        )
        try assertMigratedLegacyTeam(in: v1Store, refs: v1Refs)
        let upgraded = try v1Store.portableProjectRecord(projectID: v1Refs.projectID)
        XCTAssertNotNil(upgraded.team)
        XCTAssertEqual(upgraded.team?.members.count, 2)
        XCTAssertEqual(upgraded.team?.assignments.count, 6)

        let explicitRecord = legacyPortableRecord(explicitEmptyTeam: true)
        var v2Manifest = PortableProjectArchiveManifest(
            archive_id: UUID(uuidString: "20000000-0000-0000-0000-000000000002")!,
            exported_at: "2026-09-27T08:30:00Z",
            record: explicitRecord, material_payloads: []
        )
        v2Manifest.format_version = 2
        v2Manifest.record.activity = nil
        v2Manifest.record.comments = nil
        v2Manifest.record.sprints = nil
        v2Manifest.record.sprint_assignments = nil
        v2Manifest = try v2Manifest.validated()
        let v2Data = try JSONEncoder().encode(v2Manifest)
        let decodedV2 = try JSONDecoder().decode(
            PortableProjectArchiveManifest.self, from: v2Data
        ).validated()
        XCTAssertEqual(decodedV2.format_version, 2)
        XCTAssertNotNil(decodedV2.record.team)
        XCTAssertEqual(decodedV2.record.team?.members, [])
        XCTAssertEqual(decodedV2.record.team?.assignments, [])

        let v2Store = try PlannerStore(url: databaseURL("portable-v2"), backupBeforeNative: false)
        let v2 = try v2Store.importPortableProject(decodedV2.record, materialInputs: [:])
        let v2Directory = try v2Store.teamDirectory()
        XCTAssertTrue(v2Directory.members.isEmpty)
        XCTAssertTrue(v2Directory.memberships.isEmpty)
        XCTAssertTrue(v2Directory.assignments.isEmpty)
        let v2Refs = (
            projectID: v2.planning.project.id,
            stageID: try XCTUnwrap(v2.planning.stages.first?.id),
            taskID: try XCTUnwrap(v2.planning.tasks.first?.id),
            noteID: try XCTUnwrap(v2.planning.notes.first?.id)
        )
        try assertLegacyFallbacks(in: v2Store, refs: v2Refs)
        let reexported = try v2Store.portableProjectRecord(projectID: v2Refs.projectID)
        XCTAssertNotNil(reexported.team)
        XCTAssertEqual(reexported.team?.members, [])
        XCTAssertEqual(reexported.team?.assignments, [])
    }

    func testV11SQLiteReplayAndRestoreRecreateStableTeamUUIDs() throws {
        let url = databaseURL("sqlite-v11")
        var source: PlannerStore? = try PlannerStore(url: url, backupBeforeNative: false)
        let refs = try addLegacyResponsibilities(to: source!)
        source = nil
        try executeSQL(at: url, """
        DROP TABLE project_team_assignments;
        DROP TABLE project_memberships;
        DROP TABLE project_team_scopes;
        DROP TABLE team_members;
        DROP TABLE team_workspaces;
        DELETE FROM app_metadata WHERE key='team_legacy_backfill_v12';
        PRAGMA user_version=11;
        """)

        var migrated: PlannerStore? = try PlannerStore(url: url, backupBeforeNative: false)
        let untouchedV11 = try XCTUnwrap(migrated!.initialBackupURL)
        XCTAssertEqual(try integer(at: untouchedV11, "PRAGMA user_version"), 11)
        try assertMigratedLegacyTeam(in: migrated!, refs: refs)
        let firstSignature = teamIdentitySignature(try migrated!.teamDirectory())

        let replayURL = databaseURL("sqlite-v11-replay")
        try FileManager.default.createDirectory(
            at: replayURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.copyItem(at: untouchedV11, to: replayURL)
        let replay = try PlannerStore(url: replayURL, backupBeforeNative: false)
        try assertMigratedLegacyTeam(in: replay, refs: refs)
        XCTAssertEqual(teamIdentitySignature(try replay.teamDirectory()), firstSignature)

        _ = try migrated!.restoreSQLite(
            from: untouchedV11,
            emergencyDirectory: directory.appendingPathComponent("v11-restore", isDirectory: true)
        )
        try assertMigratedLegacyTeam(in: migrated!, refs: refs)
        XCTAssertEqual(teamIdentitySignature(try migrated!.teamDirectory()), firstSignature)
        XCTAssertEqual(try integer(at: untouchedV11, "PRAGMA user_version"), 11)
        migrated = nil

        let reopened = try PlannerStore(url: url, backupBeforeNative: false)
        XCTAssertNil(reopened.initialBackupURL)
        XCTAssertEqual(teamIdentitySignature(try reopened.teamDirectory()), firstSignature)
    }

    func testCurrentV14WithoutTeamCompletionMarkerBacksUpBackfillsAndIsIdempotent() throws {
        let url = databaseURL("sqlite-v14-missing-team-marker")
        var source: PlannerStore? = try PlannerStore(url: url, backupBeforeNative: false)
        let refs = try addLegacyResponsibilities(to: source!)
        source = nil
        XCTAssertEqual(try integer(
            at: url,
            "SELECT count(*) FROM app_metadata WHERE key='team_legacy_backfill_v12'"
        ), 1)
        try executeSQL(
            at: url,
            "DELETE FROM app_metadata WHERE key='team_legacy_backfill_v12'"
        )

        var repaired: PlannerStore? = try PlannerStore(url: url, backupBeforeNative: false)
        let backup = try XCTUnwrap(repaired!.initialBackupURL)
        XCTAssertEqual(try integer(at: backup, "PRAGMA user_version"), 16)
        XCTAssertEqual(try integer(at: backup, "SELECT count(*) FROM team_members"), 0)
        XCTAssertEqual(try integer(
            at: backup,
            "SELECT count(*) FROM app_metadata WHERE key='team_legacy_backfill_v12'"
        ), 0)
        try assertMigratedLegacyTeam(in: repaired!, refs: refs)
        let repairedSignature = teamIdentitySignature(try repaired!.teamDirectory())
        XCTAssertEqual(try integer(
            at: url,
            "SELECT count(*) FROM app_metadata WHERE key='team_legacy_backfill_v12'"
        ), 1)

        _ = try repaired!.restoreSQLite(
            from: backup,
            emergencyDirectory: directory.appendingPathComponent("v12-restore", isDirectory: true)
        )
        try assertMigratedLegacyTeam(in: repaired!, refs: refs)
        XCTAssertEqual(teamIdentitySignature(try repaired!.teamDirectory()), repairedSignature)
        XCTAssertEqual(try integer(at: backup, "SELECT count(*) FROM team_members"), 0)
        repaired = nil

        let reopened = try PlannerStore(url: url, backupBeforeNative: false)
        XCTAssertNil(reopened.initialBackupURL)
        XCTAssertEqual(teamIdentitySignature(try reopened.teamDirectory()), repairedSignature)
    }

    func testSQLiteAndJSONPostReplaceFailureRollBackTeamGraphAndFallbacks() throws {
        let liveURL = databaseURL("team-rollback-live")
        var liveBootstrap: PlannerStore? = try PlannerStore(
            url: liveURL, backupBeforeNative: false
        )
        let liveRefs = try addLegacyResponsibilities(to: liveBootstrap!)
        liveBootstrap = nil
        try executeSQL(
            at: liveURL,
            "DELETE FROM app_metadata WHERE key='team_legacy_backfill_v12'"
        )
        let live = try PlannerStore(url: liveURL, backupBeforeNative: false)
        try assertMigratedLegacyTeam(in: live, refs: liveRefs)
        let originalDirectory = try live.teamDirectory()

        let candidateURL = databaseURL("team-rollback-candidate")
        var candidateBootstrap: PlannerStore? = try PlannerStore(
            url: candidateURL, backupBeforeNative: false
        )
        _ = try addLegacyResponsibilities(to: candidateBootstrap!)
        candidateBootstrap = nil
        try executeSQL(
            at: candidateURL,
            "DELETE FROM app_metadata WHERE key='team_legacy_backfill_v12'"
        )
        let candidate = try PlannerStore(url: candidateURL, backupBeforeNative: false)
        let snapshot = candidateURL.deletingLastPathComponent()
            .appendingPathComponent("candidate-backup.sqlite3")
        try candidate.backup(to: snapshot)
        let candidateJSON = try candidate.exportJSON()
        XCTAssertNotEqual(
            teamIdentitySignature(try candidate.teamDirectory()),
            teamIdentitySignature(originalDirectory)
        )

        live.recoveryCheckpointForTesting = { checkpoint in
            if checkpoint == "restore.afterReplace" {
                throw PlannerError.storage("forced team restore rollback")
            }
        }
        XCTAssertThrowsError(try live.restoreSQLite(
            from: snapshot,
            emergencyDirectory: directory.appendingPathComponent(
                "sqlite-team-rollback", isDirectory: true
            )
        ))
        live.recoveryCheckpointForTesting = nil
        XCTAssertEqual(try live.teamDirectory(), originalDirectory)
        try assertLegacyFallbacks(in: live, refs: liveRefs)

        live.recoveryCheckpointForTesting = { checkpoint in
            if checkpoint == "restore.afterReplace" {
                throw PlannerError.storage("forced team JSON rollback")
            }
        }
        XCTAssertThrowsError(try live.replaceAllData(
            withJSON: candidateJSON,
            emergencyDirectory: directory.appendingPathComponent(
                "json-team-rollback", isDirectory: true
            )
        ))
        live.recoveryCheckpointForTesting = nil
        XCTAssertEqual(try live.teamDirectory(), originalDirectory)
        try assertLegacyFallbacks(in: live, refs: liveRefs)
    }
}
