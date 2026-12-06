import XCTest

@MainActor
final class PlannerUITests:XCTestCase {
    private var app:XCUIApplication!
    private var qaDirectory:URL!
    private var databaseURL:URL { qaDirectory.appendingPathComponent("planner.sqlite3") }

    override func setUpWithError() throws {
        continueAfterFailure = false
        qaDirectory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-ui-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(
            at:qaDirectory,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700]
        )
        try FileManager.default.createDirectory(
            at:qaDirectory.appendingPathComponent("home",isDirectory:true),
            withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]
        )
        app = configuredApplication()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        if let qaDirectory,
           qaDirectory.lastPathComponent.hasPrefix("andreyplanner-qa-ui-"),
           qaDirectory.deletingLastPathComponent().standardizedFileURL.path == "/private/tmp" {
            try? FileManager.default.removeItem(at:qaDirectory)
        }
        app = nil
        qaDirectory = nil
    }

    func testProjectAndTaskFlowPersistsAndIsGloballySearchable() throws {
        launchAndWaitForWorkspace()
        let projectName = "E2E Проект \(UUID().uuidString.prefix(6))"
        let taskName = "E2E задача \(UUID().uuidString.prefix(6))"

        app.buttons["planner.navigation.projects"].click()
        let newProject = app.buttons["planner.projects.new"]
        XCTAssertTrue(newProject.waitForExistence(timeout:5))
        newProject.click()

        let projectNameField = app.textFields["planner.projectEditor.name"]
        XCTAssertTrue(projectNameField.waitForExistence(timeout:5))
        projectNameField.click()
        projectNameField.typeText(projectName)
        let projectSave = app.buttons["planner.projectEditor.save"]
        XCTAssertTrue(projectSave.wait(for:\.isEnabled,toEqual:true,timeout:3))
        projectSave.click()
        XCTAssertTrue(app.staticTexts[projectName].waitForExistence(timeout:8))

        app.buttons["planner.navigation.tasks"].click()
        let newTask = app.buttons["planner.tasks.new"]
        XCTAssertTrue(newTask.waitForExistence(timeout:5))
        newTask.click()
        let taskTitle = app.textViews["planner.taskEditor.title"]
        XCTAssertTrue(taskTitle.waitForExistence(timeout:5))
        taskTitle.click()
        taskTitle.typeText(taskName)
        let taskSave = app.buttons["planner.taskEditor.save"]
        XCTAssertTrue(taskSave.wait(for:\.isEnabled,toEqual:true,timeout:3))
        taskSave.click()
        XCTAssertTrue(app.staticTexts[taskName].waitForExistence(timeout:8))

        // A fresh process must reconstruct the same user-visible state from the
        // isolated SQLite file; this catches UI-only success with lost persistence.
        app.terminate()
        app = configuredApplication()
        launchAndWaitForWorkspace()
        app.buttons["planner.navigation.tasks"].click()
        XCTAssertTrue(app.staticTexts[taskName].waitForExistence(timeout:8))

        app.buttons["planner.globalSearch.open"].click()
        let query = app.textFields["planner.globalSearch.query"]
        XCTAssertTrue(query.waitForExistence(timeout:5))
        query.click()
        query.typeText(taskName)
        XCTAssertTrue(app.staticTexts[taskName].waitForExistence(timeout:5))
    }

    func testPrimaryNavigationHasStableAccessibleSemantics() throws {
        launchAndWaitForWorkspace()
        let macOSAuditTypes:XCUIAccessibilityAuditType = [
            .elementDetection,.sufficientElementDescription,.action,.parentChild
        ]
        for (identifier,label) in [
            ("planner.navigation.today","Сегодня"),
            ("planner.navigation.tasks","Задачи"),
            ("planner.navigation.projects","Проекты"),
            ("planner.navigation.assistant","Помощник")
        ] {
            let button = app.buttons[identifier]
            XCTAssertTrue(button.exists,"Нет навигационного элемента \(identifier)")
            XCTAssertEqual(button.label,label)
            XCTAssertFalse(button.value as? String == "")
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(button.isHittable)
            button.click()
            XCTAssertEqual(button.value as? String,"Выбрано")
            if #available(macOS 14.0, *) {
                try app.performAccessibilityAudit(for:macOSAuditTypes)
            }
        }

        app.buttons["planner.globalSearch.open"].click()
        XCTAssertTrue(app.textFields["planner.globalSearch.query"].waitForExistence(timeout:5))
        if #available(macOS 14.0, *) {
            try app.performAccessibilityAudit(for:macOSAuditTypes)
        }
        app.typeKey(.escape,modifierFlags:[])

        let settings = app.buttons["planner.settings.open"]
        XCTAssertTrue(settings.waitForExistence(timeout:5))
        settings.click()
        XCTAssertTrue(app.staticTexts["Настройки"].waitForExistence(timeout:5))
        if #available(macOS 14.0, *) {
            try app.performAccessibilityAudit(for:macOSAuditTypes)
        }
    }

    func testProjectTeamLifecyclePersistsAndFeedsTaskFilters() throws {
        launchAndWaitForWorkspace()
        let projectName = "Командный проект"
        let formerOwnerName = "Анна Тестова"
        let newOwnerName = "Борис Разработчик"

        try createProject(named:projectName)
        openProject(named:projectName)

        let teamCard = app.buttons["planner.project.team.card"]
        XCTAssertTrue(teamCard.waitForExistence(timeout:8))
        teamCard.click()
        XCTAssertTrue(
            app.descendants(matching:.any)["planner.project.team.sheet"].waitForExistence(timeout:5)
        )

        createProjectMember(named:formerOwnerName,jobTitle:"Инженер тестирования")
        createProjectMember(named:newOwnerName,jobTitle:"Разработчик")

        let formerOwnerID = try teamMemberID(named:formerOwnerName)
        _ = try teamMemberID(named:newOwnerName)
        let formerOwnerRole = app.popUpButtons["Роль \(formerOwnerName) в проекте"]
        let newOwnerRole = app.popUpButtons["Роль \(newOwnerName) в проекте"]
        XCTAssertTrue(formerOwnerRole.waitForExistence(timeout:5))
        XCTAssertTrue(newOwnerRole.waitForExistence(timeout:5))
        XCTAssertEqual(formerOwnerRole.value as? String,"Владелец")

        selectMenuValue("Руководитель",in:newOwnerRole)
        XCTAssertTrue(waitForValue("Руководитель",in:newOwnerRole,timeout:5))

        let formerOwnerActions = app.popUpButtons[
            "Действия с участником \(formerOwnerName)"
        ]
        XCTAssertTrue(formerOwnerActions.waitForExistence(timeout:5))
        formerOwnerActions.click()
        let transferMenuItem = app.menuItems["Передать все назначения…"]
        XCTAssertTrue(transferMenuItem.waitForExistence(timeout:3))
        transferMenuItem.click()

        let destination = app.buttons.matching(
            NSPredicate(format:"label BEGINSWITH %@","Передать назначения участнику \(newOwnerName)")
        ).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout:5))
        destination.click()
        let applyTransfer = app.buttons["Передать назначения"]
        XCTAssertTrue(applyTransfer.isEnabled)
        applyTransfer.click()
        XCTAssertTrue(
            app.descendants(matching:.any)["planner.memberTransfer.sheet"]
                .waitForNonExistence(timeout:8)
        )
        XCTAssertTrue(waitForValue("Владелец",in:newOwnerRole,timeout:8))

        formerOwnerActions.click()
        let deactivateMenuItem = app.menuItems["Деактивировать…"]
        XCTAssertTrue(deactivateMenuItem.waitForExistence(timeout:3))
        deactivateMenuItem.click()
        let confirmDeactivation = app.sheets.buttons["Деактивировать"].firstMatch
        XCTAssertTrue(confirmDeactivation.waitForExistence(timeout:3))
        confirmDeactivation.click()

        selectProjectTeamFilter("Деактивированы")
        let inactiveMember = app.staticTexts[
            "planner.project.team.member.\(formerOwnerID)"
        ]
        XCTAssertTrue(inactiveMember.waitForExistence(timeout:5))
        XCTAssertTrue((inactiveMember.value as? String)?.contains("Деактивирован") == true)
        XCTAssertEqual(
            try sqliteScalar(
                "SELECT CASE WHEN archived_at IS NULL THEN 1 ELSE 0 END " +
                "FROM team_members WHERE id=\(sqlLiteral(formerOwnerID));"
            ),
            "0"
        )

        app.buttons["Готово"].click()
        XCTAssertTrue(
            app.descendants(matching:.any)["planner.project.team.sheet"]
                .waitForNonExistence(timeout:5)
        )
        app.buttons["planner.navigation.tasks"].click()

        let assigneeFilter = app.popUpButtons["planner.tasks.filters.assignee"]
        let watcherFilter = app.popUpButtons["planner.tasks.filters.watcher"]
        XCTAssertTrue(assigneeFilter.waitForExistence(timeout:5))
        XCTAssertTrue(watcherFilter.waitForExistence(timeout:5))
        selectMenuValue("\(newOwnerName) · Разработчик",in:assigneeFilter)
        XCTAssertEqual(assigneeFilter.value as? String,"\(newOwnerName) · Разработчик")
        selectMenuValue("\(newOwnerName) · Разработчик",in:watcherFilter)
        XCTAssertEqual(watcherFilter.value as? String,"\(newOwnerName) · Разработчик")
        let resetFilters = app.buttons["planner.tasks.filters.reset"]
        XCTAssertTrue(resetFilters.waitForExistence(timeout:3))
        resetFilters.click()
        XCTAssertTrue(waitForValue("Исполнитель: все",in:assigneeFilter,timeout:3))
        XCTAssertTrue(waitForValue("Наблюдатель: все",in:watcherFilter,timeout:3))

        // Restart against the same isolated SQLite file. The historical member,
        // transferred owner and task-filter choices must be reconstructed from
        // durable team records rather than process-local UI state.
        app.terminate()
        app = configuredApplication()
        launchAndWaitForWorkspace()
        app.buttons["planner.navigation.projects"].click()
        openProject(named:projectName)
        let relaunchedTeamCard = app.buttons["planner.project.team.card"]
        XCTAssertTrue(relaunchedTeamCard.waitForExistence(timeout:8))
        relaunchedTeamCard.click()
        let relaunchedNewOwnerRole = app.popUpButtons[
            "Роль \(newOwnerName) в проекте"
        ]
        XCTAssertTrue(waitForValue("Владелец",in:relaunchedNewOwnerRole,timeout:5))
        selectProjectTeamFilter("Деактивированы")
        let relaunchedInactiveMember = app.staticTexts[
            "planner.project.team.member.\(formerOwnerID)"
        ]
        XCTAssertTrue(relaunchedInactiveMember.waitForExistence(timeout:5))
        XCTAssertTrue(
            (relaunchedInactiveMember.value as? String)?.contains("Деактивирован") == true
        )
    }

    func testProjectDiscussionCreateSearchEditDeleteAndRestore() throws {
        launchAndWaitForWorkspace()
        let projectName = "E2E Обсуждение \(UUID().uuidString.prefix(6))"
        let original = "Проверить контракт API \(UUID().uuidString.prefix(6))"
        let revised = original + " — согласовано"
        try createProject(named:projectName)
        openProject(named:projectName)

        let discussionsTab = app.buttons["planner.project.tab.discussions"]
        XCTAssertTrue(discussionsTab.waitForExistence(timeout:8))
        discussionsTab.click()
        XCTAssertTrue(
            app.descendants(matching:.any)["planner.discussions.screen"].waitForExistence(timeout:8)
        )
        if #available(macOS 14.0, *) {
            let discussionAuditTypes:XCUIAccessibilityAuditType = [
                .elementDetection,.sufficientElementDescription,.action,.parentChild
            ]
            try app.performAccessibilityAudit(for:discussionAuditTypes)
        }

        let composer = app.textViews["planner.discussions.composer.body"]
        XCTAssertTrue(composer.waitForExistence(timeout:5))
        composer.click()
        composer.typeText(original)
        let send = app.buttons["planner.discussions.composer.send"]
        XCTAssertTrue(send.wait(for:\.isEnabled,toEqual:true,timeout:3))
        send.click()
        func commentBody(containing value:String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(
                format:"identifier BEGINSWITH %@ AND label CONTAINS %@",
                "planner.discussions.comment.body.",value
            )).firstMatch
        }
        XCTAssertTrue(commentBody(containing:original).waitForExistence(timeout:8))

        let search = app.textFields["planner.discussions.search"]
        search.click()
        search.typeText("контракт API")
        XCTAssertTrue(commentBody(containing:original).waitForExistence(timeout:5))
        search.typeKey("a",modifierFlags:[.command])
        search.typeKey(.delete,modifierFlags:[])

        let actions = app.descendants(matching:.any).matching(
            NSPredicate(format:"identifier BEGINSWITH %@","planner.discussions.actions.")
        ).firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout:5))
        actions.click()
        let edit = app.menuItems["Редактировать"]
        XCTAssertTrue(edit.waitForExistence(timeout:3))
        edit.click()
        composer.click()
        composer.typeKey("a",modifierFlags:[.command])
        composer.typeText(revised)
        XCTAssertTrue(send.wait(for:\.isEnabled,toEqual:true,timeout:3))
        send.click()
        XCTAssertTrue(commentBody(containing:revised).waitForExistence(timeout:8))
        XCTAssertTrue(app.staticTexts["изменено"].waitForExistence(timeout:3))

        actions.click()
        let remove = app.menuItems["Удалить"]
        XCTAssertTrue(remove.waitForExistence(timeout:3))
        remove.click()
        let confirm = app.buttons["Удалить"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout:3))
        confirm.click()
        let tombstone = app.staticTexts.matching(NSPredicate(
            format:"identifier BEGINSWITH %@",
            "planner.discussions.comment.tombstone."
        )).firstMatch
        XCTAssertTrue(tombstone.waitForExistence(timeout:8))

        let restore = app.buttons.matching(
            NSPredicate(format:"identifier BEGINSWITH %@","planner.discussions.restore.")
        ).firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout:5))
        restore.click()
        XCTAssertTrue(commentBody(containing:revised).waitForExistence(timeout:8))

        XCTAssertEqual(try sqliteScalar("SELECT COUNT(*) FROM project_comments;"),"1")
        XCTAssertEqual(
            try sqliteScalar("SELECT CASE WHEN deleted_at IS NULL THEN 1 ELSE 0 END FROM project_comments LIMIT 1;"),
            "1"
        )
    }

    func testFiveThousandTaskWorkspaceLaunchPerformance() throws {
        launchAndWaitForWorkspace()
        app.terminate()
        try seedLargeWorkspace(projects:40,tasks:5_000)

        let options = XCTMeasureOptions()
        options.iterationCount = 2
        measure(
            metrics:[XCTApplicationLaunchMetric(waitUntilResponsive:true),XCTMemoryMetric()],
            options:options
        ) {
            app = configuredApplication()
            app.launch()
            XCTAssertTrue(
                app.buttons["planner.navigation.projects"].waitForExistence(timeout:20),
                "Крупная база не стала интерактивной за 20 секунд"
            )
            app.terminate()
        }
    }

    private func configuredApplication() -> XCUIApplication {
        let application = XCUIApplication()
        application.launchArguments = [
            "--qa-database",databaseURL.path,
            "-ApplePersistenceIgnoreState","YES",
            "-AppleLanguages","(ru)",
            "-AppleLocale","ru_RU",
            "-reduceMotion","YES"
        ]
        application.launchEnvironment["CFFIXED_USER_HOME"] = qaDirectory
            .appendingPathComponent("home",isDirectory:true).path
        application.launchEnvironment["PLANNER_UI_TESTING"] = "1"
        return application
    }

    private func launchAndWaitForWorkspace(file:StaticString = #filePath,line:UInt = #line) {
        app.launch()
        let projectsNavigation = app.buttons["planner.navigation.projects"]
        XCTAssertTrue(
            projectsNavigation.waitForExistence(timeout:15),
            "Главное окно не стало интерактивным",file:file,line:line
        )
        XCTAssertTrue(
            app.staticTexts["Тестовая база"].waitForExistence(timeout:3),
            "Приложение запущено не с изолированной QA-базой",file:file,line:line
        )
    }

    private func createProject(
        named name:String,file:StaticString = #filePath,line:UInt = #line
    ) throws {
        app.buttons["planner.navigation.projects"].click()
        let newProject = app.buttons["planner.projects.new"]
        XCTAssertTrue(newProject.waitForExistence(timeout:5),file:file,line:line)
        newProject.click()
        let nameField = app.textFields["planner.projectEditor.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout:5),file:file,line:line)
        nameField.click()
        nameField.typeText(name)
        XCTAssertEqual(nameField.value as? String,name,file:file,line:line)
        let save = app.buttons["planner.projectEditor.save"]
        XCTAssertTrue(save.wait(for:\.isEnabled,toEqual:true,timeout:3),file:file,line:line)
        save.click()
        XCTAssertTrue(
            nameField.waitForNonExistence(timeout:8),
            "Редактор проекта не закрылся после сохранения",file:file,line:line
        )
        let savedNames = try sqliteScalar("SELECT group_concat(name,' | ') FROM projects;")
        XCTAssertTrue(
            savedNames.split(separator:"|").contains(where:{
                $0.trimmingCharacters(in:.whitespacesAndNewlines) == name
            }),
            "Проект не записан в изолированную QA-базу. Записано: \(savedNames)",
            file:file,line:line
        )
        app.buttons["planner.navigation.projects"].click()
        let card = app.buttons.matching(
            NSPredicate(format:"label CONTAINS %@",name)
        ).firstMatch
        XCTAssertTrue(
            card.waitForExistence(timeout:8),
            "Созданный проект «\(name)» отсутствует в списке",file:file,line:line
        )
    }

    private func openProject(
        named name:String,file:StaticString = #filePath,line:UInt = #line
    ) {
        let card = app.buttons.matching(
            NSPredicate(format:"label CONTAINS %@",name)
        ).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout:8),file:file,line:line)
        card.click()
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout:8),file:file,line:line)
    }

    private func createProjectMember(
        named name:String,jobTitle:String,file:StaticString = #filePath,line:UInt = #line
    ) {
        let identified = app.descendants(matching:.any)["planner.project.team.newMember"]
        let newMember = identified.exists ? identified : app.buttons["Новый участник"]
        XCTAssertTrue(newMember.waitForExistence(timeout:5),file:file,line:line)
        newMember.click()
        let nameField = app.textFields["planner.memberEditor.name"]
        let jobField = app.textFields["planner.memberEditor.jobTitle"]
        XCTAssertTrue(nameField.waitForExistence(timeout:5),file:file,line:line)
        nameField.click()
        nameField.typeText(name)
        jobField.click()
        jobField.typeText(jobTitle)
        XCTAssertEqual(nameField.value as? String,name,file:file,line:line)
        XCTAssertEqual(jobField.value as? String,jobTitle,file:file,line:line)
        // On macOS a custom-styled default button can lose its SwiftUI
        // identifier in the AX bridge while preserving its accessible label.
        let save = app.buttons["Создать и добавить"]
        XCTAssertTrue(save.waitForExistence(timeout:3),file:file,line:line)
        XCTAssertTrue(save.wait(for:\.isEnabled,toEqual:true,timeout:3),file:file,line:line)
        save.click()
        XCTAssertTrue(
            app.scrollViews["planner.memberEditor.sheet"]
                .waitForNonExistence(timeout:8),file:file,line:line
        )
    }

    private func selectMenuValue(
        _ title:String,in picker:XCUIElement,
        file:StaticString = #filePath,line:UInt = #line
    ) {
        XCTAssertTrue(picker.waitForExistence(timeout:5),file:file,line:line)
        picker.click()
        let item = app.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout:3),"Нет пункта меню «\(title)»",file:file,line:line)
        item.click()
    }

    private func waitForValue(_ value:String,in element:XCUIElement,timeout:TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate:NSPredicate(format:"value == %@",value),object:element
        )
        return XCTWaiter.wait(for:[expectation],timeout:timeout) == .completed
    }

    private func selectProjectTeamFilter(
        _ title:String,file:StaticString = #filePath,line:UInt = #line
    ) {
        let button = app.buttons[title]
        if button.waitForExistence(timeout:2) {
            button.click()
            return
        }
        let radioButton = app.radioButtons[title]
        XCTAssertTrue(
            radioButton.waitForExistence(timeout:2),
            "Нет сегмента фильтра команды «\(title)»",file:file,line:line
        )
        radioButton.click()
    }

    private func teamMemberID(
        named name:String,file:StaticString = #filePath,line:UInt = #line
    ) throws -> String {
        let value = try sqliteScalar(
            "SELECT id FROM team_members WHERE display_name=\(sqlLiteral(name)) ORDER BY created_at,id LIMIT 1;"
        )
        XCTAssertFalse(value.isEmpty,"Участник «\(name)» не записан в QA-базу",file:file,line:line)
        return value
    }

    private func sqliteScalar(_ sql:String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/sqlite3")
        process.arguments = ["-batch","-noheader",databaseURL.path,sql]
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        let error = String(decoding:errorPipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
        XCTAssertEqual(process.terminationStatus,0,"SQLite query failed: \(error)")
        return String(
            decoding:outputPipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self
        ).trimmingCharacters(in:.whitespacesAndNewlines)
    }

    private func sqlLiteral(_ value:String) -> String {
        "'\(value.replacingOccurrences(of:"'",with:"''"))'"
    }

    private func seedLargeWorkspace(projects:Int,tasks:Int) throws {
        let timestamp = "2026-09-27T08:00:00.000Z"
        let sql = """
        PRAGMA foreign_keys=ON;
        BEGIN IMMEDIATE;
        WITH RECURSIVE sequence(value) AS (
          SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<\(projects)
        )
        INSERT INTO projects(name,created_at,updated_at)
        SELECT printf('UI нагрузочный проект %03d',value),'\(timestamp)','\(timestamp)' FROM sequence;
        WITH RECURSIVE sequence(value) AS (
          SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<\(tasks)
        )
        INSERT INTO tasks(
          title,project,result,minutes,priority,due_date,status,created_at,updated_at,completed_at
        )
        SELECT printf('UI задача %05d',value),
               printf('UI нагрузочный проект %03d',((value-1)%\(projects))+1),
               printf('Проверяемый UI результат %05d',value),30,((value-1)%3)+1,'','todo',
               '\(timestamp)','\(timestamp)',NULL
        FROM sequence;
        COMMIT;
        ANALYZE;
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/sqlite3")
        process.arguments = [databaseURL.path,sql]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        let error = String(decoding:errorPipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
        XCTAssertEqual(process.terminationStatus,0,"Не удалось подготовить UI performance fixture: \(error)")
    }
}
