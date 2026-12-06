import Foundation
import XCTest
@testable import PlannerCore

final class ActivityLogPlanScopeTests:XCTestCase {
    private func planEvents(
        _ store:PlannerStore,projectID:Int64? = nil,action:ActivityLogAction? = nil
    ) throws -> [ActivityLogEntry] {
        try store.activityLog(
            projectID:projectID,
            filter:ActivityLogFilter(
                actions:action.map { Set([$0]) } ?? [],entityKinds:[.dayPlan]
            ),limit:200
        ).entries
    }

    func testMemberCannotOverwriteAnotherProjectsPlanForTheSameDay() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let ownProject = try context.project("Member project")
        let foreignProject = try context.project("Foreign project")
        _ = try context.task(in:ownProject,title:"Member task")
        _ = try context.task(in:foreignProject,title:"Foreign task")
        let member = try store.createTeamMember(
            input:TeamMemberInput(displayName:"Project member")
        )
        _ = try store.addProjectMember(
            projectID:ownProject.id,memberID:member.id,role:.member
        )
        let day = "2026-11-01"
        let foreignSettings = PlanSettings(
            day:day,start:"09:00",end:"11:00",project:foreignProject.name
        )
        let original = try store.savePlan(foreignSettings)
        let eventCount = try planEvents(
            store,projectID:foreignProject.id,action:.planSaved
        ).count

        store.setAuthorizationPrincipal(.member(member.id))
        XCTAssertThrowsError(try store.savePlan(PlanSettings(
            day:day,start:"09:00",end:"11:00",project:ownProject.name
        ))) { error in
            guard case PlannerError.authorizationDenied(let decision) = error else {
                return XCTFail("Ожидался запрет перезаписи чужого плана, получено: \(error)")
            }
            XCTAssertEqual(decision.action,.editTaskPlanning)
            XCTAssertEqual(decision.projectID,foreignProject.id)
        }
        XCTAssertThrowsError(try store.deletePlan(day:day)) { error in
            guard case PlannerError.authorizationDenied(let decision) = error else {
                return XCTFail("Ожидался запрет удаления чужого плана, получено: \(error)")
            }
            XCTAssertEqual(decision.action,.editTaskPlanning)
            XCTAssertEqual(decision.projectID,foreignProject.id)
        }

        store.setAuthorizationPrincipal(.localAdministrator)
        XCTAssertEqual(try store.plan(day:day),original)
        XCTAssertEqual(
            try planEvents(store,projectID:foreignProject.id,action:.planSaved).count,
            eventCount,
            "Отклонённая транзакция не должна оставлять событие активности."
        )
    }

    func testIdenticalSaveIsNoOpAndCrossProjectReplacementAuditsBothScopes() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let firstProject = try context.project("First scope")
        let secondProject = try context.project("Second scope")
        _ = try context.task(in:firstProject,title:"First task")
        _ = try context.task(in:secondProject,title:"Second task")
        let day = "2026-11-02"
        let firstSettings = PlanSettings(
            day:day,start:"09:00",end:"11:00",project:firstProject.name
        )

        let first = try store.savePlan(firstSettings)
        let firstEventCount = try planEvents(
            store,projectID:firstProject.id,action:.planSaved
        ).count
        let repeated = try store.savePlan(firstSettings)
        XCTAssertEqual(repeated,first,"No-op должен вернуть сохранённую версию с прежним saved_at.")
        XCTAssertEqual(
            try planEvents(store,projectID:firstProject.id,action:.planSaved).count,
            firstEventCount
        )

        _ = try store.savePlan(PlanSettings(
            day:day,start:"09:00",end:"11:00",project:secondProject.name
        ))
        let sourceReplacement = try XCTUnwrap(try planEvents(
            store,projectID:firstProject.id,action:.planSaved
        ).first(where:{ $0.entityID == day && $0.correlationID != nil }))
        let destinationReplacement = try XCTUnwrap(try planEvents(
            store,projectID:secondProject.id,action:.planSaved
        ).first(where:{ $0.entityID == day }))
        XCTAssertEqual(sourceReplacement.correlationID,destinationReplacement.correlationID)
        XCTAssertNotNil(sourceReplacement.correlationID)
        XCTAssertEqual(try store.plan(day:day)?.project,secondProject.name)
    }

    func testEmptyGlobalPlanSaveNoOpAndDeleteUseWorkspaceEvents() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let settings = PlanSettings(day:"2026-11-03",start:"09:00",end:"11:00")

        let original = try store.savePlan(settings)
        XCTAssertTrue(original.blocks.allSatisfy { $0.task_id == nil })
        let savedEvents = try planEvents(store,action:.planSaved).filter {
            $0.entityID == settings.day
        }
        let saveEvent = try XCTUnwrap(savedEvents.first)
        XCTAssertNil(saveEvent.projectID)
        XCTAssertEqual(saveEvent.authorizationAction,.manageWorkspaceData)

        XCTAssertEqual(try store.savePlan(settings),original)
        XCTAssertEqual(
            try planEvents(store,action:.planSaved).filter {
                $0.entityID == settings.day
            }.count,1
        )

        try store.deletePlan(day:settings.day)
        XCTAssertNil(try store.plan(day:settings.day))
        let deleteEvent = try XCTUnwrap(try planEvents(store,action:.planDeleted).first {
            $0.entityID == settings.day
        })
        XCTAssertNil(deleteEvent.projectID)
        XCTAssertEqual(deleteEvent.authorizationAction,.manageWorkspaceData)

        try store.deletePlan(day:settings.day)
        XCTAssertEqual(
            try planEvents(store,action:.planDeleted).filter {
                $0.entityID == settings.day
            }.count,1,
            "Удаление отсутствующего плана не должно создавать ложное событие."
        )
    }

    func testUnresolvablePlanRequiresAdministratorAndKeepsWorkspaceAudit() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let project = try context.project("Repair scope")
        _ = try context.task(in:project,title:"Repair task")
        let member = try store.createTeamMember(
            input:TeamMemberInput(displayName:"Repair member")
        )
        _ = try store.addProjectMember(projectID:project.id,memberID:member.id,role:.member)
        let settings = PlanSettings(
            day:"2026-11-04",start:"09:00",end:"11:00",project:project.name
        )
        _ = try store.savePlan(settings)
        try activityLogExecuteSQL(
            at:context.databaseURL,
            sql:"UPDATE plans SET plan_json='{' WHERE day='2026-11-04'"
        )

        store.setAuthorizationPrincipal(.member(member.id))
        XCTAssertThrowsError(try store.savePlan(settings)) { error in
            guard case PlannerError.authorizationDenied(let decision) = error else {
                return XCTFail("Ожидалось административное ограничение, получено: \(error)")
            }
            XCTAssertEqual(decision.action,.manageWorkspaceData)
        }

        store.setAuthorizationPrincipal(.localAdministrator)
        _ = try store.savePlan(settings)
        let workspaceRepair = try XCTUnwrap(try planEvents(store,action:.planSaved).first {
            $0.entityID == settings.day && $0.projectID == nil
        })
        let projectRepair = try XCTUnwrap(try planEvents(
            store,projectID:project.id,action:.planSaved
        ).first { $0.entityID == settings.day && $0.correlationID != nil })
        XCTAssertEqual(workspaceRepair.correlationID,projectRepair.correlationID)
        XCTAssertNotNil(workspaceRepair.correlationID)

        try activityLogExecuteSQL(
            at:context.databaseURL,
            sql:"UPDATE plans SET plan_json='not-json' WHERE day='2026-11-04'"
        )
        store.setAuthorizationPrincipal(.member(member.id))
        XCTAssertThrowsError(try store.deletePlan(day:settings.day)) { error in
            guard case PlannerError.authorizationDenied(let decision) = error else {
                return XCTFail("Ожидался запрет удаления неразрешимого плана: \(error)")
            }
            XCTAssertEqual(decision.action,.manageWorkspaceData)
        }
        store.setAuthorizationPrincipal(.localAdministrator)
        try store.deletePlan(day:settings.day)
        let workspaceDelete = try XCTUnwrap(try planEvents(store,action:.planDeleted).first {
            $0.entityID == settings.day && $0.projectID == nil
        })
        XCTAssertEqual(workspaceDelete.authorizationAction,.manageWorkspaceData)
        XCTAssertNil(try store.plan(day:settings.day))
    }

    func testMemberMutationsUseMembersActualNonDefaultWorkspace() throws {
        let context = try ActivityLogTestContext(name:#function)
        let store = context.store
        let workspaceID = TeamEntityID()
        let stamp = PlannerClock.now()
        try activityLogExecuteSQL(at:context.databaseURL,sql:"""
        INSERT INTO team_workspaces(id,name,created_at,updated_at,version,archived_at)
        VALUES('\(workspaceID.storageValue)','Secondary workspace','\(stamp)','\(stamp)',1,NULL)
        """)

        let member = try store.createTeamMember(
            workspaceID:workspaceID,input:TeamMemberInput(displayName:"Secondary member")
        )
        _ = try store.updateTeamMember(
            id:member.id,input:TeamMemberInput(displayName:"Renamed secondary member")
        )
        _ = try store.setTeamMemberActive(id:member.id,isActive:false)

        let events = try store.activityLog(
            filter:ActivityLogFilter(entityKinds:[.teamMember]),limit:200
        ).entries.filter { $0.entityID == member.id.storageValue }
        XCTAssertEqual(events.count,3)
        XCTAssertTrue(events.allSatisfy { $0.workspaceID == workspaceID })
        XCTAssertTrue(events.allSatisfy { $0.projectID == nil })
        XCTAssertTrue(events.allSatisfy {
            $0.authorizationAction == .manageWorkspaceMembers
        })
    }
}
