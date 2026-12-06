import Foundation
import XCTest
import CSQLite
@testable import PlannerApp
@testable import PlannerCore

private final class AuthorizationSQLiteWriteBlocker:@unchecked Sendable {
    private let lock = NSLock()
    private var handle:OpaquePointer?

    init(url:URL) throws {
        var opened:OpaquePointer?
        guard sqlite3_open_v2(
            url.path,&opened,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil
        ) == SQLITE_OK,let opened else {
            if let opened { sqlite3_close(opened) }
            throw PlannerError.storage("Не удалось открыть тестовую SQLite-базу.")
        }
        sqlite3_busy_timeout(opened,5_000)
        guard sqlite3_exec(opened,"BEGIN IMMEDIATE",nil,nil,nil) == SQLITE_OK else {
            let message = String(cString:sqlite3_errmsg(opened))
            sqlite3_close(opened)
            throw PlannerError.storage(message)
        }
        handle = opened
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        guard let handle else { return }
        _ = sqlite3_exec(handle,"COMMIT",nil,nil,nil)
        sqlite3_close(handle)
        self.handle = nil
    }

    deinit { release() }
}

private struct AuthorizationAppFixture {
    let project:PlannerProject
    let owner:TeamMember
    let viewer:TeamMember
}

final class ProjectAuthorizationAppModelTests:XCTestCase {
    private var directory:URL!
    private var databaseURL:URL!
    private var defaults:UserDefaults!
    private var defaultsSuite:String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "andreyplanner-authorization-app-\(UUID().uuidString)",isDirectory:true
        )
        try FileManager.default.createDirectory(
            at:directory,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700]
        )
        databaseURL = directory.appendingPathComponent("planner.sqlite3")
        defaultsSuite = "ProjectAuthorizationAppModelTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName:defaultsSuite))
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName:defaultsSuite)
        defaults = nil
        if let directory { try? FileManager.default.removeItem(at:directory) }
    }

    private var client:AppModelClient {
        AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in ModelReply(reply:"Тестовый ответ",tasks:[]) }
        )
    }

    private func factory() -> AppStoreFactory {
        { try PlannerStore(url:$0,backupBeforeNative:false) }
    }

    private func seed(at url:URL) throws -> AuthorizationAppFixture {
        let store = try PlannerStore(url:url,backupBeforeNative:false)
        let project = try store.createProject(
            input:ProjectInput(name:"Authorization app",goal:"Original")
        ).project
        let owner = try store.createTeamMember(input:TeamMemberInput(displayName:"Owner"))
        let viewer = try store.createTeamMember(input:TeamMemberInput(displayName:"Viewer"))
        _ = try store.addProjectMember(projectID:project.id,memberID:owner.id,role:.owner)
        _ = try store.addProjectMember(projectID:project.id,memberID:viewer.id,role:.viewer)
        return AuthorizationAppFixture(project:project,owner:owner,viewer:viewer)
    }

    @MainActor private func waitUntil(
        timeout:TimeInterval = 5,_ condition:@escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        return condition()
    }

    @MainActor func testReadOnlyDecisionAndPrincipalSelectionAreScopedByDatabaseIdentity() async throws {
        let fixture = try seed(at:databaseURL)
        var model:AppModel? = AppModel(
            storeURL:databaseURL,client:client,storeFactory:factory(),
            authorizationDefaults:defaults
        )
        let didOpen = await waitUntil {
            model?.dataReady == true && model?.canSwitchAuthorizationPrincipal == true
        }
        XCTAssertTrue(didOpen)
        try await model?.setCurrentAuthorizationPrincipal(.member(fixture.viewer.id))
        XCTAssertEqual(model?.currentAuthorizationPrincipal,.member(fixture.viewer.id))
        let decision = try XCTUnwrap(model).authorizationDecision(
            for:.editProjectSettings,projectID:fixture.project.id
        )
        XCTAssertFalse(decision.isAllowed)
        XCTAssertEqual(decision.role,.viewer)
        XCTAssertEqual(decision.reasonCode,.insufficientRole)
        XCTAssertTrue(try XCTUnwrap(model).isAuthorizationReadOnly(projectID:fixture.project.id))
        XCTAssertNotNil(try XCTUnwrap(model).authorizationReason(
            for:.editProjectSettings,projectID:fixture.project.id
        ))

        let before = try PlannerStore(url:databaseURL,backupBeforeNative:false)
            .auditEvents(projectID:fixture.project.id,limit:1_000)
        var deniedInput = fixture.project.input
        deniedInput.goal = "Viewer write"
        do {
            _ = try await model?.saveProject(project:fixture.project,input:deniedInput)
            XCTFail("Viewer write must be rejected by AppModel and Core.")
        } catch let PlannerError.authorizationDenied(rejected) {
            XCTAssertEqual(rejected.action,.editProjectSettings)
        }
        XCTAssertEqual(
            try PlannerStore(url:databaseURL,backupBeforeNative:false)
                .auditEvents(projectID:fixture.project.id,limit:1_000),
            before
        )

        model = nil
        let reopened = AppModel(
            storeURL:databaseURL,client:client,storeFactory:factory(),
            authorizationDefaults:defaults
        )
        let didReopen = await waitUntil { reopened.dataReady }
        XCTAssertTrue(didReopen)
        XCTAssertEqual(reopened.currentAuthorizationPrincipal,.member(fixture.viewer.id))

        let otherURL = directory.appendingPathComponent("other.sqlite3")
        _ = try PlannerStore(url:otherURL,backupBeforeNative:false)
        let other = AppModel(
            storeURL:otherURL,client:client,storeFactory:factory(),
            authorizationDefaults:defaults
        )
        let didOpenOther = await waitUntil { other.dataReady }
        XCTAssertTrue(didOpenOther)
        XCTAssertEqual(other.currentAuthorizationPrincipal,.localAdministrator)
    }

    @MainActor func testQueuedMutationKeepsCapturedActorAndBlocksPrincipalSwitch() async throws {
        let fixture = try seed(at:databaseURL)
        let model = AppModel(
            storeURL:databaseURL,client:client,storeFactory:factory(),
            authorizationDefaults:defaults
        )
        let didOpen = await waitUntil {
            model.dataReady && model.canSwitchAuthorizationPrincipal
        }
        XCTAssertTrue(didOpen)
        try await model.setCurrentAuthorizationPrincipal(.member(fixture.owner.id))
        let current = try XCTUnwrap(model.projectRecord(named:fixture.project.name))
        var input = current.input
        input.goal = "Queued owner update"

        let blocker = try AuthorizationSQLiteWriteBlocker(url:databaseURL)
        let save = Task { @MainActor in
            try await model.saveProject(project:current,input:input)
        }
        let didQueue = await waitUntil {
            model.isSavingProject && model.pendingStoreMutations > 0
        }
        XCTAssertTrue(didQueue)
        do {
            try await model.setCurrentAuthorizationPrincipal(.member(fixture.viewer.id))
            XCTFail("Principal switch must not race a queued write.")
        } catch let PlannerError.invalid(message) {
            XCTAssertTrue(message.contains("текущего сохранения"))
        }
        XCTAssertEqual(model.currentAuthorizationPrincipal,.member(fixture.owner.id))
        blocker.release()
        _ = try await save.value
        let didFinish = await waitUntil {
            !model.isSavingProject && model.pendingStoreMutations == 0
        }
        XCTAssertTrue(didFinish)

        let inspector = try PlannerStore(url:databaseURL,backupBeforeNative:false)
        let latest = try XCTUnwrap(inspector.auditEvents(
            projectID:fixture.project.id,limit:1_000
        ).first)
        XCTAssertEqual(latest.actorKind,.member)
        XCTAssertEqual(latest.actorMemberID,fixture.owner.id)
        XCTAssertEqual(latest.action,.editProjectSettings)
        XCTAssertEqual(try inspector.project(named:fixture.project.name)?.goal,input.goal)
    }
}
