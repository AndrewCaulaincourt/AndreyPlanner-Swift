import Foundation
import XCTest
import CSQLite
@testable import PlannerApp
@testable import PlannerCore

private final class SnapshotGate:@unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var waiting = false

    var secondLoadIsWaiting:Bool {
        lock.lock(); defer { lock.unlock() }
        return waiting
    }

    func load(store:PlannerStore,day:String) throws -> StoreSnapshot {
        lock.lock()
        calls += 1
        let call = calls
        if call == 2 { waiting = true }
        lock.unlock()

        if call == 2 {
            let deadline = Date().addingTimeInterval(5)
            while !Task.isCancelled && Date() < deadline {
                Thread.sleep(forTimeInterval:0.01)
            }
            if Task.isCancelled { throw CancellationError() }
            throw PlannerError.storage("Тестовая загрузка не была отменена.")
        }
        return try AppModel.loadSnapshot(from:store,day:day)
    }
}

private final class SnapshotCallCounter:@unchecked Sendable {
    private let lock = NSLock()
    private var callsStorage = 0

    var calls:Int { lock.lock(); defer { lock.unlock() }; return callsStorage }
    func load(store:PlannerStore,day:String) throws -> StoreSnapshot {
        lock.lock(); callsStorage += 1; lock.unlock()
        return try AppModel.loadSnapshot(from:store,day:day)
    }
}

private actor ChatGate {
    private var continuation:CheckedContinuation<ModelReply,Error>?
    private var started = false

    func reply() async throws -> ModelReply {
        started = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func hasStarted() -> Bool { started }
    func succeed() {
        continuation?.resume(returning:ModelReply(reply:"Поздний тестовый ответ",tasks:[]))
        continuation = nil
    }
    func fail() {
        continuation?.resume(throwing:PlannerError.model("Тестовая ошибка модели"))
        continuation = nil
    }
}

private final class MaterialActionRecorder:@unchecked Sendable {
    private let lock = NSLock()
    private var openedStorage:[URL] = []
    private var revealedStorage:[URL] = []

    var opened:[URL] { lock.lock(); defer { lock.unlock() }; return openedStorage }
    var revealed:[URL] { lock.lock(); defer { lock.unlock() }; return revealedStorage }
    func recordOpen(_ url:URL) { lock.lock(); openedStorage.append(url); lock.unlock() }
    func recordReveal(_ url:URL) { lock.lock(); revealedStorage.append(url); lock.unlock() }
}

private final class MaterialPreparationGate:@unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value:0)
    private var startedStorage = false

    var started:Bool { lock.lock(); defer { lock.unlock() }; return startedStorage }
    func prepare(_ url:URL) throws -> ProjectMaterialInput {
        lock.lock(); startedStorage = true; lock.unlock()
        _ = releaseSemaphore.wait(timeout:.now()+5)
        return try appMaterialInput(name:url.lastPathComponent,path:url.path,identity:"late-file")
    }
    func release() { releaseSemaphore.signal() }
}

private final class SQLiteWriteBlocker {
    private var handle:OpaquePointer?

    init(url:URL) throws {
        guard sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK,
              let handle else {
            let message = self.handle.map { String(cString:sqlite3_errmsg($0)) } ?? "Не удалось открыть SQLite."
            if let current = self.handle { sqlite3_close(current) }
            self.handle = nil
            throw PlannerError.storage(message)
        }
        sqlite3_busy_timeout(handle,5_000)
        guard sqlite3_exec(handle,"BEGIN IMMEDIATE",nil,nil,nil) == SQLITE_OK else {
            let message = String(cString:sqlite3_errmsg(handle))
            sqlite3_close(handle)
            self.handle = nil
            throw PlannerError.storage(message)
        }
    }

    func release() {
        guard let handle else { return }
        _ = sqlite3_exec(handle,"COMMIT",nil,nil,nil)
        sqlite3_close(handle)
        self.handle = nil
    }

    deinit { release() }
}

private func appMaterialInput(name:String,path:String,identity:String,
                              bookmark:Data = Data([1]),size:Int64 = 10) throws -> ProjectMaterialInput {
    try ProjectMaterialInput(display_name:name,content_type:"application/pdf",byte_size:size,
                             bookmark_data:bookmark,last_known_path:path,
                             file_identity:identity).validated()
}

private func testMaterialFileClient(
    prepare:@escaping ProjectMaterialFileClient.Prepare,
    resolve:@escaping ProjectMaterialFileClient.Resolve,
    open:@escaping ProjectMaterialFileClient.Action = { _ in },
    reveal:@escaping ProjectMaterialFileClient.Action = { _ in }
) -> ProjectMaterialFileClient {
    ProjectMaterialFileClient(prepare:prepare,resolve:resolve,open:open,reveal:reveal)
}

private func waitForChatStart(_ gate:ChatGate,timeout:TimeInterval = 5) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await gate.hasStarted() { return true }
        try? await Task.sleep(nanoseconds:10_000_000)
    }
    return await gate.hasStarted()
}

final class PlannerLayoutMetricsTests:XCTestCase {
    func testScaleIsCompactAtMinimumInterpolatedOnDesktopAndCappedOnLargeScreens() {
        let compact = PlannerLayoutMetrics(viewport:CGSize(width:900,height:660))
        XCTAssertEqual(compact.expansion,0,accuracy:0.0001)
        XCTAssertEqual(compact.scale,1,accuracy:0.0001)

        let desktop = PlannerLayoutMetrics(viewport:CGSize(width:1440,height:900))
        XCTAssertEqual(desktop.expansion,2.0 / 3.0,accuracy:0.0001)
        XCTAssertEqual(desktop.scale,1.16,accuracy:0.0001)

        let large = PlannerLayoutMetrics(viewport:CGSize(width:2560,height:1440))
        XCTAssertEqual(large.expansion,1,accuracy:0.0001)
        XCTAssertEqual(large.scale,PlannerLayoutMetrics.maximumScale,accuracy:0.0001)
    }

    func testSidebarAndElementMetricsGrowWithoutChangingCompactBaseline() {
        let compact = PlannerLayoutMetrics(viewport:CGSize(width:900,height:660))
        XCTAssertEqual(compact.sidebarMinimum,205,accuracy:0.0001)
        XCTAssertEqual(compact.sidebarIdeal,225,accuracy:0.0001)
        XCTAssertEqual(compact.sidebarMaximum,280,accuracy:0.0001)
        XCTAssertEqual(compact.scaled(22),22,accuracy:0.0001)

        let large = PlannerLayoutMetrics(viewport:CGSize(width:2560,height:1440))
        XCTAssertEqual(large.sidebarMinimum,240,accuracy:0.0001)
        XCTAssertEqual(large.sidebarIdeal,300,accuracy:0.0001)
        XCTAssertEqual(large.sidebarMaximum,360,accuracy:0.0001)
        XCTAssertEqual(large.scaled(22),27.5,accuracy:0.0001)
    }

    func testSharedPageShellKeepsTheReferenceRhythmAcrossScreenSizes() {
        let compact = PlannerLayoutMetrics(viewport:CGSize(width:900,height:660))
        XCTAssertEqual(compact.pageHorizontalInset,28,accuracy:0.0001)
        XCTAssertEqual(compact.pageVerticalInset,18,accuracy:0.0001)
        XCTAssertEqual(compact.pageSectionSpacing,18,accuracy:0.0001)
        XCTAssertEqual(compact.pageContentMaximum,1500,accuracy:0.0001)

        let large = PlannerLayoutMetrics(viewport:CGSize(width:2560,height:1440))
        XCTAssertEqual(large.pageHorizontalInset,34.5,accuracy:0.0001)
        XCTAssertEqual(large.pageVerticalInset,22.5,accuracy:0.0001)
        XCTAssertEqual(large.pageSectionSpacing,22.5,accuracy:0.0001)
        XCTAssertEqual(large.pageContentMaximum,1860,accuracy:0.0001)
    }
}

final class ProjectTimelineWindowTests:XCTestCase {
    func testMinimumWindowsStayCalendarAligned() throws {
        let days = try XCTUnwrap(ProjectTimelineWindow(dueDates:[],today:"2026-09-12",zoom:.days))
        XCTAssertEqual(days.startDay,"2026-09-12")
        XCTAssertEqual(days.endDay,"2026-09-25")
        XCTAssertEqual(days.dayCount,14)
        XCTAssertEqual(days.segments.count,14)

        let weeks = try XCTUnwrap(ProjectTimelineWindow(dueDates:[],today:"2026-09-12",zoom:.weeks))
        XCTAssertEqual(weeks.startDay,"2026-09-07")
        XCTAssertEqual(weeks.endDay,"2026-10-11")
        XCTAssertEqual(weeks.dayCount,35)
        XCTAssertEqual(weeks.segments.map(\.dayCount),[7,7,7,7,7])

        let months = try XCTUnwrap(ProjectTimelineWindow(dueDates:[],today:"2026-09-12",zoom:.months))
        XCTAssertEqual(months.startDay,"2026-09-01")
        XCTAssertEqual(months.endDay,"2027-02-28")
        XCTAssertEqual(months.dayCount,181)
        XCTAssertEqual(months.segments.count,6)
    }

    func testWindowIncludesRealDatesAndKeepsSegmentsContiguous() throws {
        let window = try XCTUnwrap(ProjectTimelineWindow(
            dueDates:["2026-10-20","не-дата","2026-08-30","2026-10-20",""],
            today:"2026-09-12",
            zoom:.weeks
        ))
        XCTAssertEqual(window.startDay,"2026-08-24")
        XCTAssertEqual(window.endDay,"2026-10-25")
        XCTAssertEqual(window.validDueDates,["2026-08-30","2026-10-20"])
        XCTAssertEqual(window.segments.reduce(0) { $0+$1.dayCount },window.dayCount)
        XCTAssertEqual(window.segments.first?.startOffset,0)
        XCTAssertEqual(window.segments.last?.endOffsetExclusive,window.dayCount)
        for pair in zip(window.segments,window.segments.dropFirst()) {
            XCTAssertEqual(pair.1.startOffset,pair.0.endOffsetExclusive)
        }
    }

    func testDeadlinePositionUsesCenterOfExactCalendarDay() throws {
        let window = try XCTUnwrap(ProjectTimelineWindow(dueDates:[],today:"2026-09-12",zoom:.days))
        XCTAssertEqual(try XCTUnwrap(window.normalizedX(forDueDate:"2026-09-12"))*140,5,accuracy:0.0001)
        XCTAssertEqual(try XCTUnwrap(window.normalizedX(forDueDate:"2026-09-25"))*140,135,accuracy:0.0001)
        XCTAssertNil(window.normalizedX(forDueDate:"2026-09-11"))
        XCTAssertNil(window.normalizedX(forDueDate:"2026-9-12"))
        XCTAssertNil(ProjectTimelineWindow(dueDates:[],today:"не-дата",zoom:.weeks))
    }

    func testExcessiveDateRangeFailsFastForSafeListFallback() throws {
        for zoom in ProjectTimelineZoom.allCases {
            XCTAssertNil(ProjectTimelineWindow(
                dueDates:["9999-12-31"],
                today:"2026-09-12",
                zoom:zoom
            ))
        }
        XCTAssertNil(ProjectTimelineWindow(dueDates:[],today:"9999-12-31",zoom:.days))
        XCTAssertNil(ProjectTimelineWindow(dueDates:[],today:"9999-12-31",zoom:.weeks))
        XCTAssertNil(ProjectTimelineWindow(dueDates:[],today:"9999-12-31",zoom:.months))
        XCTAssertNil(ProjectTimelineWindow(dueDates:[],today:"0001-01-01",zoom:.weeks))
    }

    func testMonthSegmentsUseRealLeapYearLengths() throws {
        let window = try XCTUnwrap(ProjectTimelineWindow(dueDates:[],today:"2024-02-15",zoom:.months))
        XCTAssertEqual(window.startDay,"2024-02-01")
        XCTAssertEqual(window.endDay,"2024-07-31")
        XCTAssertEqual(window.segments.map(\.dayCount),[29,31,30,31,30,31])
        for segment in window.segments {
            XCTAssertEqual(window.dayOffset(for:segment.startDay),segment.startOffset)
            XCTAssertEqual(window.dayOffset(for:segment.endDay),segment.endOffsetExclusive-1)
        }
    }
}

final class ProjectTimelineGeometryTests:XCTestCase {
    func testTaskBadgeStateUsesActualStatusThenBlockThenTesting() {
        XCTAssertEqual(
            TaskExecutionStatus.allCases,
            [.inProgress,.testing,.blocked,.completed,.archived]
        )
        XCTAssertEqual(taskExecutionStatus(
            taskStatus:"archived",workflowState:.testing,isBlocked:true
        ),.archived)
        XCTAssertEqual(taskExecutionStatus(
            taskStatus:"done",workflowState:.testing,isBlocked:true
        ),.completed)
        XCTAssertEqual(taskExecutionStatus(
            taskStatus:"todo",workflowState:.testing,isBlocked:true
        ),.blocked)
        XCTAssertEqual(taskExecutionStatus(
            taskStatus:"todo",workflowState:.testing,isBlocked:false
        ),.testing)

        for state in ProjectWorkflowState.allCases where state != .testing {
            XCTAssertEqual(taskExecutionStatus(
                taskStatus:"todo",workflowState:state,isBlocked:false
            ),.inProgress)
        }

        let presentations:[(TaskExecutionStatus,String,String)] = [
            (.completed,"Выполнено","checkmark.circle.fill"),
            (.inProgress,"Выполняется","circle.dotted"),
            (.testing,"Тест","checkmark.seal"),
            (.blocked,"Заблокировано","lock.fill"),
            (.archived,"Архивировано","archivebox.fill")
        ]
        for (state,title,symbol) in presentations {
            XCTAssertEqual(state.title,title)
            XCTAssertEqual(state.symbol,symbol)
        }
    }

    func testStatusBadgeMinimumWidthExpandsOnlyTaskBars() throws {
        let interval = try XCTUnwrap(projectTimelineItemGeometry(
            startOffset:2,endOffset:2,leadingInset:50,dayWidth:8,
            minimumBarWidth:TaskExecutionStatus.blocked.minimumBarWidth
        ))
        XCTAssertEqual(interval.width,108,accuracy:0.0001)

        let deadline = try XCTUnwrap(projectTimelineItemGeometry(
            startOffset:nil,endOffset:2,leadingInset:50,dayWidth:8,
            dueOnlyKind:.deadline,
            minimumBarWidth:TaskExecutionStatus.archived.minimumBarWidth
        ))
        XCTAssertEqual(deadline.width,106,accuracy:0.0001)

        let milestone = try XCTUnwrap(projectTimelineItemGeometry(
            startOffset:nil,endOffset:2,leadingInset:50,dayWidth:8,
            dueOnlyKind:.milestone,
            minimumBarWidth:TaskExecutionStatus.blocked.minimumBarWidth
        ))
        XCTAssertEqual(milestone.width,28,accuracy:0.0001)
    }

    func testItemGeometryKeepsOneDayItemsCenteredAtEveryZoomWidth() throws {
        let leadingInset:CGFloat = 50
        let cases:[(dayWidth:CGFloat,intervalWidth:CGFloat,markerWidth:CGFloat,deadlineWidth:CGFloat)] = [
            (76,66,42,66),
            (24,26,28,46),
            (8,26,28,46)
        ]

        for value in cases {
            let expectedMidX = leadingInset+2.5*value.dayWidth
            let interval = try XCTUnwrap(projectTimelineItemGeometry(
                startOffset:2,endOffset:2,leadingInset:leadingInset,dayWidth:value.dayWidth
            ))
            XCTAssertEqual(interval.kind,.interval)
            XCTAssertEqual(interval.midX,expectedMidX,accuracy:0.0001)
            XCTAssertEqual(interval.width,value.intervalWidth,accuracy:0.0001)

            let milestone = try XCTUnwrap(projectTimelineItemGeometry(
                startOffset:nil,endOffset:2,leadingInset:leadingInset,dayWidth:value.dayWidth
            ))
            XCTAssertEqual(milestone.kind,.milestone)
            XCTAssertEqual(milestone.midX,expectedMidX,accuracy:0.0001)
            XCTAssertEqual(milestone.width,value.markerWidth,accuracy:0.0001)

            let deadline = try XCTUnwrap(projectTimelineItemGeometry(
                startOffset:nil,endOffset:2,leadingInset:leadingInset,dayWidth:value.dayWidth,
                dueOnlyKind:.deadline
            ))
            XCTAssertEqual(deadline.kind,.deadline)
            XCTAssertEqual(deadline.midX,expectedMidX,accuracy:0.0001)
            XCTAssertEqual(deadline.width,value.deadlineWidth,accuracy:0.0001)

            let startOnly = try XCTUnwrap(projectTimelineItemGeometry(
                startOffset:2,endOffset:nil,leadingInset:leadingInset,dayWidth:value.dayWidth
            ))
            XCTAssertEqual(startOnly.kind,.startOnly)
            XCTAssertEqual(startOnly.midX,expectedMidX,accuracy:0.0001)
            XCTAssertEqual(startOnly.width,value.markerWidth,accuracy:0.0001)
        }
    }

    func testMilestoneVisibleBoundsIncludeTheRotatedSquare() {
        let milestone = ProjectTimelineItemGeometry(midX:100,width:26,kind:.milestone)
        let expectedHalfWidth = CGFloat(26)*CGFloat(2).squareRoot()/2
        XCTAssertEqual(milestone.visibleHalfWidth,expectedHalfWidth,accuracy:0.0001)
        XCTAssertEqual(milestone.minX,100-expectedHalfWidth,accuracy:0.0001)
        XCTAssertEqual(milestone.maxX,100+expectedHalfWidth,accuracy:0.0001)

        let interval = ProjectTimelineItemGeometry(midX:100,width:26,kind:.interval)
        XCTAssertEqual(interval.visibleHalfWidth,13,accuracy:0.0001)
        XCTAssertEqual(interval.minX,87,accuracy:0.0001)
        XCTAssertEqual(interval.maxX,113,accuracy:0.0001)
    }

    func testForwardDependencyUsesMiddleElbowAndStopsBeforeTarget() throws {
        let metrics = ProjectTimelineDependencyMetrics()
        let clipRect = CGRect(x:0,y:0,width:220,height:160)
        let source = ProjectTimelineItemGeometry(midX:50,width:20,kind:.interval)
        let target = ProjectTimelineItemGeometry(midX:150,width:20,kind:.interval)
        let route = try XCTUnwrap(projectTimelineDependencyRoute(
            source:source,target:target,sourceY:40,targetY:100,clipRect:clipRect,
            metrics:metrics
        ))

        XCTAssertEqual(route.points.count,4)
        XCTAssertEqual(route.points[0].x,source.maxX+metrics.clearance,accuracy:0.0001)
        XCTAssertEqual(route.arrowTip.x,target.minX-metrics.clearance,accuracy:0.0001)
        XCTAssertEqual(route.arrowDirection,1,accuracy:0.0001)
        XCTAssertEqual(route.points[1].x,route.points[2].x,accuracy:0.0001)
        assertFinalSegmentMatchesArrow(route)
        assertRoute(route,isInside:clipRect,metrics:metrics)
        XCTAssertLessThanOrEqual(route.arrowVertices.map(\.x).max() ?? .infinity,
                                 target.minX-metrics.clearance)
    }

    func testCloseSameColumnAndBackwardDependenciesDetourAndEnterTargetFromLeft() throws {
        let metrics = ProjectTimelineDependencyMetrics()
        let clipRect = CGRect(x:0,y:0,width:260,height:160)
        let cases:[(source:ProjectTimelineItemGeometry,target:ProjectTimelineItemGeometry)] = [
            (
                ProjectTimelineItemGeometry(midX:80,width:24,kind:.interval),
                ProjectTimelineItemGeometry(midX:88,width:26,kind:.milestone)
            ),
            (
                ProjectTimelineItemGeometry(midX:88,width:24,kind:.interval),
                ProjectTimelineItemGeometry(midX:88,width:26,kind:.milestone)
            ),
            (
                ProjectTimelineItemGeometry(midX:150,width:24,kind:.interval),
                ProjectTimelineItemGeometry(midX:70,width:26,kind:.milestone)
            )
        ]

        for value in cases {
            let route = try XCTUnwrap(projectTimelineDependencyRoute(
                source:value.source,target:value.target,
                sourceY:40,targetY:100,clipRect:clipRect,metrics:metrics
            ))
            XCTAssertEqual(route.points.count,6)
            XCTAssertEqual(route.arrowDirection,1,accuracy:0.0001)
            XCTAssertEqual(route.arrowTip.x,value.target.minX-metrics.clearance,accuracy:0.0001)
            XCTAssertGreaterThan(route.points[1].x,value.source.maxX)
            assertFinalSegmentMatchesArrow(route)
            assertRoute(route,isInside:clipRect,metrics:metrics)
            XCTAssertLessThanOrEqual(route.arrowVertices.map(\.x).max() ?? .infinity,
                                     value.target.minX-metrics.clearance)
        }
    }

    func testExpandedGridDoglegClearsDayMilestone() throws {
        let metrics = ProjectTimelineDependencyMetrics(verticalLaneOffset:33)
        let source = ProjectTimelineItemGeometry(midX:100,width:26,kind:.interval)
        let target = ProjectTimelineItemGeometry(midX:100,width:42,kind:.milestone)
        let route = try XCTUnwrap(projectTimelineDependencyRoute(
            source:source,target:target,sourceY:40,targetY:106,
            clipRect:CGRect(x:0,y:0,width:220,height:170),metrics:metrics
        ))
        let targetBounds = target.visibleRect(centerY:106,nonMilestoneHeight:30)

        XCTAssertEqual(route.points.count,6)
        XCTAssertEqual(route.points[2].y,73,accuracy:0.0001)
        XCTAssertEqual(route.points[3].y,73,accuracy:0.0001)
        XCTAssertLessThanOrEqual(route.points[2].y,targetBounds.minY-metrics.clearance)
        assertFinalSegmentMatchesArrow(route)
        assertRoute(route,isInside:CGRect(x:0,y:0,width:220,height:170),metrics:metrics)
    }

    func testForwardDependencyDetoursAroundAnIntermediateTask() throws {
        let metrics = ProjectTimelineDependencyMetrics()
        let clipRect = CGRect(x:0,y:0,width:240,height:160)
        let source = ProjectTimelineItemGeometry(midX:50,width:20,kind:.interval)
        let target = ProjectTimelineItemGeometry(midX:150,width:20,kind:.interval)
        let obstacle = CGRect(x:90,y:48,width:14,height:18)
        let route = try XCTUnwrap(projectTimelineDependencyRoute(
            source:source,target:target,sourceY:40,targetY:100,clipRect:clipRect,
            avoidanceMinX:obstacle.minX,avoidanceMaxX:obstacle.maxX,
            obstacles:[obstacle],metrics:metrics
        ))

        XCTAssertEqual(route.points.count,6)
        XCTAssertGreaterThan(route.points[1].x,source.maxX)
        XCTAssertEqual(route.arrowDirection,1,accuracy:0.0001)
        XCTAssertFalse(obstacle.intersects(CGRect(
            x:route.points[1].x-metrics.clearance,
            y:min(route.points[1].y,route.points[2].y),
            width:metrics.clearance*2,
            height:abs(route.points[2].y-route.points[1].y)
        )))
        assertFinalSegmentMatchesArrow(route)
        assertRoute(route,isInside:clipRect,metrics:metrics)
    }

    func testNarrowItemsKeepArrowOutsideAtEveryZoomWidth() throws {
        let metrics = ProjectTimelineDependencyMetrics()
        let clipRect = CGRect(x:0,y:0,width:500,height:160)
        for dayWidth:CGFloat in [76,24,8] {
            let source = try XCTUnwrap(projectTimelineItemGeometry(
                startOffset:1,endOffset:1,leadingInset:50,dayWidth:dayWidth
            ))
            let target = try XCTUnwrap(projectTimelineItemGeometry(
                startOffset:nil,endOffset:4,leadingInset:50,dayWidth:dayWidth
            ))
            let route = try XCTUnwrap(projectTimelineDependencyRoute(
                source:source,target:target,sourceY:40,targetY:100,
                clipRect:clipRect,metrics:metrics
            ))

            assertFinalSegmentMatchesArrow(route)
            assertRoute(route,isInside:clipRect,metrics:metrics)
            XCTAssertLessThanOrEqual(route.arrowVertices.map(\.x).max() ?? .infinity,
                                     target.minX-metrics.clearance)
        }
    }

    func testClippingSelectsLeftDetourOrRejectsRouteWithoutACorridor() throws {
        let metrics = ProjectTimelineDependencyMetrics()
        let clipRect = CGRect(x:0,y:0,width:180,height:140)
        let source = ProjectTimelineItemGeometry(midX:150,width:20,kind:.interval)
        let target = ProjectTimelineItemGeometry(midX:100,width:20,kind:.interval)
        let leftRoute = try XCTUnwrap(projectTimelineDependencyRoute(
            source:source,target:target,sourceY:40,targetY:100,clipRect:clipRect,
            avoidanceMaxX:170,metrics:metrics
        ))

        XCTAssertEqual(leftRoute.points.count,6)
        XCTAssertLessThan(leftRoute.points[1].x,source.minX)
        XCTAssertEqual(leftRoute.arrowTip.x,target.minX-metrics.clearance,accuracy:0.0001)
        assertFinalSegmentMatchesArrow(leftRoute)
        assertRoute(leftRoute,isInside:clipRect,metrics:metrics)

        XCTAssertNil(projectTimelineDependencyRoute(
            source:source,target:target,sourceY:40,targetY:100,clipRect:clipRect,
            avoidanceMinX:10,avoidanceMaxX:170,metrics:metrics
        ))
        XCTAssertNil(projectTimelineDependencyRoute(
            source:source,target:target,sourceY:3,targetY:100,clipRect:clipRect,
            metrics:metrics
        ))
    }

    private func assertFinalSegmentMatchesArrow(
        _ route:ProjectTimelineDependencyRoute,
        file:StaticString = #filePath,line:UInt = #line
    ) {
        guard route.points.count >= 2 else {
            XCTFail("Маршрут должен содержать финальный сегмент.",file:file,line:line)
            return
        }
        let finalDelta = route.points[route.points.count-1].x-route.points[route.points.count-2].x
        XCTAssertGreaterThan(finalDelta*route.arrowDirection,0,file:file,line:line)
    }

    private func assertRoute(
        _ route:ProjectTimelineDependencyRoute,isInside clipRect:CGRect,
        metrics:ProjectTimelineDependencyMetrics,
        file:StaticString = #filePath,line:UInt = #line
    ) {
        for point in route.points+route.arrowVertices {
            XCTAssertGreaterThanOrEqual(point.x,clipRect.minX+metrics.clipPadding,file:file,line:line)
            XCTAssertLessThanOrEqual(point.x,clipRect.maxX-metrics.clipPadding,file:file,line:line)
            XCTAssertGreaterThanOrEqual(point.y,clipRect.minY+metrics.clipPadding,file:file,line:line)
            XCTAssertLessThanOrEqual(point.y,clipRect.maxY-metrics.clipPadding,file:file,line:line)
        }
    }
}

final class ProjectPlanningHelperTests:XCTestCase {
    func testClosingStageCountsEveryUnfinishedLeafRegardlessOfWorkflowState() {
        func task(_ id:Int64,status:String = "todo",parent:Int64? = nil) -> PlannerTask {
            PlannerTask(
                id:id,
                input:TaskInput(title:"Task \(id)",project:"IT",result:"",minutes:30,priority:2,due_date:""),
                status:status,
                parent_task_id:parent
            )
        }

        let tasks = [
            task(1),                    // container: excluded
            task(2,parent:1),           // unfinished executable child
            task(3),                    // unfinished root leaf
            task(4,status:"done"),      // completed
            task(5,status:"archived")  // hidden
        ]
        XCTAssertEqual(projectUnfinishedExecutionTaskCount(tasks),2)
    }

    func testIntervalDistinguishesUnscheduledMilestoneRangeAndInvalidValues() throws {
        XCTAssertEqual(
            ProjectTaskInterval(taskID:1,startDate:"",dueDate:"").kind,
            .unscheduled
        )
        let automaticDeadline = ProjectTaskInterval(taskID:2,startDate:"",dueDate:"2026-09-12")
        XCTAssertEqual(automaticDeadline.kind,.deadline,
                       "A legacy automatic due date is actionable work, not a milestone.")
        XCTAssertTrue(automaticDeadline.isDraggable)
        let shiftedAutomaticDeadline = try XCTUnwrap(automaticDeadline.shifted(byDays:2))
        XCTAssertEqual(shiftedAutomaticDeadline.startDate,"")
        XCTAssertEqual(shiftedAutomaticDeadline.dueDate,"2026-09-14")

        let deadline = ProjectTaskInterval(
            taskID:8,startDate:"",dueDate:"2026-09-12",scheduleMode:.task
        )
        XCTAssertEqual(deadline.kind,.deadline,
                       "An explicit task with only a due date is not a milestone.")
        let shiftedDeadline = try XCTUnwrap(deadline.shifted(byDays:1))
        XCTAssertEqual(shiftedDeadline.startDate,"")
        XCTAssertEqual(shiftedDeadline.dueDate,"2026-09-13")
        XCTAssertEqual(
            ProjectTaskInterval(
                taskID:9,startDate:"2026-09-11",dueDate:"2026-09-12",scheduleMode:.milestone
            ).kind,
            .invalid
        )

        let leapRange = ProjectTaskInterval(
            taskID:3,startDate:"2024-02-28",dueDate:"2024-02-29"
        )
        XCTAssertEqual(leapRange.kind,.range)
        let shiftedRange = try XCTUnwrap(leapRange.shifted(byDays:1))
        XCTAssertEqual(shiftedRange.startDate,"2024-02-29")
        XCTAssertEqual(shiftedRange.dueDate,"2024-03-01")

        XCTAssertEqual(
            ProjectTaskInterval(taskID:4,startDate:"2026-09-12",dueDate:"").kind,
            .invalid
        )
        XCTAssertEqual(
            ProjectTaskInterval(taskID:5,startDate:"2026-09-13",dueDate:"2026-09-12").kind,
            .invalid
        )
        XCTAssertEqual(
            ProjectTaskInterval(taskID:6,startDate:"2026-9-1",dueDate:"2026-09-12").kind,
            .invalid
        )
        XCTAssertNil(ProjectTaskInterval(taskID:7,startDate:"",dueDate:"").shifted(byDays:1))
    }

    func testDependencyCycleHelperFollowsSuccessorGraphAndTerminatesOnBadInput() {
        let dependencies = [
            TaskDependency(task_id:2,predecessor_task_id:1),
            TaskDependency(task_id:3,predecessor_task_id:2),
            TaskDependency(task_id:4,predecessor_task_id:3),
            TaskDependency(task_id:4,predecessor_task_id:3)
        ]
        XCTAssertTrue(projectDependencyWouldCreateCycle(
            taskID:1,predecessorID:4,dependencies:dependencies
        ))
        XCTAssertTrue(projectDependencyWouldCreateCycle(
            taskID:2,predecessorID:2,dependencies:dependencies
        ))
        XCTAssertFalse(projectDependencyWouldCreateCycle(
            taskID:4,predecessorID:1,dependencies:dependencies
        ))
        XCTAssertFalse(projectDependencyWouldCreateCycle(
            taskID:4,predecessorID:99,dependencies:dependencies
        ))
    }
}

final class ProjectOverviewStateTests:XCTestCase {
    private func note(id:Int64,projectID:Int64,title:String,status:ProjectNoteStatus = .active,
                      owner:String = "",participants:[String] = [],position:Int64,
                      createdAt:String = "",updatedAt:String = "") -> ProjectNote {
        ProjectNote(
            id:id,project_id:projectID,
            input:ProjectNoteInput(
                title:title,body:"Текст",kind:.general,status:status,owner:owner,
                participants:participants
            ),
            position:position,created_at:createdAt,updated_at:updatedAt
        )
    }

    private func material(id:Int64,projectID:Int64,name:String,position:Int64,
                          createdAt:String = "",updatedAt:String = "") -> ProjectMaterial {
        ProjectMaterial(
            id:id,project_id:projectID,
            input:ProjectMaterialInput(
                display_name:name,content_type:"application/pdf",byte_size:100,
                bookmark_data:Data([1]),last_known_path:"/tmp/\(name)",file_identity:"file-\(id)"
            ),
            position:position,created_at:createdAt,updated_at:updatedAt
        )
    }

    func testOverviewUsesOnlyCurrentProjectDataAndRealResponsibleFields() {
        let project = PlannerProject(id:10,name:"Платформа",owner:"  Анна  ")
        let stages = [
            ProjectStage(id:2,project_id:10,name:"Релиз",position:1,owner:"Мария"),
            ProjectStage(id:1,project_id:10,name:"Разработка",position:0,owner:"АННА"),
            ProjectStage(id:3,project_id:99,name:"Чужой этап",position:0,owner:"Чужой")
        ]
        let notes = [
            note(
                id:1,projectID:10,title:"Встреча",owner:" Игорь ",
                participants:["Участник встречи"],position:0,
                createdAt:"2026-09-14T08:00:00Z",updatedAt:"2026-09-14T09:00:00Z"
            ),
            note(
                id:2,projectID:10,title:"Решение",status:.resolved,owner:"мария",position:1,
                createdAt:"2026-09-14T10:00:00Z",updatedAt:"2026-09-14T11:00:00Z"
            ),
            note(id:3,projectID:10,title:"Архив",status:.archived,owner:"Скрытый",position:2),
            note(id:4,projectID:99,title:"Чужая заметка",owner:"Чужой",position:0)
        ]
        let materials = [
            material(
                id:2,projectID:10,name:"Новый.pdf",position:1,
                createdAt:"2026-09-14T11:00:00Z",updatedAt:"2026-09-14T12:00:00Z"
            ),
            material(
                id:1,projectID:10,name:"Старый.pdf",position:0,
                createdAt:"2026-09-14T07:00:00Z",updatedAt:"2026-09-14T08:00:00Z"
            ),
            material(id:3,projectID:99,name:"Чужой.pdf",position:0)
        ]
        let later = PlannerTask(
            id:1,input:TaskInput(title:"Позже",project:"Платформа",priority:1,due_date:"2026-09-20")
        )
        let sooner = PlannerTask(
            id:2,input:TaskInput(title:"Раньше",project:"Платформа",priority:3,due_date:"2026-09-18")
        )
        let archived = PlannerTask(
            id:3,input:TaskInput(title:"Архив",project:"Платформа"),status:"archived"
        )
        let foreign = PlannerTask(id:4,input:TaskInput(title:"Чужая",project:"Другой"))
        let planning = [
            TaskPlanning(task_id:2,project_id:10,assignee:"олег"),
            TaskPlanning(task_id:1,project_id:10,assignee:" Олег "),
            TaskPlanning(task_id:3,project_id:10,assignee:"Скрытый"),
            TaskPlanning(task_id:4,project_id:99,assignee:"Чужой")
        ]

        let state = ProjectOverviewState(
            projectName:"Платформа",project:project,
            summary:ProjectSummary(
                name:"Платформа",activeCount:2,completedCount:0,archivedCount:1,remainingMinutes:60
            ),
            stages:stages,notes:notes,materials:materials,
            tasks:[later,sooner,archived,foreign],taskPlanning:planning,
            actionableTasks:[later,foreign,sooner],readyTasks:[later,archived,foreign,sooner]
        )

        XCTAssertEqual(state.stages.map(\.id),[1,2])
        XCTAssertEqual(state.notes.map(\.id),[1,2])
        XCTAssertEqual(state.materials.map(\.id),[1,2])
        XCTAssertEqual(state.responsibleNames,["Анна","Мария","Олег","Игорь"])
        XCTAssertFalse(state.responsibleNames.contains("Участник встречи"),
                       "Meeting participants are context, not project team membership.")
        XCTAssertEqual(state.actionableTasks.map(\.id),[2,1])
        XCTAssertEqual(state.readyTasks.map(\.id),[2,1])
        XCTAssertEqual(state.nextSteps.map(\.id),[2,1])
        XCTAssertEqual(state.recentNotes.map(\.id),[2,1])
        XCTAssertEqual(state.recentMaterials.map(\.id),[2,1])
    }

    func testRecentChangesIgnoreInvalidTimestampsAndDoNotFabricateArchivedNotes() throws {
        let project = PlannerProject(
            id:10,name:"Платформа",created_at:"2026-09-14T00:00:00Z",
            updated_at:"2026-09-14T01:00:00Z"
        )
        let stage = ProjectStage(
            id:1,project_id:10,name:"Разработка",position:0,
            created_at:"2026-09-14T02:00:00Z",updated_at:"2026-09-14T03:00:00Z"
        )
        let completed = PlannerTask(
            id:1,input:TaskInput(title:"Готовая",project:"Платформа"),status:"done",
            created_at:"2026-09-14T02:00:00Z",updated_at:"не-дата",
            completed_at:"2026-09-14T05:00:00Z"
        )
        let invalid = PlannerTask(
            id:2,input:TaskInput(title:"Без времени",project:"Платформа"),
            created_at:"",updated_at:"не-дата"
        )
        let activeNote = note(
            id:1,projectID:10,title:"Решение",position:0,
            createdAt:"2026-09-14T02:00:00Z",updatedAt:"2026-09-14T04:00:00Z"
        )
        let archivedNote = note(
            id:2,projectID:10,title:"Скрытая",status:.archived,position:1,
            createdAt:"2026-09-14T08:00:00Z",updatedAt:"2026-09-14T09:00:00Z"
        )
        let document = material(
            id:1,projectID:10,name:"ТЗ.pdf",position:0,
            createdAt:"2026-09-14T02:00:00Z",updatedAt:"2026-09-14T06:00:00Z"
        )

        let state = ProjectOverviewState(
            projectName:"Платформа",project:project,
            summary:ProjectSummary(
                name:"Платформа",activeCount:1,completedCount:1,archivedCount:0,remainingMinutes:30
            ),
            stages:[stage],notes:[activeNote,archivedNote],materials:[document],
            tasks:[completed,invalid],
            taskPlanning:[
                TaskPlanning(
                    task_id:1,project_id:10,created_at:"2026-09-14T02:00:00Z",
                    updated_at:"2026-09-14T07:00:00Z"
                )
            ],
            actionableTasks:[invalid],readyTasks:[invalid]
        )

        XCTAssertEqual(state.recentChanges.map(\.kind),[.task,.material,.note,.stage,.project])
        XCTAssertEqual(state.recentChanges.map(\.title),["Готовая","ТЗ.pdf","Решение","Разработка","Платформа"])
        XCTAssertEqual(
            state.recentChanges.first?.changedAt,
            try XCTUnwrap(PlannerClock.timestampDate("2026-09-14T07:00:00Z"))
        )
        XCTAssertFalse(state.recentChanges.contains { $0.title == "Скрытая" })
        XCTAssertFalse(state.recentChanges.contains { $0.title == "Без времени" })
    }

    func testWorkloadGroupsExecutableTasksAndKeepsUnassignedWorkVisible() {
        let assigned = PlannerTask(
            id:1,input:TaskInput(
                title:"Интерфейс",project:"Платформа",minutes:45,due_date:"2026-09-15"
            )
        )
        let sameAssignee = PlannerTask(
            id:2,input:TaskInput(
                title:"API",project:"Платформа",minutes:30,due_date:"2026-09-16"
            )
        )
        let unassigned = PlannerTask(
            id:3,input:TaskInput(
                title:"Документация",project:"Платформа",minutes:20,due_date:"2026-09-17"
            )
        )
        let completed = PlannerTask(
            id:4,input:TaskInput(title:"Готово",project:"Платформа",minutes:90),status:"done"
        )

        let state = ProjectOverviewState(
            projectName:"Платформа",project:PlannerProject(id:10,name:"Платформа"),
            summary:ProjectSummary(
                name:"Платформа",activeCount:3,completedCount:1,archivedCount:0,
                remainingMinutes:95
            ),
            stages:[],notes:[],materials:[],tasks:[assigned,sameAssignee,unassigned,completed],
            taskPlanning:[
                TaskPlanning(task_id:1,project_id:10,assignee:" Мария "),
                TaskPlanning(task_id:2,project_id:10,assignee:"мария"),
                TaskPlanning(task_id:4,project_id:10,assignee:"Не считать")
            ],
            actionableTasks:[assigned,sameAssignee,unassigned],
            readyTasks:[assigned,sameAssignee,unassigned]
        )

        XCTAssertEqual(
            state.workloads,
            [
                ProjectOverviewWorkload(assignee:"Мария",taskCount:2,remainingMinutes:75),
                ProjectOverviewWorkload(assignee:nil,taskCount:1,remainingMinutes:20)
            ]
        )
        XCTAssertEqual(
            canonicalProjectPersonName(" Алёна "),canonicalProjectPersonName("алена")
        )
    }

    func testOverviewPrefersUUIDTeamAssignmentsAndKeepsSameNamedMembersSeparate() {
        let workspaceID = TeamEntityID(rawValue:UUID(uuidString:"10000000-0000-0000-0000-000000000001")!)
        let firstID = TeamEntityID(rawValue:UUID(uuidString:"20000000-0000-0000-0000-000000000001")!)
        let secondID = TeamEntityID(rawValue:UUID(uuidString:"20000000-0000-0000-0000-000000000002")!)
        let first = TeamMember(id:firstID,workspaceID:workspaceID,displayName:"Алексей")
        let second = TeamMember(id:secondID,workspaceID:workspaceID,displayName:"Алексей")
        let project = PlannerProject(id:10,name:"Платформа",owner:"Старый владелец")
        let firstTask = PlannerTask(
            id:1,input:TaskInput(title:"API",project:"Платформа",minutes:40)
        )
        let secondTask = PlannerTask(
            id:2,input:TaskInput(title:"UI",project:"Платформа",minutes:20)
        )
        let directory = TeamDirectory(
            members:[first,second],
            assignments:[
                ProjectTeamAssignment(
                    projectID:10,targetKind:.project,targetID:10,memberID:firstID,
                    responsibility:.projectOwner
                ),
                ProjectTeamAssignment(
                    projectID:10,targetKind:.task,targetID:1,memberID:firstID,
                    responsibility:.primaryAssignee
                ),
                ProjectTeamAssignment(
                    projectID:10,targetKind:.task,targetID:2,memberID:secondID,
                    responsibility:.primaryAssignee
                )
            ]
        )

        let state = ProjectOverviewState(
            projectName:"Платформа",project:project,
            summary:ProjectSummary(
                name:"Платформа",activeCount:2,completedCount:0,archivedCount:0,
                remainingMinutes:60
            ),
            stages:[],notes:[],materials:[],tasks:[firstTask,secondTask],
            taskPlanning:[
                TaskPlanning(task_id:1,project_id:10,assignee:"Старое имя 1"),
                TaskPlanning(task_id:2,project_id:10,assignee:"Старое имя 2")
            ],
            actionableTasks:[firstTask,secondTask],readyTasks:[firstTask,secondTask],
            teamDirectory:directory
        )

        XCTAssertEqual(state.responsibleNames,["Алексей"])
        XCTAssertFalse(state.responsibleNames.contains("Старый владелец"))
        XCTAssertEqual(Set(state.workloads.compactMap(\.memberID)),Set([firstID,secondID]))
        XCTAssertEqual(state.workloads.count,2,"Одинаковые имена не должны объединять UUID участников.")
        XCTAssertEqual(Set(state.workloads.map(\.id)).count,2)
        XCTAssertFalse(state.workloads.contains { $0.assignee?.contains("Старое имя") == true })
    }

    func testTypedWatcherWithoutPrimaryMakesWorkloadExplicitlyUnassigned() {
        let workspaceID = TeamEntityID(rawValue:UUID(uuidString:"10000000-0000-0000-0000-000000000002")!)
        let watcherID = TeamEntityID(rawValue:UUID(uuidString:"30000000-0000-0000-0000-000000000001")!)
        let task = PlannerTask(
            id:1,input:TaskInput(title:"Проверка",project:"Платформа",minutes:15)
        )
        let directory = TeamDirectory(
            members:[TeamMember(id:watcherID,workspaceID:workspaceID,displayName:"Наблюдатель")],
            assignments:[ProjectTeamAssignment(
                projectID:10,targetKind:.task,targetID:1,memberID:watcherID,responsibility:.watcher
            )]
        )
        let state = ProjectOverviewState(
            projectName:"Платформа",project:PlannerProject(id:10,name:"Платформа"),
            summary:ProjectSummary(
                name:"Платформа",activeCount:1,completedCount:0,archivedCount:0,
                remainingMinutes:15
            ),stages:[],notes:[],materials:[],tasks:[task],
            taskPlanning:[TaskPlanning(task_id:1,project_id:10,assignee:"Устаревший")],
            actionableTasks:[task],readyTasks:[task],teamDirectory:directory
        )

        XCTAssertEqual(state.workloads,[
            ProjectOverviewWorkload(assignee:nil,taskCount:1,remainingMinutes:15)
        ])
        XCTAssertTrue(state.responsibleNames.isEmpty)
    }
}

final class AppModelTests:XCTestCase {
    func testUserProfileNormalizesVisibleFieldsAndInitials() {
        let profile = PlannerUserProfile(
            displayName:"  Мария\nИванова  ",
            role:"  Руководитель   проекта ",
            workspaceName:"   "
        )

        XCTAssertEqual(profile.displayName,"Мария Иванова")
        XCTAssertEqual(profile.role,"Руководитель проекта")
        XCTAssertEqual(profile.workspaceName,PlannerProfilePreferences.defaultWorkspaceName)
        XCTAssertEqual(profile.initials,"МИ")
        XCTAssertEqual(profile.todayTitle,"Сегодня, Мария Иванова.")

        let anonymous = PlannerUserProfile(displayName:"",role:"",workspaceName:"")
        XCTAssertEqual(anonymous.visibleName,"Профиль")
        XCTAssertEqual(anonymous.visibleRole,"Настройки и данные")
        XCTAssertEqual(anonymous.initials,"П")
        XCTAssertEqual(anonymous.todayTitle,"План на сегодня")
    }

    func testUserProfileEnforcesStorageLimits() {
        let profile = PlannerUserProfile(
            displayName:String(repeating:"И",count:100),
            role:String(repeating:"Р",count:120),
            workspaceName:String(repeating:"П",count:120)
        )

        XCTAssertEqual(profile.displayName.count,PlannerUserProfile.displayNameLimit)
        XCTAssertEqual(profile.role.count,PlannerUserProfile.roleLimit)
        XCTAssertEqual(profile.workspaceName.count,PlannerUserProfile.workspaceNameLimit)
    }

    func testOnboardingStartPagePersistsAndFallsBackSafely() {
        XCTAssertEqual(PlannerProfilePreferences.onboardingStartPage(from:"today"),.today)
        XCTAssertEqual(PlannerProfilePreferences.onboardingStartPage(from:"tasks"),.tasks)
        XCTAssertEqual(PlannerProfilePreferences.onboardingStartPage(from:"projects"),.projects)
        XCTAssertEqual(PlannerProfilePreferences.onboardingStartPage(from:"unknown"),.projects)
    }

    func testOnboardingPolicyRequiresFreshReadyUnblockedProductionLaunch() {
        XCTAssertTrue(PlannerOnboardingPolicy.shouldPresent(
            completedVersion:0,isStandardLaunch:true,dataReady:true,hasBlockingPresentation:false
        ))
        XCTAssertFalse(PlannerOnboardingPolicy.shouldPresent(
            completedVersion:PlannerProfilePreferences.currentOnboardingVersion,
            isStandardLaunch:true,dataReady:true,hasBlockingPresentation:false
        ))
        XCTAssertFalse(PlannerOnboardingPolicy.shouldPresent(
            completedVersion:0,isStandardLaunch:false,dataReady:true,hasBlockingPresentation:false
        ))
        XCTAssertFalse(PlannerOnboardingPolicy.shouldPresent(
            completedVersion:0,isStandardLaunch:true,dataReady:false,hasBlockingPresentation:false
        ))
        XCTAssertFalse(PlannerOnboardingPolicy.shouldPresent(
            completedVersion:0,isStandardLaunch:true,dataReady:true,hasBlockingPresentation:true
        ))
        XCTAssertTrue(PlannerOnboardingPolicy.shouldRemainPresented(
            completedVersion:0,isStandardLaunch:true,hasCriticalBlocker:false
        ),"Transient reloads and automatic backups must not recreate the onboarding sheet.")
        XCTAssertFalse(PlannerOnboardingPolicy.shouldRemainPresented(
            completedVersion:0,isStandardLaunch:true,hasCriticalBlocker:true
        ))
    }

    func testLaunchPreparationKeepsFreshOnboardingPendingAcrossRelaunch() throws {
        let suiteName = "PlannerFreshOnboardingPolicyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suiteName))
        defer { defaults.removePersistentDomain(forName:suiteName) }

        PlannerOnboardingPolicy.prepareForLaunch(
            defaults:defaults,databaseExistedBeforeLaunch:false,isStandardLaunch:true
        )
        XCTAssertNil(defaults.object(forKey:PlannerProfilePreferences.onboardingVersionKey))
        XCTAssertTrue(defaults.bool(forKey:PlannerProfilePreferences.onboardingPendingFirstRunKey))

        PlannerOnboardingPolicy.prepareForLaunch(
            defaults:defaults,databaseExistedBeforeLaunch:true,isStandardLaunch:true
        )
        XCTAssertNil(defaults.object(forKey:PlannerProfilePreferences.onboardingVersionKey))

        let invalidSuiteName = "PlannerInvalidQAOnboardingPolicyTests-\(UUID().uuidString)"
        let invalidDefaults = try XCTUnwrap(UserDefaults(suiteName:invalidSuiteName))
        defer { invalidDefaults.removePersistentDomain(forName:invalidSuiteName) }

        PlannerOnboardingPolicy.prepareForLaunch(
            defaults:invalidDefaults,databaseExistedBeforeLaunch:true,isStandardLaunch:false
        )
        XCTAssertNil(invalidDefaults.object(forKey:PlannerProfilePreferences.onboardingVersionKey))
        XCTAssertFalse(invalidDefaults.bool(forKey:PlannerProfilePreferences.onboardingPendingFirstRunKey))

        let legacySuiteName = "PlannerLegacyOnboardingPolicyTests-\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName:legacySuiteName))
        defer { legacyDefaults.removePersistentDomain(forName:legacySuiteName) }

        PlannerOnboardingPolicy.prepareForLaunch(
            defaults:legacyDefaults,databaseExistedBeforeLaunch:true,isStandardLaunch:true
        )
        XCTAssertEqual(
            legacyDefaults.integer(forKey:PlannerProfilePreferences.onboardingVersionKey),
            PlannerProfilePreferences.currentOnboardingVersion
        )
    }

    func testAssistantPromptHasNoHardCodedOwnerName() {
        XCTAssertFalse(OllamaClient.systemPrompt.localizedCaseInsensitiveContains("Андрей"))
        XCTAssertTrue(OllamaClient.systemPrompt.contains("локальный помощник"))
    }

    @MainActor func testProjectOverviewKeepsPausedWorkVisibleButNotReady() {
        let model = AppModel(client:client,automaticallyOpen:false)
        model.projectRecords = [PlannerProject(id:1,name:"Пауза",state:.paused,owner:"Анна")]
        model.tasks = [
            PlannerTask(
                id:1,input:TaskInput(title:"Первая",project:"Пауза",minutes:45,due_date:"2026-09-14")
            ),
            PlannerTask(
                id:2,input:TaskInput(title:"Готовая",project:"Пауза",minutes:30),status:"done"
            )
        ]

        let state = model.projectOverviewState(named:"Пауза",today:"2026-09-14")

        XCTAssertEqual(state.summary.activeCount,1)
        XCTAssertEqual(state.summary.completedCount,1)
        XCTAssertEqual(state.actionableTasks.map(\.id),[1])
        XCTAssertTrue(state.readyTasks.isEmpty,"Paused-project work must not be offered as a ready next step.")
        XCTAssertTrue(state.nextSteps.isEmpty)
        XCTAssertEqual(state.responsibleNames,["Анна"])
    }

    @MainActor func testProjectSummariesUseSavedTasksWithoutCountingArchiveAsProgress() {
        let model = AppModel(client:client,automaticallyOpen:false)
        model.tasks = [
            PlannerTask(id:1,input:TaskInput(title:"Активная",project:"Альфа",minutes:45),status:"todo"),
            PlannerTask(id:2,input:TaskInput(title:"Готовая",project:"Альфа",minutes:30),status:"done"),
            PlannerTask(id:3,input:TaskInput(title:"Архивная",project:"Альфа",minutes:90),status:"archived"),
            PlannerTask(id:4,input:TaskInput(title:"Другая",project:"Бета",minutes:20),status:"todo"),
            PlannerTask(id:5,input:TaskInput(title:"Только архив",project:"Гамма",minutes:25),status:"archived")
        ]

        let alpha = model.projectSummaries.first { $0.name == "Альфа" }
        XCTAssertNotNil(alpha)
        guard let alpha else { return }
        XCTAssertEqual(alpha.activeCount,1)
        XCTAssertEqual(alpha.completedCount,1)
        XCTAssertEqual(alpha.archivedCount,1)
        XCTAssertEqual(alpha.remainingMinutes,45)
        XCTAssertEqual(alpha.plannedCount,2)
        XCTAssertEqual(alpha.progress,0.5,accuracy:0.0001)
        let gamma = model.projectSummaries.first { $0.name == "Гамма" }
        XCTAssertEqual(gamma?.plannedCount,0)
        XCTAssertEqual(gamma?.archivedCount,1)
        XCTAssertEqual(gamma?.hasOnlyArchivedTasks,true)
        XCTAssertEqual(gamma?.progress,0)

        model.projectRecords = [PlannerProject(id:1,name:"Пустой проект")]
        let empty = model.projectSummaries.first { $0.name == "Пустой проект" }
        XCTAssertEqual(empty?.plannedCount,0)
        XCTAssertEqual(empty?.archivedCount,0)
        XCTAssertEqual(empty?.hasOnlyArchivedTasks,false)
    }

    @MainActor func testProjectDashboardUsesOnlyExactSavedDataAndObjectiveAttentionRules() {
        let tasks = [
            PlannerTask(id:1,input:TaskInput(title:"Просрочена",project:"Альфа",due_date:"2026-09-11"),status:"todo"),
            PlannerTask(id:2,input:TaskInput(title:"Сегодня",project:"Альфа",due_date:"2026-09-12"),status:"todo"),
            PlannerTask(id:3,input:TaskInput(title:"Позже",project:"Альфа",due_date:"2026-09-20"),status:"todo"),
            PlannerTask(id:4,input:TaskInput(title:"Важная без срока",project:"Альфа",priority:1),status:"todo"),
            PlannerTask(id:5,input:TaskInput(title:"Готова",project:"Альфа",due_date:"2026-09-01"),status:"done"),
            PlannerTask(id:6,input:TaskInput(title:"Архив",project:"Альфа"),status:"archived"),
            PlannerTask(id:7,input:TaskInput(title:"Другой регистр",project:"альфа",due_date:"2026-09-10"),status:"todo"),
            PlannerTask(id:8,input:TaskInput(title:"Повреждённый срок",project:"Альфа",due_date:"не-дата"),status:"todo"),
            PlannerTask(id:9,input:TaskInput(title:"Готова без срока",project:"Альфа"),status:"done"),
            PlannerTask(id:10,input:TaskInput(title:"Неканонический срок",project:"Альфа",due_date:"2026-9-2"),status:"todo")
        ]

        let dashboard = ProjectDashboardState(project:"Альфа",tasks:tasks,today:"2026-09-12")

        XCTAssertEqual(dashboard.activeTasks.map(\.id),[1,2,3,4,8,10])
        XCTAssertEqual(dashboard.completedTasks.map(\.id),[5,9])
        XCTAssertEqual(dashboard.archivedTasks.map(\.id),[6])
        XCTAssertEqual(Set(dashboard.plannedTasks.map(\.id)),Set([1,2,3,4,5,8,9,10]))
        XCTAssertEqual(dashboard.withoutDeadlineTasks.map(\.id),[4,9])
        XCTAssertEqual(dashboard.invalidDeadlineTasks.map(\.id),[8,10])
        XCTAssertEqual(dashboard.overdueTasks.map(\.id),[1])
        XCTAssertEqual(dashboard.attentionTasks.map(\.id),[1,2,4,8,10])
        XCTAssertEqual(dashboard.nextTask?.id,1)
        XCTAssertEqual(dashboard.nearestDatedTask?.id,1)
        XCTAssertEqual(projectDeadlineBucket(tasks[3],today:"2026-09-12"),.withoutDeadline)
        XCTAssertEqual(projectDeadlineBucket(tasks[7],today:"2026-09-12"),.invalidDeadline)
        XCTAssertEqual(projectDeadlineBucket(tasks[9],today:"2026-09-12"),.invalidDeadline)
        XCTAssertNil(canonicalProjectDate(" 2026-09-12"))
        XCTAssertEqual(projectDeadlineBucket(PlannerTask(id:11,input:TaskInput(title:"Через неделю",due_date:"2026-09-19")),today:"2026-09-12"),.soon)
        XCTAssertEqual(projectDeadlineBucket(PlannerTask(id:12,input:TaskInput(title:"Через восемь дней",due_date:"2026-09-20")),today:"2026-09-12"),.later)
    }

    @MainActor func testProjectRoutesAndBreadcrumbsKeepProjectAndTaskMeaningDistinct() {
        let model = AppModel(client:client,automaticallyOpen:false)
        let task = PlannerTask(
            id:42,
            input:TaskInput(title:"Реализовать проекты и подзадачи",project:"Планировщик",minutes:120),
            status:"todo"
        )
        model.tasks = [task]

        model.showProject("Планировщик")
        XCTAssertEqual(model.page,.projects)
        XCTAssertEqual(model.projectPath,[.project("Планировщик")])
        XCTAssertEqual(model.projectBreadcrumbs,["Проекты","Планировщик"])
        XCTAssertEqual(model.currentProjectName,"Планировщик")
        XCTAssertEqual(model.suggestedProjectForNewTask,"Планировщик")

        model.tasks.append(PlannerTask(id:43,input:TaskInput(title:"Проект с совпадающим названием",project:"Проекты"),status:"todo"))
        model.showProject("Проекты")
        XCTAssertEqual(model.projectBreadcrumbs,["Проекты","Проекты"])

        model.showProject("Планировщик")

        model.showTaskDetails(task)
        XCTAssertEqual(model.projectPath,[.project("Планировщик"),.task(42)])
        XCTAssertEqual(model.projectBreadcrumbs,["Проекты","Планировщик","Реализовать проекты и подзадачи"])
    }

    @MainActor func testSubtasksHaveSeparateProgressWithoutInflatingProjectReadiness() {
        let model = AppModel(client:client,automaticallyOpen:false)
        let parent = PlannerTask(
            id:1,input:TaskInput(title:"Большая задача",project:"Планировщик",minutes:120),status:"todo"
        )
        let openChild = PlannerTask(
            id:2,input:TaskInput(title:"Первый шаг",project:"Планировщик",minutes:25),status:"todo",
            parent_task_id:1,subtask_position:0
        )
        let doneChild = PlannerTask(
            id:3,input:TaskInput(title:"Второй шаг",project:"Планировщик",minutes:30),status:"done",
            parent_task_id:1,subtask_position:1
        )
        let archivedChild = PlannerTask(
            id:4,input:TaskInput(title:"Лишний шаг",project:"Планировщик",minutes:45),status:"archived",
            parent_task_id:1,subtask_position:2
        )
        let standalone = PlannerTask(
            id:5,input:TaskInput(title:"Самостоятельная",project:"Планировщик",minutes:20),status:"todo"
        )
        model.tasks = [parent,openChild,doneChild,archivedChild,standalone]

        XCTAssertEqual(model.rootTasks.map(\.id),[1,5])
        XCTAssertEqual(model.activeTasks.map(\.id),[2,5],"A decomposed parent and completed/archived children must not enter the day plan.")
        XCTAssertEqual(model.subtasks(of:parent).map(\.id),[2,3])
        XCTAssertEqual(model.archivedSubtasks(of:parent).map(\.id),[4])
        XCTAssertEqual(model.subtaskProgress(of:parent),TaskProgress(completed:1,total:2))

        let summary = model.projectSummaries.first
        XCTAssertEqual(summary?.activeCount,2,"Project readiness counts only top-level deliverables.")
        XCTAssertEqual(summary?.completedCount,0)
        XCTAssertEqual(summary?.remainingMinutes,45,"Remaining effort uses actionable leaves without double counting the parent.")
    }

    @MainActor func testSearchBySubtaskReturnsItsParentWithContext() {
        let model = AppModel(client:client,automaticallyOpen:false)
        let parent = PlannerTask(id:10,input:TaskInput(title:"Запустить релиз",project:"Продукт"),status:"todo")
        let child = PlannerTask(
            id:11,input:TaskInput(title:"Проверить миграцию",project:"Продукт"),status:"todo",
            parent_task_id:10,subtask_position:0
        )
        model.tasks = [parent,child]
        model.search = "миграцию"

        XCTAssertEqual(model.filteredTasks.map(\.id),[10])
    }

    @MainActor func testSubtaskRouteIncludesParentAndBackReturnsToParent() {
        let model = AppModel(client:client,automaticallyOpen:false)
        let parent = PlannerTask(id:20,input:TaskInput(title:"Основная",project:"Проект"),status:"todo")
        let child = PlannerTask(
            id:21,input:TaskInput(title:"Конкретный шаг",project:"Проект"),status:"todo",
            parent_task_id:20,subtask_position:0
        )
        model.tasks = [parent,child]

        model.showTaskDetails(child)
        XCTAssertEqual(model.projectPath,[.project("Проект"),.task(20),.task(21)])
        XCTAssertEqual(model.projectBreadcrumbs,["Проекты","Проект","Основная","Конкретный шаг"])

        model.showParentOrProject(of:child)
        XCTAssertEqual(model.projectPath,[.project("Проект"),.task(20)])
    }

    @MainActor func testTaskDetailsCanonicalizeStaleTaskAndIgnoreUnknownID() {
        let model = AppModel(client:client,automaticallyOpen:false)
        let current = PlannerTask(id:7,input:TaskInput(title:"Текущая версия",project:"Новый проект"),status:"todo")
        let stale = PlannerTask(id:7,input:TaskInput(title:"Старая версия",project:"Старый проект"),status:"todo")
        model.tasks = [current]

        model.showTaskDetails(stale)
        XCTAssertEqual(model.projectPath,[.project("Новый проект"),.task(7)])
        XCTAssertEqual(model.projectBreadcrumbs,["Проекты","Новый проект","Текущая версия"])

        let unknown = PlannerTask(id:99,input:TaskInput(title:"Нет в модели",project:"Чужой проект"),status:"todo")
        model.showTaskDetails(unknown)
        XCTAssertEqual(model.projectPath,[.project("Новый проект"),.task(7)])
    }

    @MainActor func testProjectPathReconcilesMovedMissingTaskAndMissingProject() {
        let model = AppModel(client:client,automaticallyOpen:false)
        let task = PlannerTask(id:8,input:TaskInput(title:"Задача",project:"Новый проект"),status:"todo")
        model.tasks = [task]
        model.projectPath = [.project("Старый проект"),.task(8)]

        model.reconcileProjectPath()
        XCTAssertEqual(model.projectPath,[.project("Новый проект"),.task(8)])

        model.tasks = []
        model.reconcileProjectPath()
        XCTAssertTrue(model.projectPath.isEmpty)

        model.projectPath = [.project("Исчезнувший проект")]
        model.reconcileProjectPath()
        XCTAssertTrue(model.projectPath.isEmpty)
    }

    @MainActor func testOpeningProjectArchiveSetsOneConsistentTaskFilter() {
        let model = AppModel(client:client,automaticallyOpen:false)
        model.projectRecords = [
            PlannerProject(id:1,name:"Альфа",archived_at:"2026-09-21T10:00:00Z")
        ]
        model.tasks = [PlannerTask(id:1,input:TaskInput(title:"Архив",project:"Альфа"),status:"archived")]
        model.search = "старый запрос"
        model.taskStatus = .inProgress

        model.showArchivedTasks(in:"Альфа")

        XCTAssertEqual(model.page,.tasks)
        XCTAssertEqual(model.projectFilter,"Альфа")
        XCTAssertEqual(model.taskStatus,.archived)
        XCTAssertTrue(model.search.isEmpty)

        model.selectTaskStatus(.completed)
        XCTAssertEqual(model.taskStatus,.completed)
        XCTAssertTrue(model.projectFilter.isEmpty,"Выход из архива не должен оставлять скрытый архивный проект.")

        model.showTasks()
        XCTAssertEqual(model.page,.tasks)
        XCTAssertEqual(model.taskStatus,.inProgress)
        XCTAssertTrue(model.projectFilter.isEmpty)
    }

    @MainActor func testTaskListFiltersAllFiveEffectiveStatusesWithStablePrecedence() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("five-task-statuses.sqlite3")
        let inProgressID:Int64
        let testingID:Int64
        let manuallyBlockedID:Int64
        let dependencyBlockedID:Int64
        let otherProjectBlockedID:Int64
        let parentWithTestingChildID:Int64
        let testingChildID:Int64
        let completedID:Int64
        let archivedID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            inProgressID = try seed.addTask(TaskInput(title:"Выполняется",project:"Платформа"))
            testingID = try seed.addTask(TaskInput(title:"Проверяется",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:testingID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            manuallyBlockedID = try seed.addTask(TaskInput(title:"Ждёт доступ",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:manuallyBlockedID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Нет доступа к API",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            dependencyBlockedID = try seed.addTask(TaskInput(title:"Ждёт проверку",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:dependencyBlockedID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"",predecessorIDs:[testingID]
            )
            otherProjectBlockedID = try seed.addTask(TaskInput(title:"Ждёт доступ",project:"Инфраструктура"))
            _ = try seed.updateTaskPlanning(
                taskID:otherProjectBlockedID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Нет доступа к серверу",predecessorIDs:[]
            )
            parentWithTestingChildID = try seed.addTask(
                TaskInput(title:"Контейнер подзадач",project:"Платформа")
            )
            testingChildID = try seed.addSubtask(
                TaskInput(title:"Проверить подзадачу",project:"Платформа"),
                to:parentWithTestingChildID
            )
            _ = try seed.updateTaskPlanning(
                taskID:testingChildID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            completedID = try seed.addTask(TaskInput(title:"Завершена",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:completedID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Устаревшая причина",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            try seed.setStatus(id:completedID,status:"done")
            archivedID = try seed.addTask(TaskInput(title:"Архивная",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:archivedID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Устаревшая причина",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            try seed.setStatus(id:archivedID,status:"archived")
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        let expected:[TaskExecutionStatus:Set<Int64>] = [
            .inProgress:[inProgressID,parentWithTestingChildID],
            .testing:[testingID],
            .blocked:[manuallyBlockedID,dependencyBlockedID,otherProjectBlockedID],
            .completed:[completedID],
            .archived:[archivedID]
        ]
        for status in TaskExecutionStatus.allCases {
            model.taskStatus = status
            XCTAssertEqual(Set(model.filteredTasks.map(\.id)),expected[status],"Wrong tasks for \(status).")
            XCTAssertEqual(model.taskStatusCounts[status],expected[status]?.count)
            for task in model.filteredTasks {
                XCTAssertEqual(model.executionStatus(for:task),status)
            }
        }
        model.taskStatus = .testing
        XCTAssertEqual(model.filteredTasks.map(\.id),[testingID])
        XCTAssertFalse(model.filteredTasks.contains { $0.id == testingChildID },
                       "Общий список показывает семейства верхнего уровня, а не дублирует подзадачи.")

        model.taskStatus = .blocked
        model.projectFilter = "Платформа"
        model.search = "доступ"
        XCTAssertEqual(model.filteredTasks.map(\.id),[manuallyBlockedID])
        XCTAssertEqual(model.taskStatusCounts[.blocked],1)

        model.taskStatus = .inProgress
        model.projectFilter = "Платформа"
        model.search = "Проверить подзадачу"
        let presentation = model.taskListPresentation
        XCTAssertEqual(presentation.rows.map(\.id),[parentWithTestingChildID])
        XCTAssertEqual(presentation.rows.first?.matchingSubtask?.id,testingChildID)
        XCTAssertEqual(presentation.rows.first?.subtaskProgress.total,1)
        XCTAssertEqual(presentation.statusByTaskID[testingChildID],.testing)
    }

    @MainActor func testGlobalSearchRoutesArchivedProjectContentAndRejectsStaleActions() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("global-search-routes.sqlite3")
        let project:PlannerProject
        let taskID:Int64
        let note:ProjectNote
        let material:ProjectMaterial
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            project = try seed.createProject(input:ProjectInput(name:"Архивный проект")).project
            taskID = try seed.addTask(TaskInput(title:"Маршрут задачи",project:project.name))
            note = try seed.addProjectNote(
                input:ProjectNoteInput(title:"Маршрут заметки",body:"Проверяем переход."),
                to:project.id
            )
            material = try XCTUnwrap(seed.addProjectMaterials([
                try appMaterialInput(name:"route.pdf",path:"/private/route.pdf",identity:"route")
            ],to:project.id).first)
            _ = try seed.setProjectArchived(id:project.id,isArchived:true)
        }
        let fileClient = testMaterialFileClient(
            prepare:{ _ in throw ProjectMaterialFileError.missing },
            resolve:{ _ in .unavailable(.missing) }
        )
        let model = AppModel(
            storeURL:database,client:client,storeFactory:factory(for:database),
            materialFileClient:fileClient
        )
        let loaded = await waitUntil { model.dataReady && model.projectPlannings.count == 1 }
        XCTAssertTrue(loaded)

        model.showGlobalSearch = true
        model.openGlobalSearchAction(.project(projectID:project.id,name:project.name))
        XCTAssertFalse(model.showGlobalSearch)
        XCTAssertEqual(model.page,.projects)
        XCTAssertEqual(model.projectPath,[.project(project.name)])

        model.showGlobalSearch = true
        model.openGlobalSearchAction(.task(taskID:taskID,projectID:project.id,projectName:project.name))
        XCTAssertEqual(model.projectPath,[.project(project.name),.task(taskID)])

        model.showGlobalSearch = true
        model.openGlobalSearchAction(.note(noteID:note.id,projectID:project.id,projectName:project.name))
        XCTAssertEqual(
            model.pendingProjectContentRoute,
            ProjectContentRoute(projectName:project.name,destination:.notes,entityID:note.id)
        )

        model.showGlobalSearch = true
        model.openGlobalSearchAction(
            .material(materialID:material.id,projectID:project.id,projectName:project.name)
        )
        XCTAssertEqual(
            model.pendingProjectContentRoute,
            ProjectContentRoute(projectName:project.name,destination:.materials,entityID:material.id)
        )

        let staleActions:[GlobalSearchActionID] = [
            .project(projectID:project.id+100,name:project.name),
            .task(taskID:taskID+100,projectID:project.id,projectName:project.name),
            .note(noteID:note.id+100,projectID:project.id,projectName:project.name),
            .material(materialID:material.id+100,projectID:project.id,projectName:project.name)
        ]
        for action in staleActions {
            model.pendingProjectContentRoute = nil
            model.alert = nil
            model.showGlobalSearch = true
            model.openGlobalSearchAction(action)
            XCTAssertFalse(model.showGlobalSearch)
            XCTAssertNotNil(model.alert,String(describing:action))
            XCTAssertNil(model.pendingProjectContentRoute,String(describing:action))
        }
    }

    @MainActor func testDiscussionModelLifecycleSearchWatchReadAndStableDeepLink() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("discussion-model.sqlite3")
        let project:PlannerProject
        let taskID:Int64
        let stageID:Int64
        let foreignStageID:Int64
        let materialID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            project = try seed.createProject(input:ProjectInput(name:"Платформа обсуждений")).project
            taskID = try seed.addTask(TaskInput(title:"Собрать API",project:project.name))
            stageID = try seed.createProjectStage(
                input:ProjectStageInput(name:"Разработка"),to:project.id
            ).id
            let foreign = try seed.createProject(input:ProjectInput(name:"Чужой проект")).project
            foreignStageID = try seed.createProjectStage(
                input:ProjectStageInput(name:"Чужой этап"),to:foreign.id
            ).id
            materialID = try XCTUnwrap(seed.addProjectMaterials([
                try appMaterialInput(
                    name:"discussion-api.pdf",path:"/private/discussion-api.pdf",identity:"discussion"
                )
            ],to:project.id).first?.id)
        }
        let model = AppModel(
            storeURL:database,client:client,storeFactory:factory(for:database),
            materialFileClient:testMaterialFileClient(
                prepare:{ _ in throw ProjectMaterialFileError.missing },
                resolve:{ _ in .unavailable(.missing) }
            )
        )
        let loaded = await waitUntil {
            model.dataReady && model.projectDiscussionSnapshot(projectID:project.id) != nil
        }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.projectDiscussionSnapshot(projectID:project.id)?.comments,[])

        do {
            _ = try await model.addProjectComment(
                projectID:project.id,
                input:ProjectCommentInput(
                    body:"Эта запись должна откатиться",stageLinkIDs:[foreignStageID]
                )
            )
            XCTFail("Связь с этапом другого проекта должна быть отклонена.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("другого проекта"))
        }
        XCTAssertEqual(model.projectDiscussionSnapshot(projectID:project.id)?.comments,[])
        XCTAssertTrue(model.pendingDiscussionScopes.isEmpty)
        XCTAssertTrue(model.pendingDiscussionCommentIDs.isEmpty)
        XCTAssertNil(model.startupError)

        let root = try await model.addProjectComment(
            projectID:project.id,
            input:ProjectCommentInput(
                body:"Обсудим контракт поиска",taskID:taskID,taskLinkIDs:[taskID],
                stageLinkIDs:[stageID],materialLinkIDs:[materialID]
            )
        )
        XCTAssertTrue(model.canEditProjectComment(root))
        XCTAssertNil(model.projectCommentEditReason(root))
        let reply = try await model.addProjectComment(
            projectID:project.id,
            input:ProjectCommentInput(
                body:"Ответ с уточнением",taskID:taskID,parentCommentID:root.id
            )
        )
        XCTAssertEqual(reply.parentCommentID,root.id)
        let taskCommentIDs = model.projectComments(
            projectID:project.id,taskID:taskID
        ).map(\.id)
        XCTAssertEqual(taskCommentIDs.count,2)
        XCTAssertEqual(Set(taskCommentIDs),Set([root.id,reply.id]))

        var editedInput = root.input
        editedInput.body = "Обновлённый контракт глубокого перехода"
        let edited = try await model.updateProjectComment(root,input:editedInput)
        XCTAssertTrue(edited.isEdited)
        XCTAssertEqual(edited.taskLinkIDs,[taskID])
        XCTAssertEqual(edited.stageLinkIDs,[stageID])
        XCTAssertEqual(edited.materialLinkIDs,[materialID])
        let search = try await model.searchProjectComments(
            projectID:project.id,query:"глубокого перехода",taskID:taskID
        )
        XCTAssertEqual(search.map(\.comment.id),[root.id])

        try await model.setProjectDiscussionWatching(
            projectID:project.id,taskID:taskID,isWatching:true
        )
        XCTAssertEqual(
            model.projectDiscussionState(projectID:project.id,taskID:taskID)?.isWatching,true
        )
        try await model.markProjectDiscussionRead(
            projectID:project.id,taskID:taskID,throughCommentID:reply.id
        )
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id,taskID:taskID),0)

        let index = model.makeGlobalSearchIndex()
        let hit = try XCTUnwrap(index.search("глубокого перехода",scope:.discussions).first)
        XCTAssertEqual(
            hit.item.action,
            .comment(
                commentID:root.id,projectID:project.id,taskID:taskID,
                projectName:project.name
            )
        )
        model.openGlobalSearchAction(hit.item.action)
        XCTAssertEqual(
            model.pendingProjectContentRoute,
            ProjectContentRoute(
                projectName:project.name,destination:.discussions,
                commentID:root.id,taskID:taskID
            )
        )

        try await model.deleteProjectComment(edited)
        let deleted = try XCTUnwrap(
            model.projectComments(projectID:project.id).first(where:{ $0.id == root.id })
        )
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertTrue(model.makeGlobalSearchIndex().search("глубокого перехода").isEmpty)
        model.pendingProjectContentRoute = nil
        model.alert = nil
        model.openGlobalSearchAction(hit.item.action)
        XCTAssertNil(model.pendingProjectContentRoute)
        XCTAssertNotNil(model.alert)

        try await model.restoreProjectComment(deleted)
        let restored = try XCTUnwrap(
            model.projectComments(projectID:project.id).first(where:{ $0.id == root.id })
        )
        XCTAssertFalse(restored.isDeleted)
        let restoredSearch = try await model.searchProjectComments(
            projectID:project.id,query:"глубокого перехода",taskID:taskID
        )
        XCTAssertEqual(restoredSearch.map(\.comment.id),[root.id])

        let linkedMaterial = try XCTUnwrap(model.materials(in:project.name).first {
            $0.id == materialID
        })
        model.removeProjectMaterial(linkedMaterial)
        let materialLinkWasRemoved = await waitUntil {
            model.projectComments(projectID:project.id).first(where:{ $0.id == root.id })?
                .materialLinkIDs.isEmpty == true
        }
        XCTAssertTrue(materialLinkWasRemoved)
        let linkedStage = try XCTUnwrap(model.stages(in:project.name).first { $0.id == stageID })
        model.deleteProjectStage(linkedStage)
        let stageLinkWasRemoved = await waitUntil {
            model.projectComments(projectID:project.id).first(where:{ $0.id == root.id })?
                .stageLinkIDs.isEmpty == true
        }
        XCTAssertTrue(stageLinkWasRemoved)
        let cleaned = try XCTUnwrap(
            model.projectComments(projectID:project.id).first(where:{ $0.id == root.id })
        )
        var cleanedEdit = cleaned.input
        cleanedEdit.body += " после очистки ссылок"
        let savedAfterCleanup = try await model.updateProjectComment(cleaned,input:cleanedEdit)
        XCTAssertTrue(savedAfterCleanup.materialLinkIDs.isEmpty)
        XCTAssertTrue(savedAfterCleanup.stageLinkIDs.isEmpty)
    }

    @MainActor func testProjectDiscussionStateIsAggregateWhileTaskStateRemainsIndependent() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("discussion-aggregate-state.sqlite3")
        let project:PlannerProject
        let taskID:Int64
        let taskCommentID:TeamEntityID
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            project = try seed.createProject(input:ProjectInput(name:"Агрегат обсуждений")).project
            taskID = try seed.addTask(TaskInput(title:"Задача с веткой",project:project.name))
            let author = try seed.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
            _ = try seed.addProjectMember(projectID:project.id,memberID:author.id,role:.member)
            seed.setAuthorizationPrincipal(.member(author.id))
            _ = try seed.addProjectComment(
                projectID:project.id,input:ProjectCommentInput(body:"Проектный комментарий")
            )
            taskCommentID = try seed.addProjectComment(
                projectID:project.id,
                input:ProjectCommentInput(body:"Комментарий задачи",taskID:taskID)
            ).id
            seed.setAuthorizationPrincipal(.localAdministrator)
        }

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil {
            model.dataReady && model.projectDiscussionSnapshot(projectID:project.id) != nil
        }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id),2)
        XCTAssertNil(model.projectDiscussionState(projectID:project.id,taskID:taskID))

        _ = try await model.loadProjectDiscussion(projectID:project.id,taskID:taskID)
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id,taskID:taskID),1)
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id),2)

        try await model.markProjectDiscussionRead(
            projectID:project.id,taskID:taskID,throughCommentID:taskCommentID
        )
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id,taskID:taskID),0)
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id),2)

        try await model.markProjectDiscussionRead(projectID:project.id)
        XCTAssertEqual(model.projectDiscussionUnreadCount(projectID:project.id),0)
        try await model.setProjectDiscussionWatching(
            projectID:project.id,taskID:taskID,isWatching:true
        )
        XCTAssertEqual(
            model.projectDiscussionState(projectID:project.id,taskID:taskID)?.isWatching,true
        )
        XCTAssertEqual(model.projectDiscussionState(projectID:project.id)?.isWatching,false)
    }

    func testTerminationDecisionRequiresConfirmationOnlyForActiveRisk() {
        XCTAssertEqual(PlannerTerminationState().decision,.terminateImmediately)
        let risks:[PlannerTerminationState] = [
            PlannerTerminationState(hasUnsavedTaskEditorChanges:true),
            PlannerTerminationState(hasUnsavedProjectEditorChanges:true),
            PlannerTerminationState(hasUnsentChatText:true),
            PlannerTerminationState(isOpeningStore:true),
            PlannerTerminationState(isSavingTask:true),
            PlannerTerminationState(isSavingPlan:true),
            PlannerTerminationState(isChatBusy:true),
            PlannerTerminationState(hasPendingStoreMutation:true),
            PlannerTerminationState(hasPendingFileOperation:true)
        ]
        for state in risks {
            XCTAssertEqual(state.decision,.requestConfirmation)
            XCTAssertTrue(state.warningText.contains("Если выйти сейчас"))
        }
        XCTAssertTrue(
            PlannerTerminationState(hasPendingFileOperation:true)
                .warningText.contains("Операция с файлом ещё выполняется")
        )
    }

    @MainActor func testAppModelTerminationStateTracksEditorAndComposerWithoutStaleClear() {
        let model = AppModel(client:client,automaticallyOpen:false)
        XCTAssertEqual(model.terminationState.decision,.terminateImmediately)

        model.composer = "  Несохранённый текст  "
        XCTAssertTrue(model.terminationState.hasUnsentChatText)
        XCTAssertEqual(model.terminationState.decision,.requestConfirmation)
        model.composer = " \n "
        XCTAssertFalse(model.terminationState.hasUnsentChatText)

        model.editor = TaskEditorItem()
        XCTAssertTrue(model.terminationState.hasUnsavedTaskEditorChanges)
        XCTAssertEqual(model.terminationState.decision,.requestConfirmation)
        model.editor = nil

        let first = UUID(), second = UUID()
        model.updateTaskEditorDirty(true,editorID:first)
        model.updateTaskEditorDirty(true,editorID:second)
        model.taskEditorDidDisappear(editorID:first)
        XCTAssertTrue(model.hasUnsavedTaskEditorChanges,"A stale editor must not clear the current editor's dirty state.")
        model.taskEditorDidDisappear(editorID:second)
        XCTAssertFalse(model.hasUnsavedTaskEditorChanges)

        let stageEditor = UUID(), noteEditor = UUID()
        model.updateProjectEditorDirty(true,editorID:stageEditor)
        model.updateProjectEditorDirty(true,editorID:noteEditor)
        XCTAssertTrue(model.terminationState.hasUnsavedProjectEditorChanges)
        model.projectEditorDidDisappear(editorID:stageEditor)
        XCTAssertTrue(model.hasUnsavedProjectEditorChanges,
                      "One disappearing editor must not clear another project's unsaved state.")
        model.updateProjectEditorDirty(false,editorID:noteEditor)
        XCTAssertFalse(model.hasUnsavedProjectEditorChanges)
        XCTAssertEqual(model.terminationState.decision,.terminateImmediately)
    }

    func testLiveMaterialClientRoundTripsBookmarkUsesSafeFallbackAndRejectsLinks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let file = directory.appendingPathComponent("Техническое задание.txt")
        try Data("первая версия".utf8).write(to:file)

        let input = try ProjectMaterialFileClient.live.prepare(file)
        XCTAssertEqual(input.display_name,file.lastPathComponent)
        XCTAssertEqual(input.byte_size,Int64(Data("первая версия".utf8).count))
        XCTAssertFalse(input.bookmark_data.isEmpty)
        XCTAssertEqual(input.file_identity.split(separator:":").count,4)

        let stored = ProjectMaterial(id:1,project_id:1,input:input,position:0)
        let resolved = ProjectMaterialFileClient.live.resolve(stored)
        XCTAssertEqual(resolved.availability,.available)
        XCTAssertEqual(resolved.url?.standardizedFileURL,file.standardizedFileURL)

        var corruptInput = input
        corruptInput.bookmark_data = Data([0,1,2,3])
        let pathFallback = ProjectMaterialFileClient.live.resolve(
            ProjectMaterial(id:2,project_id:1,input:corruptInput,position:0)
        )
        XCTAssertEqual(pathFallback.availability,.available)
        XCTAssertNotNil(pathFallback.refreshedInput)

        let replacement = directory.appendingPathComponent("replacement.txt")
        try Data("совсем другой файл".utf8).write(to:replacement)
        try FileManager.default.removeItem(at:file)
        try FileManager.default.moveItem(at:replacement,to:file)
        let reusedPath = ProjectMaterialFileClient.live.resolve(
            ProjectMaterial(id:3,project_id:1,input:corruptInput,position:0)
        )
        XCTAssertNotEqual(reusedPath.availability,.available,
                          "A stale path occupied by another inode must never be opened.")

        let link = directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        XCTAssertThrowsError(try ProjectMaterialFileClient.live.prepare(link)) { error in
            XCTAssertEqual(error as? ProjectMaterialFileError,.symbolicLink)
        }
        XCTAssertThrowsError(try ProjectMaterialFileClient.live.prepare(directory)) { error in
            XCTAssertEqual(error as? ProjectMaterialFileError,.notRegularFile)
        }
    }

    @MainActor func testProjectMaterialAttachAllowsPartialSuccessWithoutDatabaseRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("materials.sqlite3")
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Проектная задача",project:"Документы",minutes:30))
        }
        let fileClient = testMaterialFileClient(
            prepare:{ url in
                if url.lastPathComponent == "folder" { throw ProjectMaterialFileError.notRegularFile }
                return try appMaterialInput(name:url.lastPathComponent,path:url.path,identity:url.lastPathComponent)
            },
            resolve:{ material in
                ProjectMaterialFileResolution(availability:.available,
                                              url:URL(fileURLWithPath:material.last_known_path),refreshedInput:nil)
            }
        )
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database),
                             materialFileClient:fileClient)
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.projects,["Документы"])

        model.attachProjectFiles([
            directory.appendingPathComponent("brief.pdf"),
            directory.appendingPathComponent("folder")
        ],to:"Документы")
        let attached = await waitUntil {
            !model.isProjectMaterialOperationPending(project:"Документы") && model.materials(in:"Документы").count == 1
        }
        XCTAssertTrue(attached)

        XCTAssertTrue(model.dataReady)
        XCTAssertNil(model.startupError)
        XCTAssertEqual(model.materials(in:"Документы").first?.display_name,"brief.pdf")
        XCTAssertEqual(try model.store?.allProjectMaterials().count,1)
        XCTAssertTrue(model.alert?.message.contains("folder") == true)
        XCTAssertEqual(model.pendingFileOperations,0)
    }

    @MainActor func testResolvedMaterialRefreshesPersistedMetadataWithoutChangingIdentity() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("stale-material.sqlite3")
        let original:ProjectMaterial
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Продукт",minutes:30))
            let project = try XCTUnwrap(seed.project(named:"Продукт"))
            original = try XCTUnwrap(seed.addProjectMaterials([
                try appMaterialInput(name:"old.pdf",path:"/old/old.pdf",identity:"stable")
            ],to:project.id).first)
        }
        let refreshed = try appMaterialInput(name:"new.pdf",path:"/new/new.pdf",identity:"stable")
        let fileClient = testMaterialFileClient(
            prepare:{ _ in refreshed },
            resolve:{ _ in
                ProjectMaterialFileResolution(availability:.available,
                                              url:URL(fileURLWithPath:"/new/new.pdf"),refreshedInput:refreshed)
            }
        )
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database),
                             materialFileClient:fileClient)
        let refreshedInModel = await waitUntil {
            model.projectMaterialAvailabilityByID[original.id] == .available &&
                model.projectMaterials.first?.last_known_path == "/new/new.pdf"
        }
        XCTAssertTrue(refreshedInModel)

        let persisted = try XCTUnwrap(model.store?.allProjectMaterials().first)
        XCTAssertEqual(persisted.id,original.id)
        XCTAssertEqual(persisted.project_id,original.project_id)
        XCTAssertEqual(persisted.created_at,original.created_at)
        XCTAssertEqual(persisted.last_known_path,"/new/new.pdf")
        XCTAssertNil(model.startupError)
    }

    @MainActor func testArchivedProjectMaterialOpensReadOnlyWithoutPersistingRefreshedMetadata() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("archived-stale-material.sqlite3")
        let original:ProjectMaterial
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.createProject(input:ProjectInput(name:"Архив",state:.active))
            let project = try XCTUnwrap(seed.project(named:"Архив"))
            original = try XCTUnwrap(seed.addProjectMaterials([
                try appMaterialInput(name:"old.pdf",path:"/old/old.pdf",identity:"stable")
            ],to:project.id).first)
            _ = try seed.setProjectArchived(id:project.id,isArchived:true)
        }
        let refreshed = try appMaterialInput(
            name:"moved.pdf",path:"/new/moved.pdf",identity:"stable"
        )
        let recorder = MaterialActionRecorder()
        let fileClient = testMaterialFileClient(
            prepare:{ _ in refreshed },
            resolve:{ _ in
                ProjectMaterialFileResolution(
                    availability:.available,
                    url:URL(fileURLWithPath:"/new/moved.pdf"),
                    refreshedInput:refreshed
                )
            },
            open:{ recorder.recordOpen($0) }
        )
        let model = AppModel(
            storeURL:database,client:client,storeFactory:factory(for:database),
            materialFileClient:fileClient
        )
        let resolved = await waitUntil {
            model.dataReady && model.projectMaterialAvailabilityByID[original.id] == .available
        }
        XCTAssertTrue(resolved)

        let visibleMaterial = try XCTUnwrap(model.projectMaterials.first)
        model.openProjectMaterial(visibleMaterial)
        let opened = await waitUntil {
            recorder.opened.count == 1 && !model.isProjectMaterialPending(visibleMaterial)
        }
        XCTAssertTrue(opened)
        XCTAssertEqual(recorder.opened.first?.path,"/new/moved.pdf")
        XCTAssertEqual(try model.store?.allProjectMaterials().first?.last_known_path,"/old/old.pdf",
                       "Read-only archive browsing must not rewrite material metadata.")
        XCTAssertNil(model.alert)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testOpenRevealRelinkAndUnlinkUseOneMaterialWithoutDeletingSource() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("material-actions.sqlite3")
        let source = directory.appendingPathComponent("source.pdf")
        let replacement = directory.appendingPathComponent("replacement.pdf")
        let sourceBytes = Data("source stays untouched".utf8)
        try sourceBytes.write(to:source)
        try Data("replacement".utf8).write(to:replacement)
        let original:ProjectMaterial
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Проект",minutes:30))
            let project = try XCTUnwrap(seed.project(named:"Проект"))
            original = try XCTUnwrap(seed.addProjectMaterials([
                try appMaterialInput(name:"source.pdf",path:source.path,identity:"source-id")
            ],to:project.id).first)
        }
        let recorder = MaterialActionRecorder()
        let fileClient = testMaterialFileClient(
            prepare:{ url in
                try appMaterialInput(name:url.lastPathComponent,path:url.path,identity:"replacement-id")
            },
            resolve:{ material in
                ProjectMaterialFileResolution(availability:.available,
                                              url:URL(fileURLWithPath:material.last_known_path),refreshedInput:nil)
            },
            open:{ recorder.recordOpen($0) },
            reveal:{ recorder.recordReveal($0) }
        )
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database),
                             materialFileClient:fileClient)
        let loaded = await waitUntil { model.dataReady && model.projectMaterials.count == 1 }
        XCTAssertTrue(loaded)

        model.openProjectMaterial(original)
        let opened = await waitUntil { recorder.opened.count == 1 && !model.isProjectMaterialPending(original) }
        XCTAssertTrue(opened)
        model.revealProjectMaterial(original)
        let revealed = await waitUntil { recorder.revealed.count == 1 && !model.isProjectMaterialPending(original) }
        XCTAssertTrue(revealed)
        XCTAssertEqual(recorder.opened.first?.standardizedFileURL,source.standardizedFileURL)
        XCTAssertEqual(recorder.revealed.first?.standardizedFileURL,source.standardizedFileURL)

        model.relinkProjectMaterial(original,to:replacement)
        let relinkedInModel = await waitUntil {
            !model.isProjectMaterialPending(original) &&
                model.projectMaterials.first?.last_known_path == replacement.path
        }
        XCTAssertTrue(relinkedInModel)
        let relinked = try XCTUnwrap(model.projectMaterials.first)
        XCTAssertEqual(relinked.id,original.id)
        XCTAssertEqual(relinked.project_id,original.project_id)

        model.removeProjectMaterial(relinked)
        let removed = await waitUntil { model.projectMaterials.isEmpty && !model.isProjectMaterialPending(relinked) }
        XCTAssertTrue(removed)
        XCTAssertTrue(FileManager.default.fileExists(atPath:source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:replacement.path))
        XCTAssertEqual(try Data(contentsOf:source),sourceBytes)
        XCTAssertTrue(try XCTUnwrap(model.store).allProjectMaterials().isEmpty)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testFailedRelinkRestoresMaterialAvailabilityInsteadOfStayingChecking() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("failed-relink.sqlite3")
        let original:ProjectMaterial
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Проект",minutes:30))
            let project = try XCTUnwrap(seed.project(named:"Проект"))
            original = try XCTUnwrap(seed.addProjectMaterials([
                try appMaterialInput(name:"missing.pdf",path:"/missing.pdf",identity:"missing-id")
            ],to:project.id).first)
        }
        let fileClient = testMaterialFileClient(
            prepare:{ _ in throw ProjectMaterialFileError.missing },
            resolve:{ _ in .unavailable(.missing) }
        )
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database),
                             materialFileClient:fileClient)
        let loaded = await waitUntil {
            model.dataReady && model.projectMaterialAvailability(for:original) == .missing
        }
        XCTAssertTrue(loaded)

        model.relinkProjectMaterial(original,to:directory.appendingPathComponent("still-missing.pdf"))
        let restored = await waitUntil {
            !model.isProjectMaterialPending(original) &&
                model.projectMaterialAvailability(for:original) == .missing
        }
        XCTAssertTrue(restored)
        XCTAssertTrue(model.alert?.message.contains("не находится") == true)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testLateFilePreparationCannotWriteAfterStoreSessionChanges() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("late-material.sqlite3")
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Проект",minutes:30))
        }
        let gate = MaterialPreparationGate()
        let fileClient = testMaterialFileClient(
            prepare:{ try gate.prepare($0) },
            resolve:{ _ in .unavailable(.missing) }
        )
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database),
                             materialFileClient:fileClient)
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        model.attachProjectFiles([directory.appendingPathComponent("late.pdf")],to:"Проект")
        let preparationStarted = await waitUntil { gate.started }
        XCTAssertTrue(preparationStarted)
        model.openStore()
        gate.release()

        let reopened = await waitUntil {
            model.dataReady && model.pendingFileOperations == 0 &&
                !model.isProjectMaterialOperationPending(project:"Проект")
        }
        XCTAssertTrue(reopened)
        XCTAssertTrue(model.projectMaterials.isEmpty)
        XCTAssertTrue(try XCTUnwrap(model.store).allProjectMaterials().isEmpty)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testProjectPlanningDerivedStateUsesManualAndUnfinishedPredecessors() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("planning-derived.sqlite3")
        let targetID:Int64
        let todoID:Int64
        let doneID:Int64
        let archivedID:Int64
        let successorID:Int64
        let foreignID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            targetID = try seed.addTask(TaskInput(title:"Целевая",project:"Запуск"))
            todoID = try seed.addTask(TaskInput(title:"Не завершена",project:"Запуск"))
            doneID = try seed.addTask(TaskInput(title:"Завершена",project:"Запуск"))
            archivedID = try seed.addTask(TaskInput(title:"Архивная незавершённая",project:"Запуск"))
            successorID = try seed.addTask(TaskInput(title:"Следующая",project:"Запуск"))
            foreignID = try seed.addTask(TaskInput(title:"Чужая",project:"Другой"))
            try seed.setStatus(id:doneID,status:"done")
            try seed.setStatus(id:archivedID,status:"archived")
            _ = try seed.updateTaskPlanning(
                taskID:targetID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Ждём согласование",
                predecessorIDs:[todoID,doneID,archivedID]
            )
            _ = try seed.addTaskDependency(taskID:successorID,predecessorID:targetID)
        }

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.projectPlannings.count == 2 }
        XCTAssertTrue(loaded)
        let target = try XCTUnwrap(model.task(id:targetID))
        let todo = try XCTUnwrap(model.task(id:todoID))
        let done = try XCTUnwrap(model.task(id:doneID))
        let archived = try XCTUnwrap(model.task(id:archivedID))
        let successor = try XCTUnwrap(model.task(id:successorID))
        let foreign = try XCTUnwrap(model.task(id:foreignID))

        XCTAssertEqual(
            model.blockedState(for:target),
            .manualAndDependencies(reason:"Ждём согласование",predecessorIDs:[todoID,archivedID].sorted())
        )
        XCTAssertEqual(Set(model.predecessors(of:target).map(\.id)),Set([todo.id,done.id,archived.id]))
        XCTAssertEqual(model.successors(of:target).map(\.id),[successor.id])
        XCTAssertFalse(model.availablePredecessors(for:target).contains(where:{ $0.id == todo.id }),
                       "Already selected predecessors belong in the selected list, not available choices.")
        XCTAssertFalse(model.availablePredecessors(for:target).contains(where:{ $0.id == successor.id }),
                       "A successor cannot become a predecessor because that would create a cycle.")
        XCTAssertFalse(model.availablePredecessors(for:target).contains(where:{ $0.id == foreign.id }))
        XCTAssertFalse(model.canAddDependency(predecessor:successor,successor:target))
        XCTAssertFalse(model.canAddDependency(predecessor:foreign,successor:target))
        XCTAssertFalse(model.canAddDependency(predecessor:todo,successor:target),
                       "Duplicate edges must not be offered as new dependencies.")
    }

    @MainActor func testProjectCreationMergesEmptySliceAndNavigatesWithoutReload() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-create.sqlite3")
        let existingProjectID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            existingProjectID = try seed.createProject(
                input:ProjectInput(name:"Существующий",goal:"Не менять")
            ).project.id
            _ = try seed.addTask(TaskInput(title:"Сохранённая задача",project:"Существующий"))
            _ = try seed.addProjectStage(name:"Сохранённый этап",to:existingProjectID)
        }
        let snapshots = SnapshotCallCounter()
        let model = AppModel(
            storeURL:database,client:client,storeFactory:factory(for:database),
            snapshotLoader:{ try snapshots.load(store:$0,day:$1) }
        )
        let loaded = await waitUntil { model.dataReady && model.projectPlannings.count == 1 }
        XCTAssertTrue(loaded)
        let unchangedPlanning = try XCTUnwrap(model.projectPlanning(named:"Существующий"))
        let unchangedTasks = model.tasks
        XCTAssertEqual(snapshots.calls,1)

        let input = ProjectInput(
            name:"  Новый продукт  ",goal:"  Выпустить MVP  ",
            definition_of_done:"  Приняты ключевые сценарии  ",state:.planned,
            planned_start_date:"2026-09-13",planned_end_date:"2026-10-31",
            accent:.purple,owner:"  Андрей  "
        )
        let initialStages = [
            ProjectStageInput(name:"Исследование",state:.active,accent:.teal,wip_limit:2),
            ProjectStageInput(name:"Разработка",state:.planned,accent:.purple,wip_limit:4)
        ]
        let saved = try await model.saveProject(
            project:nil,input:input,initialStages:initialStages
        )

        XCTAssertEqual(saved.input,try input.validated())
        XCTAssertEqual(snapshots.calls,1,"Creating a project should merge its slice without a full reload.")
        XCTAssertEqual(model.projectRecords.count,2)
        XCTAssertEqual(model.projectRecords.first(where:{ $0.id == saved.id }),saved)
        XCTAssertEqual(model.projectPlanning(named:"Существующий"),unchangedPlanning)
        XCTAssertEqual(model.tasks,unchangedTasks)
        let created = try XCTUnwrap(model.projectPlanning(named:"Новый продукт"))
        XCTAssertEqual(created.project,saved)
        XCTAssertEqual(created.stages.map(\.input),initialStages)
        XCTAssertEqual(created.stages.map(\.position),[0,1])
        XCTAssertTrue(created.tasks.isEmpty)
        XCTAssertTrue(created.task_planning.isEmpty)
        XCTAssertTrue(created.dependencies.isEmpty)
        XCTAssertTrue(created.notes.isEmpty)
        XCTAssertEqual(model.page,.projects)
        XCTAssertEqual(model.projectPath,[.project("Новый продукт")])
        XCTAssertEqual(model.currentProjectName,"Новый продукт")
        XCTAssertEqual(model.projectSummaries.first(where:{ $0.name == "Новый продукт" })?.plannedCount,0)
        XCTAssertEqual(model.toast,"Проект создан")
        XCTAssertFalse(model.isSavingProject)
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertNil(model.startupError)

        let persisted = try PlannerStore(url:database,backupBeforeNative:false)
        XCTAssertEqual(try persisted.project(named:"Новый продукт"),saved)
        XCTAssertEqual(try persisted.projectStages(projectID:saved.id).map(\.input),initialStages)
    }

    @MainActor func testProjectRenameReconcilesFiltersAndClearsDisplayedAllProjectsPlan() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-rename-all-plan.sqlite3")
        let day = PlannerClock.day()
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.createProject(input:ProjectInput(name:"Альфа"))
            _ = try seed.createProject(input:ProjectInput(name:"Бета"))
            _ = try seed.addTask(TaskInput(title:"Задача Альфы",project:"Альфа"))
            _ = try seed.addTask(TaskInput(title:"Задача Беты",project:"Бета"))
            _ = try seed.savePlan(PlanSettings(day:day,start:"10:00",end:"12:00",project:""))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.plan?.day == day }
        XCTAssertTrue(loaded)
        let project = try XCTUnwrap(model.projectRecord(named:"Альфа"))
        model.projectFilter = project.name
        model.planSettings.project = project.name

        var input = project.input
        input.name = "Гамма"
        _ = try await model.saveProject(project:project,input:input)

        XCTAssertEqual(model.projectFilter,"Гамма")
        XCTAssertEqual(model.planSettings.project,"Гамма")
        XCTAssertNil(model.plan,"An all-project plan includes the renamed project's stale membership.")
        XCTAssertNil(try PlannerStore(url:database,backupBeforeNative:false).plan(day:day))
    }

    @MainActor func testProjectRenameClearsDisplayedPlanScopedToRenamedProject() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-rename-affected-plan.sqlite3")
        let day = PlannerClock.day()
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.createProject(input:ProjectInput(name:"Альфа"))
            _ = try seed.addTask(TaskInput(title:"Задача Альфы",project:"Альфа"))
            _ = try seed.savePlan(PlanSettings(day:day,start:"10:00",end:"12:00",project:"Альфа"))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.plan?.project == "Альфа" }
        XCTAssertTrue(loaded)
        let project = try XCTUnwrap(model.projectRecord(named:"Альфа"))

        var input = project.input
        input.name = "Гамма"
        _ = try await model.saveProject(project:project,input:input)

        XCTAssertEqual(model.planSettings.project,"Гамма")
        XCTAssertNil(model.plan,"A plan scoped to the old project name must be rebuilt after a rename.")
        XCTAssertNil(try PlannerStore(url:database,backupBeforeNative:false).plan(day:day))
    }

    @MainActor func testProjectRenamePreservesDisplayedPlanScopedToAnotherProject() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-rename-unrelated-plan.sqlite3")
        let day = PlannerClock.day()
        let savedPlan:DayPlan
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.createProject(input:ProjectInput(name:"Альфа"))
            _ = try seed.createProject(input:ProjectInput(name:"Бета"))
            _ = try seed.addTask(TaskInput(title:"Задача Альфы",project:"Альфа"))
            _ = try seed.addTask(TaskInput(title:"Задача Беты",project:"Бета"))
            savedPlan = try seed.savePlan(
                PlanSettings(day:day,start:"10:00",end:"12:00",project:"Бета")
            )
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.plan == savedPlan }
        XCTAssertTrue(loaded)
        let project = try XCTUnwrap(model.projectRecord(named:"Альфа"))
        model.projectFilter = project.name

        var input = project.input
        input.name = "Гамма"
        _ = try await model.saveProject(project:project,input:input)

        XCTAssertEqual(model.projectFilter,"Гамма")
        XCTAssertEqual(model.planSettings.project,"Бета")
        XCTAssertEqual(model.plan,savedPlan,"Renaming an unrelated project must keep the visible plan intact.")
        XCTAssertEqual(try PlannerStore(url:database,backupBeforeNative:false).plan(day:day),savedPlan)
    }

    @MainActor func testProjectStateChangeClearsAffectedAndAllProjectsPlans() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-state-plan-invalidation.sqlite3")
        let affectedDay = PlannerClock.day()
        let globalDate = try XCTUnwrap(Calendar.current.date(byAdding:.day,value:1,to:Date()))
        let globalDay = PlannerClock.day(globalDate)
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.createProject(input:ProjectInput(name:"Альфа",state:.active))
            _ = try seed.createProject(input:ProjectInput(name:"Бета",state:.active))
            _ = try seed.addTask(TaskInput(title:"Задача Альфы",project:"Альфа"))
            _ = try seed.addTask(TaskInput(title:"Задача Беты",project:"Бета"))
            _ = try seed.savePlan(
                PlanSettings(day:affectedDay,start:"10:00",end:"12:00",project:"Альфа")
            )
            _ = try seed.savePlan(
                PlanSettings(day:globalDay,start:"10:00",end:"12:00",project:"")
            )
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.plan?.project == "Альфа" }
        XCTAssertTrue(loaded)
        let project = try XCTUnwrap(model.projectRecord(named:"Альфа"))

        var input = project.input
        input.state = .paused
        _ = try await model.saveProject(project:project,input:input)

        XCTAssertNil(model.plan,"Changing project eligibility invalidates its displayed plan.")
        XCTAssertEqual(model.planSettings.project,"",
                       "An inactive selected project falls back to planning across active projects.")
        let persisted = try PlannerStore(url:database,backupBeforeNative:false)
        XCTAssertNil(try persisted.plan(day:affectedDay))
        XCTAssertNil(try persisted.plan(day:globalDay))
    }

    @MainActor func testArchivedProjectsStayDiscoverableButLeaveOperationalCollections() {
        let model = AppModel(client:client,automaticallyOpen:false)
        model.projectRecords = [
            PlannerProject(id:1,name:"Активный"),
            PlannerProject(id:2,name:"Архивный",archived_at:"2026-09-19T12:00:00Z")
        ]
        model.tasks = [
            PlannerTask(id:1,input:TaskInput(title:"Рабочая",project:"Активный",minutes:30)),
            PlannerTask(id:2,input:TaskInput(title:"Скрытая",project:"Архивный",minutes:45))
        ]

        XCTAssertEqual(model.projects,["Активный"])
        XCTAssertEqual(model.projectSummaries.map(\.name),["Активный"])
        XCTAssertEqual(model.archivedProjectSummaries.map(\.name),["Архивный"])
        XCTAssertEqual(model.activeTasks.map(\.id),[1])
        XCTAssertEqual(model.filteredTasks.map(\.id),[1])

        model.showProject("Архивный")
        XCTAssertEqual(model.projectPath,[.project("Архивный")])
        XCTAssertEqual(model.dayPlanExclusionReason(for:model.tasks[1]),"Проект находится в архиве.")

        model.tasks[1].status = "archived"
        model.showArchivedTasks(in:"Архивный")
        XCTAssertEqual(model.page,.tasks)
        XCTAssertEqual(model.projectFilter,"Архивный")
        XCTAssertEqual(model.filteredTasks.map(\.id),[2],
                       "Архивные задачи должны оставаться доступными из read-only проекта.")
    }

    @MainActor func testProjectArchiveAndRestoreMergeOneSliceAndPreserveTaskData() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-lifecycle-archive.sqlite3")
        let taskID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.createProject(input:ProjectInput(name:"Альфа",state:.active))
            taskID = try seed.addTask(TaskInput(title:"Сохранить контекст",project:"Альфа",minutes:75))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let project = try XCTUnwrap(model.projectRecord(named:"Альфа"))
        model.showProject("Альфа")

        let archived = try await model.setProjectArchived(project,isArchived:true)

        XCTAssertTrue(archived.isArchived)
        XCTAssertTrue(model.projectPath.isEmpty)
        XCTAssertTrue(model.projects.isEmpty)
        XCTAssertEqual(model.archivedProjectRecords.map(\.name),["Альфа"])
        XCTAssertTrue(model.activeTasks.isEmpty)
        XCTAssertEqual(model.task(id:taskID)?.title,"Сохранить контекст")
        XCTAssertEqual(model.task(id:taskID)?.minutes,75)

        model.showArchivedTasks(in:"Альфа")
        XCTAssertEqual(model.projectFilter,"Альфа")
        try model.reload()
        let archiveFilterSurvivedReload = await waitUntil {
            !model.isReloading && model.projectFilter == "Альфа"
        }
        XCTAssertTrue(archiveFilterSurvivedReload,
                      "Перезагрузка не должна сбрасывать фильтр архивного проекта.")

        let restored = try await model.setProjectArchived(archived,isArchived:false)

        XCTAssertFalse(restored.isArchived)
        XCTAssertEqual(model.projects,["Альфа"])
        XCTAssertEqual(model.activeTasks.map(\.id),[taskID])
        let reopened = try PlannerStore(url:database,backupBeforeNative:false)
        XCTAssertFalse(try XCTUnwrap(reopened.project(named:"Альфа")).isArchived)
        XCTAssertEqual(try XCTUnwrap(reopened.tasks(includeArchived:true).first).status,"todo")
    }

    @MainActor func testProjectDuplicationMergesNewSliceAndOpensEditableCopy() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-duplicate.sqlite3")
        let sourceID:Int64
        let ownerID:TeamEntityID
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            let source = try seed.createProject(
                input:ProjectInput(name:"Платформа",goal:"Выпустить API",state:.paused),
                initialStages:[ProjectStageInput(name:"Разработка",state:.active)]
            )
            sourceID = source.project.id
            let stageID = try XCTUnwrap(source.stages.first?.id)
            let taskID = try seed.addTask(TaskInput(
                title:"Реализовать endpoint",project:"Платформа",minutes:90
            ))
            let note = try seed.addProjectNote(
                input:ProjectNoteInput(title:"ADR",body:"REST"),to:sourceID
            )
            let owner = try seed.createTeamMember(input:TeamMemberInput(displayName:"Андрей"))
            ownerID = owner.id
            _ = try seed.addProjectMember(projectID:sourceID,memberID:owner.id,role:.owner)
            _ = try seed.setTeamAssignment(
                projectID:sourceID,targetKind:.stage,targetID:stageID,
                responsibility:.stageOwner,memberID:owner.id
            )
            _ = try seed.setTeamAssignment(
                projectID:sourceID,targetKind:.task,targetID:taskID,
                responsibility:.primaryAssignee,memberID:owner.id
            )
            _ = try seed.setTeamAssignment(
                projectID:sourceID,targetKind:.note,targetID:note.id,
                responsibility:.noteOwner,memberID:owner.id
            )
            _ = try seed.addProjectComment(
                projectID:sourceID,
                input:ProjectCommentInput(body:"Обсудить API перед выпуском",taskID:taskID)
            )
            _ = try seed.setProjectArchived(id:sourceID,isArchived:true)
        }
        let snapshots = SnapshotCallCounter()
        let model = AppModel(
            storeURL:database,client:client,storeFactory:factory(for:database),
            snapshotLoader:{ try snapshots.load(store:$0,day:$1) }
        )
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let source = try XCTUnwrap(model.projectRecords.first(where:{ $0.id == sourceID }))

        let copied = try await model.duplicateProject(source)

        XCTAssertEqual(snapshots.calls,1,"Duplication should merge one project slice without a full reload.")
        XCTAssertEqual(copied.name,"Платформа — копия")
        XCTAssertFalse(copied.isArchived)
        XCTAssertEqual(copied.state,.paused)
        XCTAssertNotEqual(copied.id,sourceID)
        XCTAssertTrue(model.projectRecord(named:"Платформа")?.isArchived == true)
        XCTAssertEqual(model.projectRecords.count,2)
        XCTAssertEqual(model.currentProjectName,copied.name)
        XCTAssertEqual(model.projectPath,[.project(copied.name)])
        XCTAssertEqual(model.projectPlanning(named:copied.name)?.stages.map(\.name),["Разработка"])
        XCTAssertEqual(model.projectPlanning(named:copied.name)?.tasks.map(\.title),["Реализовать endpoint"])
        XCTAssertEqual(model.projectPlanning(named:copied.name)?.notes.map(\.title),["ADR"])
        let copiedDiscussion = try XCTUnwrap(model.projectDiscussionSnapshot(projectID:copied.id))
        XCTAssertEqual(copiedDiscussion.comments.map(\.body),["Обсудить API перед выпуском"])
        XCTAssertTrue(
            model.makeGlobalSearchIndex().search("обсудить API",scope:.discussions).contains {
                $0.item.projectName == copied.name
            },
            "Копия обсуждения должна немедленно войти в опубликованный глобальный поиск."
        )
        let copiedMemberships = model.teamDirectory.memberships.filter {
            $0.projectID == copied.id && !$0.metadata.isArchived
        }
        XCTAssertEqual(copiedMemberships.map(\.memberID),[ownerID],
                       "Копия должна немедленно появиться в опубликованном teamDirectory.")
        let copiedAssignments = model.teamDirectory.assignments.filter {
            $0.projectID == copied.id && $0.isActive
        }
        XCTAssertEqual(copiedAssignments.count,4)
        XCTAssertEqual(Set(copiedAssignments.map(\.memberID)),Set([ownerID]))
        let copiedPlanning = try XCTUnwrap(model.projectPlanning(named:copied.name))
        let copiedStageIDs = Set(copiedPlanning.stages.map(\.id))
        let copiedTaskIDs = Set(copiedPlanning.tasks.map(\.id))
        let copiedNoteIDs = Set(copiedPlanning.notes.map(\.id))
        for assignment in copiedAssignments {
            switch assignment.targetKind {
            case .project:XCTAssertEqual(assignment.targetID,copied.id)
            case .stage:XCTAssertTrue(copiedStageIDs.contains(assignment.targetID))
            case .task:XCTAssertTrue(copiedTaskIDs.contains(assignment.targetID))
            case .note:XCTAssertTrue(copiedNoteIDs.contains(assignment.targetID))
            }
        }
        XCTAssertEqual(model.toast,"Копия проекта «Платформа — копия» создана")
        XCTAssertFalse(model.isSavingProject)
        XCTAssertEqual(model.pendingStoreMutations,0)

        let persisted = try PlannerStore(url:database,backupBeforeNative:false)
        XCTAssertTrue(try XCTUnwrap(persisted.project(named:"Платформа")).isArchived)
        XCTAssertFalse(try XCTUnwrap(persisted.project(named:copied.name)).isArchived)
        XCTAssertEqual(try persisted.teamDirectory(),model.teamDirectory)
    }

    @MainActor func testProjectStageLifecycleAndAssignmentRefreshOneAtomicPlanningSnapshot() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("planning-stages.sqlite3")
        let taskID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            taskID = try seed.addTask(TaskInput(title:"Собрать релиз",project:"Продукт"))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        model.createProjectStage(in:"Продукт",name:"Исследование")
        let firstCreated = await waitUntil {
            !model.isPlanningPending(project:"Продукт") && model.stages(in:"Продукт").count == 1
        }
        XCTAssertTrue(firstCreated)
        model.createProjectStage(in:"Продукт",name:"Релиз")
        let secondCreated = await waitUntil {
            !model.isPlanningPending(project:"Продукт") && model.stages(in:"Продукт").count == 2
        }
        XCTAssertTrue(secondCreated)
        model.createProjectStage(in:"Продукт",name:"Разработка",at:1)
        let thirdCreated = await waitUntil {
            !model.isPlanningPending(project:"Продукт") && model.stages(in:"Продукт").count == 3
        }
        XCTAssertTrue(thirdCreated)
        XCTAssertEqual(model.stages(in:"Продукт").map(\.name),["Исследование","Разработка","Релиз"])

        var development = try XCTUnwrap(model.stages(in:"Продукт").first { $0.name == "Разработка" })
        model.renameProjectStage(development,to:"Реализация")
        let renamed = await waitUntil {
            !model.isPlanningPending(project:"Продукт") &&
                model.stages(in:"Продукт").contains { $0.name == "Реализация" }
        }
        XCTAssertTrue(renamed)
        let release = try XCTUnwrap(model.stages(in:"Продукт").first { $0.name == "Релиз" })
        model.moveProjectStage(release,direction:-1)
        let moved = await waitUntil { !model.isPlanningPending(project:"Продукт") }
        XCTAssertTrue(moved)
        XCTAssertEqual(model.stages(in:"Продукт").map(\.name),["Исследование","Релиз","Реализация"])

        let ordered = model.stages(in:"Продукт").reversed().map(\.id)
        model.reorderProjectStages(in:"Продукт",orderedIDs:Array(ordered))
        let reordered = await waitUntil { !model.isPlanningPending(project:"Продукт") }
        XCTAssertTrue(reordered)
        XCTAssertEqual(model.stages(in:"Продукт").map(\.name),["Реализация","Релиз","Исследование"])

        development = try XCTUnwrap(model.stages(in:"Продукт").first { $0.name == "Реализация" })
        let task = try XCTUnwrap(model.task(id:taskID))
        model.assignTask(task,to:development)
        let assigned = await waitUntil {
            !model.isPlanningPending(task:task) && model.planning(for:task)?.stage_id == development.id
        }
        XCTAssertTrue(assigned)

        model.assignTask(task,to:nil)
        let unassigned = await waitUntil {
            !model.isPlanningPending(task:task) && model.planning(for:task)?.stage_id == nil
        }
        XCTAssertTrue(unassigned)
        model.assignTask(task,to:development)
        let reassigned = await waitUntil {
            !model.isPlanningPending(task:task) && model.planning(for:task)?.stage_id == development.id
        }
        XCTAssertTrue(reassigned)

        model.deleteProjectStage(development)
        let deleted = await waitUntil {
            !model.isPlanningPending(project:"Продукт") && model.stages(in:"Продукт").count == 2
        }
        XCTAssertTrue(deleted)
        XCTAssertNil(model.planning(for:task)?.stage_id)
        XCTAssertNotNil(model.task(id:taskID),"Deleting a stage must never delete its tasks.")
        XCTAssertEqual(try model.store?.projectStages(projectID:development.project_id).map(\.position),[0,1])
        XCTAssertNil(model.startupError)
    }

    @MainActor func testRichStageAndProjectNoteLifecycleMergesOneProjectSlice() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-notes-lifecycle.sqlite3")
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Собрать MVP",project:"Платформа"))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        try await model.saveProjectStage(
            in:"Платформа",stage:nil,
            input:ProjectStageInput(
                name:"Разработка",goal:"Собрать рабочий инкремент",
                definition_of_done:"Сборка проходит CI и доступна тестировщикам"
            ),at:nil
        )
        try await model.saveProjectStage(
            in:"Платформа",stage:nil,input:ProjectStageInput(name:"Тестирование"),at:nil
        )
        var development = try XCTUnwrap(model.stages(in:"Платформа").first)
        XCTAssertEqual(development.goal,"Собрать рабочий инкремент")
        XCTAssertEqual(development.definition_of_done,"Сборка проходит CI и доступна тестировщикам")

        try await model.saveProjectStage(
            in:"Платформа",stage:development,
            input:ProjectStageInput(
                name:"Реализация",goal:"Готовый MVP",
                definition_of_done:"Все обязательные сценарии приняты"
            ),at:1
        )
        XCTAssertEqual(model.stages(in:"Платформа").map(\.name),["Тестирование","Реализация"])
        development = try XCTUnwrap(model.stages(in:"Платформа").last)
        XCTAssertEqual(development.goal,"Готовый MVP")

        try await model.saveProjectNote(
            in:"Платформа",note:nil,
            input:ProjectNoteInput(
                title:"API-контракт",body:"Зафиксировать версионирование публичных методов.",
                kind:.requirement,stage_id:development.id
            ),at:nil
        )
        try await model.saveProjectNote(
            in:"Платформа",note:nil,
            input:ProjectNoteInput(
                title:"Решение по кэшу",body:"Использовать локальный кэш только для чтения.",
                kind:.decision
            ),at:nil
        )
        XCTAssertEqual(model.notes(in:"Платформа").map(\.title),["API-контракт","Решение по кэшу"])

        var decision = try XCTUnwrap(model.notes(in:"Платформа").last)
        try await model.setProjectNotePinned(decision,true)
        decision = try XCTUnwrap(model.notes(in:"Платформа").first)
        XCTAssertEqual(decision.title,"Решение по кэшу","Pinned notes must lead without rewriting dense positions.")
        XCTAssertTrue(decision.is_pinned)

        var edited = decision.input
        edited.body = "Использовать локальный кэш только для чтения и очищать при смене версии."
        try await model.saveProjectNote(in:"Платформа",note:decision,input:edited,at:nil)
        decision = try XCTUnwrap(model.notes(in:"Платформа").first)
        XCTAssertTrue(decision.body.contains("смене версии"))
        XCTAssertEqual(model.projectPlanning(named:"Платформа")?.notes,model.notes(in:"Платформа").sorted {
            ($0.position,$0.id) < ($1.position,$1.id)
        },"The published note and planning data must come from the same returned project slice.")

        try await model.deleteProjectNote(decision)
        XCTAssertEqual(model.notes(in:"Платформа").map(\.title),["API-контракт"])
        XCTAssertFalse(model.projectNotesPending(in:"Платформа"))
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testProjectNoteArchiveRestoresDraftThroughAtomicModelMutation() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-note-archive.sqlite3")
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Собрать MVP",project:"Платформа"))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        try await model.saveProjectNote(
            in:"Платформа",note:nil,
            input:ProjectNoteInput(title:"Пустой черновик",status:.draft),at:nil
        )
        var note = try XCTUnwrap(model.notes(in:"Платформа").first)
        try await model.setProjectNoteArchived(note,true)
        note = try XCTUnwrap(model.notes(in:"Платформа").first)
        XCTAssertEqual(note.status,.archived)
        XCTAssertEqual(note.body,"")
        XCTAssertFalse(model.isProjectNotePending(note))

        try await model.setProjectNoteArchived(note,false)
        note = try XCTUnwrap(model.notes(in:"Платформа").first)
        XCTAssertEqual(note.status,.draft)
        XCTAssertEqual(note.body,"")
        XCTAssertFalse(model.isProjectNotePending(note))
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testProjectNoteSaveRejectsAConcurrentProjectMutationAndClearsPendingState() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-note-pending.sqlite3")
        let noteID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Проект"))
            let projectID = try XCTUnwrap(seed.project(named:"Проект")?.id)
            noteID = try seed.addProjectNote(
                input:ProjectNoteInput(title:"Исходная",body:"Исходный текст"),to:projectID
            ).id
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.notes(in:"Проект").count == 1 }
        XCTAssertTrue(loaded)
        let note = try XCTUnwrap(model.notes(in:"Проект").first { $0.id == noteID })
        let blocker = try SQLiteWriteBlocker(url:database)
        var changed = note.input
        changed.body = "Текст после ожидавшего сохранения"
        let save = Task { @MainActor in
            try await model.saveProjectNote(in:"Проект",note:note,input:changed,at:nil)
        }

        let becamePending = await waitUntil { model.isProjectNotePending(note) }
        XCTAssertTrue(becamePending)
        XCTAssertTrue(model.projectNotesPending(in:"Проект"))
        XCTAssertEqual(model.pendingStoreMutations,1)
        do {
            try await model.setProjectNotePinned(note,true)
            XCTFail("A second mutation of the same project must not race the in-flight save.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("уже сохраняется"))
        }

        blocker.release()
        _ = try await save.value
        XCTAssertFalse(model.isProjectNotePending(note))
        XCTAssertFalse(model.projectNotesPending(in:"Проект"))
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertEqual(model.notes(in:"Проект").first?.body,"Текст после ожидавшего сохранения")
    }

    @MainActor func testProjectNoteStorageFailureEntersRecoveryClearsPendingButKeepsDirtyEditor() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-note-recovery.sqlite3")
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Проект"))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let editorID = UUID()
        model.updateProjectEditorDirty(true,editorID:editorID)
        XCTAssertTrue(model.hasUnsavedProjectEditorChanges)
        try executeSQL(at:database,sql:"DROP TABLE project_notes")

        do {
            try await model.saveProjectNote(
                in:"Проект",note:nil,
                input:ProjectNoteInput(title:"Не сохранится",body:"Проверка восстановления"),at:nil
            )
            XCTFail("A persistent store failure must be returned to the editor.")
        } catch {
            XCTAssertNotNil(model.startupError)
        }
        XCTAssertFalse(model.dataReady)
        XCTAssertTrue(model.hasUnsavedProjectEditorChanges,
                      "Recovery must not hide the editor's still-copyable unsaved text from termination protection.")
        XCTAssertEqual(model.terminationState.decision,.requestConfirmation)
        XCTAssertTrue(model.pendingProjectNoteIDs.isEmpty)
        XCTAssertTrue(model.pendingPlanningProjectIDs.isEmpty)
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertEqual(model.projectPlannings.count,1,
                       "Runtime recovery must retain the last readable project snapshot behind the editor.")
        XCTAssertNotNil(model.recoveryError)
        XCTAssertTrue(model.hasRecoveryProtectedDraft)
    }

    @MainActor func testProjectStageValidationErrorReturnsToEditorWithoutRecoveryOrDirtyLoss() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("project-stage-validation.sqlite3")
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача",project:"Проект"))
            let projectID = try XCTUnwrap(seed.project(named:"Проект")?.id)
            _ = try seed.createProjectStage(
                input:ProjectStageInput(name:"Разработка",goal:"Собрать функцию"),to:projectID
            )
            _ = try seed.createProjectStage(input:ProjectStageInput(name:"Тестирование"),to:projectID)
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.stages(in:"Проект").count == 2 }
        XCTAssertTrue(loaded)
        let development = try XCTUnwrap(model.stages(in:"Проект").first)
        let editorID = UUID()
        model.updateProjectEditorDirty(true,editorID:editorID)

        do {
            try await model.saveProjectStage(
                in:"Проект",stage:development,
                input:ProjectStageInput(name:"тестирование",goal:"Не должно сохраниться"),at:nil
            )
            XCTFail("A case-insensitive duplicate stage name must be returned to the editor.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("уже существует"))
        }
        XCTAssertTrue(model.dataReady,"Validation errors must not enter storage recovery.")
        XCTAssertNil(model.startupError)
        XCTAssertNil(model.alert,"Awaiting editors present their own inline error.")
        XCTAssertTrue(model.hasUnsavedProjectEditorChanges)
        XCTAssertEqual(model.stages(in:"Проект").first?.name,"Разработка")
        XCTAssertEqual(model.stages(in:"Проект").first?.goal,"Собрать функцию")
        XCTAssertFalse(model.isPlanningPending(project:"Проект"))
        XCTAssertEqual(model.pendingStoreMutations,0)
    }

    @MainActor func testTaskEditorSavePersistsUnifiedStateAndReloadsModel() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-editor-unified-state.sqlite3")
        let taskID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            taskID = try seed.addTask(TaskInput(title:"Исходная задача",project:"Платформа",minutes:30))
            _ = try seed.updateTaskPlanning(
                taskID:taskID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Ждём стенд",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.review)
            )
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let current = try XCTUnwrap(model.task(id:taskID))
        let editor = TaskEditorItem(
            taskID:taskID,input:current.input,executionStatus:.blocked,
            workflowState:.review,manualBlockReason:"Ждём стенд"
        )
        model.editor = editor
        var edited = current.input
        edited.title = "Задача на тестировании"

        try await model.save(edited,editor:editor,stateChange:.testing)

        XCTAssertNil(model.editor)
        let reloaded = await waitUntil {
            guard let task = model.task(id:taskID) else { return false }
            return task.title == "Задача на тестировании" && model.planning(for:task)?.state == .testing
        }
        XCTAssertTrue(reloaded)
        XCTAssertEqual(model.task(id:taskID)?.title,"Задача на тестировании")
        XCTAssertEqual(model.task(id:taskID)?.status,"todo")
        let saved = try XCTUnwrap(model.task(id:taskID)).id
        XCTAssertEqual(model.planning(for:try XCTUnwrap(model.task(id:saved)))?.state,.testing)
        XCTAssertEqual(model.planning(for:try XCTUnwrap(model.task(id:saved)))?.manual_block_reason,"")
        XCTAssertFalse(model.isSavingTask)
        XCTAssertNil(model.alert)
    }

    @MainActor func testQuickStatusActionsUseUnifiedStateTransitions() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("quick-unified-state.sqlite3")
        let toggleID:Int64
        let archivedID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            toggleID = try seed.addTask(TaskInput(title:"Проверить релиз",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:toggleID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Ждём стенд",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            archivedID = try seed.addTask(TaskInput(title:"Вернуть задачу",project:"Платформа"))
            _ = try seed.updateTaskPlanning(
                taskID:archivedID,stageID:nil,startDate:"",dueDate:"",
                manualBlockReason:"Старая блокировка",predecessorIDs:[],
                details:TaskPlanningDetailsInput(state:.testing)
            )
            try seed.setStatus(id:archivedID,status:"archived")
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        model.toggle(try XCTUnwrap(model.task(id:toggleID)))
        let completed = await waitUntil {
            guard let task = model.task(id:toggleID) else { return false }
            return task.status == "done" &&
                model.planning(for:task)?.manual_block_reason == "" &&
                model.pendingStoreMutations == 0
        }
        XCTAssertTrue(completed)
        let completedTask = try XCTUnwrap(model.task(id:toggleID))
        XCTAssertEqual(model.planning(for:completedTask)?.state,.testing,
                       "Completion clears a manual blocker without discarding the workflow stage.")

        model.toggle(completedTask)
        let reopened = await waitUntil {
            guard let task = model.task(id:toggleID),let planning = model.planning(for:task) else { return false }
            return task.status == "todo" && planning.state == .in_progress &&
                planning.manual_block_reason.isEmpty && model.pendingStoreMutations == 0
        }
        XCTAssertTrue(reopened,
                      "Returning a completed task to work must also leave testing and clear a stale blocker.")

        model.restore(try XCTUnwrap(model.task(id:archivedID)))
        let restored = await waitUntil {
            guard let task = model.task(id:archivedID),let planning = model.planning(for:task) else { return false }
            return task.status == "todo" && planning.state == .testing &&
                planning.manual_block_reason == "Старая блокировка" && model.pendingStoreMutations == 0
        }
        XCTAssertTrue(restored,
                      "Restoring from the archive must preserve the workflow and blocker saved before archival.")
        XCTAssertNil(model.alert)
    }

    @MainActor func testQuickStateActionsDoNotOverwriteNewerPlanningValuesFromStaleRows() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("quick-state-preserves-planning.sqlite3")
        let toggleID:Int64
        let archiveID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            toggleID = try seed.addTask(TaskInput(
                title:"Завершить релиз",project:"Платформа",minutes:30,priority:2
            ))
            archiveID = try seed.addTask(TaskInput(
                title:"Отложить релиз",project:"Платформа",minutes:45,priority:3
            ))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        // These immutable rows intentionally remain stale while the planning
        // editor writes the estimate, priority and deadline into the store.
        // A quick state action must never send their old TaskInput back later.
        let staleToggle = try XCTUnwrap(model.task(id:toggleID))
        let staleArchive = try XCTUnwrap(model.task(id:archiveID))
        _ = try await model.saveTaskPlanning(
            staleToggle,stageID:nil,startDate:"",dueDate:"2026-10-22",
            manualBlockReason:"",predecessorIDs:[],details:TaskPlanningDetailsInput(),
            remainingMinutes:180,priority:1
        )

        model.toggle(staleToggle)
        let completedMutation = await waitUntil {
            model.task(id:toggleID)?.status == "done" && model.pendingStoreMutations == 0
        }
        XCTAssertTrue(completedMutation)
        let completed = try XCTUnwrap(model.task(id:toggleID))
        XCTAssertEqual(completed.minutes,180)
        XCTAssertEqual(completed.priority,1)
        XCTAssertEqual(completed.due_date,"2026-10-22")

        _ = try await model.saveTaskPlanning(
            staleArchive,stageID:nil,startDate:"",dueDate:"2026-11-07",
            manualBlockReason:"",predecessorIDs:[],details:TaskPlanningDetailsInput(),
            remainingMinutes:240,priority:2
        )

        model.archive(staleArchive)
        let archivedMutation = await waitUntil {
            model.task(id:archiveID)?.status == "archived" && model.pendingStoreMutations == 0
        }
        XCTAssertTrue(archivedMutation)
        let archived = try XCTUnwrap(model.task(id:archiveID))
        XCTAssertEqual(archived.minutes,240)
        XCTAssertEqual(archived.priority,2)
        XCTAssertEqual(archived.due_date,"2026-11-07")
        XCTAssertNil(model.alert)
    }

    @MainActor func testPlanningAndQuickStateWritesAreMutuallyExclusivePerTask() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-state-planning-arbitration.sqlite3")
        let planningFirstID:Int64
        let stateFirstID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            planningFirstID = try seed.addTask(TaskInput(
                title:"Сначала планирование",project:"Платформа",minutes:30
            ))
            stateFirstID = try seed.addTask(TaskInput(
                title:"Сначала статус",project:"Платформа",minutes:45
            ))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        let planningFirst = try XCTUnwrap(model.task(id:planningFirstID))
        let planningBlocker = try SQLiteWriteBlocker(url:database)
        let planningSave = Task { @MainActor in
            try await model.saveTaskPlanning(
                planningFirst,stageID:nil,startDate:"",dueDate:"2026-10-22",
                manualBlockReason:"",predecessorIDs:[],details:TaskPlanningDetailsInput(),
                remainingMinutes:180,priority:1
            )
        }
        let planningBecamePending = await waitUntil { model.isPlanningPending(task:planningFirst) }
        XCTAssertTrue(planningBecamePending)
        XCTAssertTrue(model.isTaskMutationPending(planningFirst),
                      "Quick actions must be disabled while this task's planning write is pending.")
        model.toggle(planningFirst)
        XCTAssertTrue(model.pendingTaskMutationIDs.isEmpty,
                      "A state write must not be queued behind an in-flight planning write with stale UI data.")
        planningBlocker.release()
        _ = try await planningSave.value
        XCTAssertEqual(model.task(id:planningFirstID)?.status,"todo")
        XCTAssertEqual(model.task(id:planningFirstID)?.minutes,180)

        let stateFirst = try XCTUnwrap(model.task(id:stateFirstID))
        let stateBlocker = try SQLiteWriteBlocker(url:database)
        model.toggle(stateFirst)
        let stateBecamePending = await waitUntil { model.pendingTaskMutationIDs.contains(stateFirstID) }
        XCTAssertTrue(stateBecamePending)
        XCTAssertFalse(model.canMutatePlanning(task:stateFirst),
                       "Planning controls must be disabled while a quick state write is pending.")
        do {
            _ = try await model.saveTaskPlanning(
                stateFirst,stageID:nil,startDate:"",dueDate:"2026-11-07",
                manualBlockReason:"",predecessorIDs:[],details:TaskPlanningDetailsInput(),
                remainingMinutes:240,priority:2
            )
            XCTFail("Planning must not race an in-flight state transition for the same task.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else {
                stateBlocker.release()
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("уже сохраняется"))
        }
        stateBlocker.release()
        let stateCompleted = await waitUntil {
            model.task(id:stateFirstID)?.status == "done" && model.pendingStoreMutations == 0
        }
        XCTAssertTrue(stateCompleted)
        XCTAssertEqual(model.task(id:stateFirstID)?.minutes,45)
        XCTAssertEqual(model.task(id:stateFirstID)?.due_date,"")
    }

    @MainActor func testAwaitedTaskPlanningSavePersistsAdvancedFieldsAndMergesOnlyChangedProject() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-planning-save.sqlite3")
        let targetID:Int64
        let predecessorID:Int64
        let stageID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            targetID = try seed.addTask(TaskInput(title:"Собрать API",project:"Платформа",minutes:30))
            predecessorID = try seed.addTask(TaskInput(title:"Согласовать контракт",project:"Платформа"))
            _ = try seed.addTask(TaskInput(title:"Неизменяемая",project:"Другой проект"))
            let projectID = try XCTUnwrap(seed.project(named:"Платформа")?.id)
            stageID = try seed.addProjectStage(name:"Разработка",to:projectID).id
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady && model.projectPlannings.count == 2 }
        XCTAssertTrue(loaded)
        let target = try XCTUnwrap(model.task(id:targetID))
        let foreignBefore = try XCTUnwrap(model.projectPlanning(named:"Другой проект"))
        let details = TaskPlanningDetailsInput(
            kind:.feature,state:.in_progress,assignee:"  Андрей  ",story_points:8,
            labels:["Backend","Срочно"],description:"  Реализовать контракт API и покрыть его тестами.  ",
            schedule_mode:.task
        )

        let changed = try await model.saveTaskPlanning(
            target,stageID:stageID,startDate:"",dueDate:"2026-09-21",
            manualBlockReason:"  Ждём тестовый стенд  ",predecessorIDs:[predecessorID],
            details:details,remainingMinutes:95,priority:3
        )

        XCTAssertEqual(changed,model.projectPlanning(named:"Платформа"))
        XCTAssertEqual(model.projectPlanning(named:"Другой проект"),foreignBefore,
                       "Saving one task must merge only its project slice.")
        XCTAssertEqual(model.projectPlannings.count,2)
        let savedTask = try XCTUnwrap(model.task(id:targetID))
        XCTAssertEqual(savedTask.minutes,95)
        XCTAssertEqual(savedTask.priority,3)
        XCTAssertEqual(savedTask.due_date,"2026-09-21")
        let saved = try XCTUnwrap(model.planning(for:savedTask))
        XCTAssertEqual(saved.stage_id,stageID)
        XCTAssertEqual(saved.start_date,"")
        XCTAssertEqual(saved.manual_block_reason,"Ждём тестовый стенд")
        XCTAssertEqual(saved.predecessor_ids,[predecessorID])
        XCTAssertEqual(saved.kind,.feature)
        XCTAssertEqual(saved.state,.in_progress)
        XCTAssertEqual(saved.assignee,"Андрей")
        XCTAssertEqual(saved.story_points,8)
        XCTAssertEqual(saved.labels,["Backend","Срочно"])
        XCTAssertEqual(saved.description,"Реализовать контракт API и покрыть его тестами.")
        XCTAssertEqual(saved.schedule_mode,.task)
        XCTAssertEqual(model.planningInterval(for:savedTask).kind,.deadline)
        XCTAssertFalse(model.isPlanningPending(task:savedTask))
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertNil(model.alert)
    }

    @MainActor func testTaskPlanningSaveValidatesStageDatesAndHierarchyBeforeWriting() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-planning-local-validation.sqlite3")
        let parentID:Int64
        let childID:Int64
        let peerID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            parentID = try seed.addTask(TaskInput(title:"Релиз",project:"Продукт",minutes:60))
            childID = try seed.addSubtask(TaskInput(title:"Собрать приложение",minutes:30),to:parentID)
            peerID = try seed.addTask(TaskInput(title:"Опубликовать приложение",project:"Продукт"))
            _ = try seed.addTaskDependency(taskID:peerID,predecessorID:childID)
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let parent = try XCTUnwrap(model.task(id:parentID))
        let child = try XCTUnwrap(model.task(id:childID))
        let before = try XCTUnwrap(model.projectPlanning(named:"Продукт"))
        let editorID = UUID()
        model.updateProjectEditorDirty(true,editorID:editorID)

        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:9_999,startDate:"",dueDate:"",manualBlockReason:"",
                predecessorIDs:[],details:TaskPlanningDetailsInput(),remainingMinutes:30,priority:2
            )
            XCTFail("A stale stage must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("этап"))
        }
        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:nil,startDate:"2026-09-22",dueDate:"2026-09-20",
                manualBlockReason:"",predecessorIDs:[],details:TaskPlanningDetailsInput(),
                remainingMinutes:30,priority:2
            )
            XCTFail("An inverted interval must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("дат") || message.contains("Дата"))
        }
        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
                predecessorIDs:[],details:TaskPlanningDetailsInput(schedule_mode:.milestone),
                remainingMinutes:30,priority:2
            )
            XCTFail("A milestone without a date must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("контрольной точки"))
        }
        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
                predecessorIDs:[parentID],details:TaskPlanningDetailsInput(),
                remainingMinutes:30,priority:2
            )
            XCTFail("A parent-child dependency must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("подзадач"))
        }
        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
                predecessorIDs:[peerID,peerID],details:TaskPlanningDetailsInput(),
                remainingMinutes:30,priority:2
            )
            XCTFail("Duplicate dependencies must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("повтор"))
        }
        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
                predecessorIDs:[peerID],details:TaskPlanningDetailsInput(),
                remainingMinutes:30,priority:2
            )
            XCTFail("A dependency cycle must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("цикл"))
        }
        do {
            _ = try await model.saveTaskPlanning(
                child,stageID:nil,startDate:"",dueDate:"",manualBlockReason:"",
                predecessorIDs:[],details:TaskPlanningDetailsInput(labels:["API","api"]),
                remainingMinutes:30,priority:2
            )
            XCTFail("Invalid advanced fields must be rejected before the store write.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("Метки"))
        }

        XCTAssertFalse(model.dependencyCandidates(for:child).contains(where:{ $0.id == parentID }))
        XCTAssertFalse(model.dependencyCandidates(for:child).contains(where:{ $0.id == peerID }))
        XCTAssertFalse(model.canAddDependency(predecessor:parent,successor:child))
        XCTAssertEqual(model.projectPlanning(named:"Продукт"),before)
        XCTAssertEqual(try model.store?.projectPlanning(projectID:before.project.id),before)
        XCTAssertTrue(model.dataReady,"Input errors must not enter storage recovery.")
        XCTAssertNil(model.startupError)
        XCTAssertNil(model.alert,"Awaiting editors render validation errors inline.")
        XCTAssertTrue(model.hasUnsavedProjectEditorChanges)
        XCTAssertFalse(model.isPlanningPending(project:"Продукт"))
        XCTAssertEqual(model.pendingStoreMutations,0)
    }

    @MainActor func testTaskPlanningSavePendingGuardRejectsSecondDraftWithoutLosingIt() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-planning-pending.sqlite3")
        let targetID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            targetID = try seed.addTask(TaskInput(title:"Опубликовать",project:"Релиз",minutes:30))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let target = try XCTUnwrap(model.task(id:targetID))
        let blocker = try SQLiteWriteBlocker(url:database)
        defer { blocker.release() }
        let firstSave = Task { @MainActor in
            try await model.saveTaskPlanning(
                target,stageID:nil,startDate:"",dueDate:"2026-09-20",
                manualBlockReason:"Первый черновик",predecessorIDs:[],
                details:TaskPlanningDetailsInput(
                    kind:.feature,state:.ready,description:"Первое описание",schedule_mode:.milestone
                ),
                remainingMinutes:45,priority:2
            )
        }
        let becamePending = await waitUntil { model.isPlanningPending(task:target) }
        XCTAssertTrue(becamePending)
        let secondReason = "Второй черновик — его нельзя потерять"
        let secondDetails = TaskPlanningDetailsInput(
            kind:.bug,state:.paused,assignee:"Ирина",story_points:5,labels:["Блокер"],
            description:"Второе несохранённое описание",schedule_mode:.task
        )
        do {
            _ = try await model.saveTaskPlanning(
                target,stageID:nil,startDate:"",dueDate:"2026-09-25",
                manualBlockReason:secondReason,predecessorIDs:[],details:secondDetails,
                remainingMinutes:80,priority:3
            )
            XCTFail("A second save in the same project must not race the pending transaction.")
        } catch let error as PlannerError {
            guard case .invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("уже сохраняется"))
        }
        XCTAssertEqual(secondReason,"Второй черновик — его нельзя потерять")
        XCTAssertEqual(secondDetails.assignee,"Ирина")
        XCTAssertTrue(model.isPlanningPending(task:target))

        blocker.release()
        _ = try await firstSave.value
        let refreshedTarget = try XCTUnwrap(model.task(id:targetID))
        let saved = try XCTUnwrap(model.planning(for:refreshedTarget))
        XCTAssertEqual(saved.due_date,"2026-09-20")
        XCTAssertEqual(saved.manual_block_reason,"Первый черновик")
        XCTAssertEqual(saved.kind,.feature)
        XCTAssertEqual(saved.description,"Первое описание")
        XCTAssertEqual(saved.schedule_mode,.milestone)
        XCTAssertFalse(model.isPlanningPending(task:target))
        XCTAssertEqual(model.pendingStoreMutations,0)
    }

    @MainActor func testTaskPlanningStorageFailureRollsBackAndPreservesDirtyEditorData() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-planning-recovery-v7.sqlite3")
        let targetID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            targetID = try seed.addTask(TaskInput(
                title:"Исходная задача",project:"Проект",minutes:30,priority:2,due_date:"2026-09-18"
            ))
            _ = try seed.updateTaskPlanning(
                taskID:targetID,stageID:nil,startDate:"",dueDate:"2026-09-18",
                manualBlockReason:"Исходная причина",predecessorIDs:[],
                details:TaskPlanningDetailsInput(kind:.task,state:.backlog,assignee:"Анна"),
                remainingMinutes:30,priority:2
            )
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let target = try XCTUnwrap(model.task(id:targetID))
        let beforePlanning = try XCTUnwrap(model.store?.taskPlanning(taskID:targetID))
        let beforeTask = try XCTUnwrap(model.store?.task(id:targetID))
        let editorID = UUID()
        model.updateProjectEditorDirty(true,editorID:editorID)
        let draftReason = "Текст, который должен остаться в форме"
        let draftDetails = TaskPlanningDetailsInput(
            kind:.bug,state:.in_progress,assignee:"Борис",story_points:13,labels:["Backend"],
            description:"Описание, которое остаётся в редакторе",schedule_mode:.task
        )
        try executeSQL(at:database,sql:"DROP TABLE events")

        do {
            _ = try await model.saveTaskPlanning(
                target,stageID:nil,startDate:"2026-09-19",dueDate:"2026-09-24",
                manualBlockReason:draftReason,predecessorIDs:[],details:draftDetails,
                remainingMinutes:120,priority:3
            )
            XCTFail("A persistent write failure must be returned to the planning editor.")
        } catch {
            XCTAssertNotNil(model.startupError)
        }

        XCTAssertFalse(model.dataReady)
        XCTAssertTrue(model.hasUnsavedProjectEditorChanges)
        XCTAssertEqual(model.terminationState.decision,.requestConfirmation)
        XCTAssertEqual(draftReason,"Текст, который должен остаться в форме")
        XCTAssertEqual(draftDetails.assignee,"Борис")
        XCTAssertEqual(draftDetails.description,"Описание, которое остаётся в редакторе")
        XCTAssertEqual(try model.store?.taskPlanning(taskID:targetID),beforePlanning,
                       "The v7 planning transaction must roll back every companion-table change.")
        XCTAssertEqual(try model.store?.task(id:targetID),beforeTask)
        XCTAssertTrue(model.pendingPlanningTaskIDs.isEmpty)
        XCTAssertTrue(model.pendingPlanningProjectIDs.isEmpty)
        XCTAssertEqual(model.pendingStoreMutations,0)
        XCTAssertEqual(model.projectPlannings.count,1)
        XCTAssertNotNil(model.recoveryError)
        XCTAssertTrue(model.hasRecoveryProtectedDraft)
    }

    @MainActor func testAtomicPlanningEditDependenciesAndDragPreserveIntervalSemantics() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("planning-edit.sqlite3")
        let targetID:Int64
        let firstID:Int64
        let secondID:Int64
        let foreignID:Int64
        let stage:ProjectStage
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            targetID = try seed.addTask(TaskInput(title:"Основная",project:"Редизайн"))
            firstID = try seed.addTask(TaskInput(title:"Макеты",project:"Редизайн"))
            secondID = try seed.addTask(TaskInput(title:"Контент",project:"Редизайн"))
            foreignID = try seed.addTask(TaskInput(title:"Чужая",project:"Маркетинг"))
            let project = try XCTUnwrap(seed.project(named:"Редизайн"))
            stage = try seed.addProjectStage(name:"Реализация",to:project.id)
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        var target = try XCTUnwrap(model.task(id:targetID))
        let first = try XCTUnwrap(model.task(id:firstID))
        let second = try XCTUnwrap(model.task(id:secondID))
        let foreign = try XCTUnwrap(model.task(id:foreignID))

        model.updateTaskPlanning(
            target,stageID:stage.id,startDate:"2026-09-10",dueDate:"2026-09-12",
            manualBlockReason:"Ждём доступ",predecessorIDs:[first.id]
        )
        let updated = await waitUntil {
            !model.isPlanningPending(task:target) && model.planning(for:target)?.start_date == "2026-09-10"
        }
        XCTAssertTrue(updated)
        target = try XCTUnwrap(model.task(id:targetID))
        XCTAssertEqual(target.due_date,"2026-09-12")
        XCTAssertEqual(model.planning(for:target)?.stage_id,stage.id)
        XCTAssertEqual(model.planning(for:target)?.predecessor_ids,[first.id])
        XCTAssertEqual(model.blockedState(for:target),.manualAndDependencies(
            reason:"Ждём доступ",predecessorIDs:[first.id]
        ))

        model.setTaskBlockedReason(target,reason:"Ждём новую сборку")
        let reasonChanged = await waitUntil {
            !model.isPlanningPending(task:target) &&
                model.planning(for:target)?.manual_block_reason == "Ждём новую сборку"
        }
        XCTAssertTrue(reasonChanged)
        target = try XCTUnwrap(model.task(id:targetID))
        XCTAssertEqual(model.blockedState(for:target),.manualAndDependencies(
            reason:"Ждём новую сборку",predecessorIDs:[first.id]
        ))

        model.updateTaskPlanning(
            target,stageID:stage.id,startDate:"",dueDate:"2026-09-20",
            manualBlockReason:"",predecessorIDs:[second.id]
        )
        let replaced = await waitUntil {
            !model.isPlanningPending(task:target) && model.planning(for:target)?.predecessor_ids == [second.id]
        }
        XCTAssertTrue(replaced)
        target = try XCTUnwrap(model.task(id:targetID))
        XCTAssertEqual(model.planningInterval(for:target).kind,.deadline)
        XCTAssertEqual(model.blockedState(for:target),.dependencies(predecessorIDs:[second.id]))

        model.rescheduleTask(target,byDays:2)
        let deadlineMoved = await waitUntil {
            !model.isPlanningPending(task:target) && model.task(id:targetID)?.due_date == "2026-09-22"
        }
        XCTAssertTrue(deadlineMoved)
        target = try XCTUnwrap(model.task(id:targetID))
        XCTAssertEqual(model.planning(for:target)?.start_date,"", "Dragging a deadline must only move its due date.")

        model.setTaskSchedule(target,startDate:"2026-09-18",dueDate:"2026-09-22")
        let rangeSaved = await waitUntil {
            !model.isPlanningPending(task:target) && model.planning(for:target)?.start_date == "2026-09-18"
        }
        XCTAssertTrue(rangeSaved)
        model.rescheduleTask(try XCTUnwrap(model.task(id:targetID)),byDays:-3)
        let rangeMoved = await waitUntil {
            !model.isPlanningPending(project:"Редизайн") && model.task(id:targetID)?.due_date == "2026-09-19"
        }
        XCTAssertTrue(rangeMoved)
        target = try XCTUnwrap(model.task(id:targetID))
        XCTAssertEqual(model.planning(for:target)?.start_date,"2026-09-15")

        model.removeTaskDependency(predecessor:second,successor:target)
        let removed = await waitUntil {
            !model.isPlanningPending(task:target) && model.planning(for:target)?.predecessor_ids.isEmpty == true
        }
        XCTAssertTrue(removed)
        XCTAssertEqual(model.blockedState(for:target),.unblocked)
        model.addTaskDependency(predecessor:first,successor:target)
        let added = await waitUntil {
            !model.isPlanningPending(task:target) && model.planning(for:target)?.predecessor_ids == [first.id]
        }
        XCTAssertTrue(added)

        let before = try XCTUnwrap(model.store?.taskPlanning(taskID:targetID))
        model.setTaskSchedule(target,startDate:"2026-09-30",dueDate:"2026-09-01")
        XCTAssertTrue(model.alert?.message.contains("Проверь даты") == true)
        XCTAssertFalse(model.isPlanningPending(task:target))
        XCTAssertEqual(try model.store?.taskPlanning(taskID:targetID),before)
        model.addTaskDependency(predecessor:foreign,successor:target)
        XCTAssertTrue(model.alert?.message.contains("другому проекту") == true)
        XCTAssertTrue(model.dataReady)
        XCTAssertNil(model.startupError)
    }

    @MainActor func testPlanningStorageFailureEntersRecoveryAndClearsPendingMutationState() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("planning-recovery.sqlite3")
        let targetID:Int64
        let predecessorID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            targetID = try seed.addTask(TaskInput(title:"Целевая",project:"Проект"))
            predecessorID = try seed.addTask(TaskInput(title:"Предыдущая",project:"Проект"))
        }
        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let target = try XCTUnwrap(model.task(id:targetID))
        let predecessor = try XCTUnwrap(model.task(id:predecessorID))

        try executeSQL(at:database,sql:"DROP TABLE task_dependencies")
        model.addTaskDependency(predecessor:predecessor,successor:target)
        let recovered = await waitUntil {
            model.startupError != nil && !model.isPlanningPending(project:"Проект") &&
                model.pendingStoreMutations == 0
        }
        XCTAssertTrue(recovered)
        XCTAssertFalse(model.dataReady)
        XCTAssertEqual(model.projectPlannings.count,1,
                       "A failed planning write must not erase the last successful in-memory snapshot.")
        XCTAssertNotNil(model.recoveryError)
    }

    func testAppSnapshotKeepsTaskAndPlanningDatesConsistentDuringConcurrentWrites() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("atomic-app-snapshot.sqlite3")
        let taskID:Int64
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            taskID = try seed.addTask(TaskInput(
                title:"Меняющийся срок",project:"Проект",due_date:"2026-09-10"
            ))
        }
        let reader = try PlannerStore(url:database,backupBeforeNative:false)
        let writer = try PlannerStore(url:database,backupBeforeNative:false)
        let writerTask = Task.detached {
            for index in 0..<500 {
                let day = index.isMultiple(of:2) ? "2026-09-10" : "2026-10-20"
                _ = try writer.setTaskSchedule(taskID:taskID,startDate:"",dueDate:day)
            }
        }

        for _ in 0..<250 {
            let snapshot = try AppModel.loadSnapshot(from:reader,day:"2026-09-12")
            let taskDue = try XCTUnwrap(snapshot.tasks.first { $0.id == taskID }?.due_date)
            let projectTaskDue = try XCTUnwrap(
                snapshot.projectPlanning.flatMap(\.tasks).first { $0.id == taskID }?.due_date
            )
            let planningDue = try XCTUnwrap(
                snapshot.projectPlanning.flatMap(\.task_planning).first { $0.task_id == taskID }?.due_date
            )
            XCTAssertEqual(taskDue,projectTaskDue)
            XCTAssertEqual(taskDue,planningDue)
        }
        try await writerTask.value
    }

    func testLaunchConfigurationDefaultsToProductionDatabase() {
        let configuration = PlannerLaunchConfiguration.parse(arguments:["/Applications/AndreyPlanner.app/Contents/MacOS/AndreyPlannerApp"])
        XCTAssertEqual(configuration,.standard)
        XCTAssertEqual(configuration.databaseURL.standardizedFileURL,PlannerStore.defaultURL.standardizedFileURL)
        XCTAssertNil(configuration.errorMessage)
        XCTAssertFalse(configuration.isQADatabase)
    }

    func testLaunchConfigurationAcceptsOnlyIsolatedTemporaryDatabase() throws {
        let qaDirectory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-parser-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:qaDirectory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:qaDirectory) }
        let validPath = qaDirectory.appendingPathComponent("planner.sqlite3").path
        XCTAssertTrue(FileManager.default.createFile(atPath:validPath,contents:Data()))
        let configuration = PlannerLaunchConfiguration.parse(arguments:["AndreyPlannerApp","--qa-database",validPath])
        XCTAssertEqual(configuration.databaseURL.path,URL(fileURLWithPath:validPath).standardizedFileURL.path)
        XCTAssertTrue(configuration.isQADatabase)

        for invalidPath in [
            "private/tmp/andreyplanner-qa-x/planner.sqlite3",
            "/private/tmp/andreyplanner-qa-x/../planner.sqlite3",
            "/private/tmp/andreyplanner-qa-x/not-planner.sqlite3",
            "/private/tmp/not-andreyplanner/planner.sqlite3",
            PlannerStore.defaultURL.path
        ] {
            let rejected = PlannerLaunchConfiguration.parse(arguments:["AndreyPlannerApp","--qa-database",invalidPath])
            XCTAssertNotNil(rejected.errorMessage,invalidPath)
            XCTAssertEqual(rejected.databaseURL.path,"/dev/null",invalidPath)
            XCTAssertFalse(rejected.isQADatabase,invalidPath)
        }
    }

    func testMalformedQALaunchFailsClosedInsteadOfFallingBackToProduction() {
        let malformedArguments = [
            ["AndreyPlannerApp","--qa-database"],
            ["AndreyPlannerApp","--qa-database=/private/tmp/andreyplanner-qa-x/planner.sqlite3"],
            ["AndreyPlannerApp","--qa-database","/private/tmp/andreyplanner-qa-a/planner.sqlite3",
             "--qa-database","/private/tmp/andreyplanner-qa-b/planner.sqlite3"]
        ]
        for arguments in malformedArguments {
            let rejected = PlannerLaunchConfiguration.parse(arguments:arguments)
            XCTAssertNotNil(rejected.errorMessage)
            XCTAssertNotEqual(rejected.databaseURL.standardizedFileURL,PlannerStore.defaultURL.standardizedFileURL)
            XCTAssertEqual(rejected.databaseURL.path,"/dev/null")
        }
    }

    func testQALaunchRejectsUserSymlinkEscape() throws {
        let identifier = UUID().uuidString
        let target = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-outside-\(identifier)",isDirectory:true)
        let link = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-link-\(identifier)",isDirectory:true)
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
        defer {
            try? FileManager.default.removeItem(at:link)
            try? FileManager.default.removeItem(at:target)
        }
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:target)

        let parsed = PlannerLaunchConfiguration.parse(arguments:[
            "AndreyPlannerApp","--qa-database",link.appendingPathComponent("planner.sqlite3").path
        ])
        XCTAssertTrue(parsed.isQADatabase)
        let secured = parsed.securedForLaunch()
        XCTAssertNotNil(secured.errorMessage)
        XCTAssertEqual(secured.databaseURL.path,"/dev/null")
    }

    func testQALaunchRejectsDatabaseFileSymlinkEscape() throws {
        let identifier = UUID().uuidString
        let target = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-outside-file-\(identifier).sqlite3")
        let directory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-file-link-\(identifier)",isDirectory:true)
        XCTAssertTrue(FileManager.default.createFile(atPath:target.path,contents:Data("not a database".utf8)))
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer {
            try? FileManager.default.removeItem(at:directory)
            try? FileManager.default.removeItem(at:target)
        }
        try FileManager.default.createSymbolicLink(
            at:directory.appendingPathComponent("planner.sqlite3"),
            withDestinationURL:target
        )

        let parsed = PlannerLaunchConfiguration.parse(arguments:[
            "AndreyPlannerApp","--qa-database",directory.appendingPathComponent("planner.sqlite3").path
        ])
        XCTAssertTrue(parsed.isQADatabase)
        let secured = parsed.securedForLaunch()
        XCTAssertNotNil(secured.errorMessage)
        XCTAssertEqual(secured.databaseURL.path,"/dev/null")
    }

    func testQALaunchRejectsHardLinkToProductionDatabaseIdentity() throws {
        let identifier = UUID().uuidString
        let productionLike = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-production-like-\(identifier).sqlite3")
        let directory = URL(fileURLWithPath:"/private/tmp",isDirectory:true)
            .appendingPathComponent("andreyplanner-qa-hard-link-\(identifier)",isDirectory:true)
        let qaURL = directory.appendingPathComponent("planner.sqlite3")
        XCTAssertTrue(FileManager.default.createFile(atPath:productionLike.path,contents:Data("production-like".utf8)))
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer {
            try? FileManager.default.removeItem(at:directory)
            try? FileManager.default.removeItem(at:productionLike)
        }
        try FileManager.default.linkItem(at:productionLike,to:qaURL)

        let parsed = PlannerLaunchConfiguration.parse(arguments:["AndreyPlannerApp","--qa-database",qaURL.path])
        XCTAssertTrue(parsed.isQADatabase)
        let secured = parsed.securedForLaunch(productionDatabaseURL:productionLike)
        XCTAssertNotNil(secured.errorMessage)
        XCTAssertEqual(secured.databaseURL.path,"/dev/null")
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("andrey-planner-appmodel-tests-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        return url
    }

    private func factory(for expectedURL:URL) -> AppStoreFactory {
        { receivedURL in
            guard receivedURL.standardizedFileURL == expectedURL.standardizedFileURL else {
                throw PlannerError.storage("AppModel attempted to open an unexpected database URL.")
            }
            return try PlannerStore(url:receivedURL,backupBeforeNative:false)
        }
    }

    private var client:AppModelClient {
        AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in ModelReply(reply:"Тестовый ответ",tasks:[]) }
        )
    }

    @MainActor private func waitUntil(timeout:TimeInterval = 5,
                                      _ condition:@escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        return condition()
    }

    private func executeSQL(at url:URL,sql:String) throws {
        var handle:OpaquePointer?
        guard sqlite3_open(url.path,&handle) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть временную тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle,5_000)
        guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
    }

    private func replacePlanJSON(at url:URL,day:String,json:String) throws {
        var handle:OpaquePointer?
        guard sqlite3_open(url.path,&handle) == SQLITE_OK, let handle else {
            throw PlannerError.storage("Не удалось открыть временную тестовую SQLite.")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle,5_000)
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(handle,"UPDATE plans SET plan_json=? WHERE day=?",-1,&statement,nil) == SQLITE_OK,
              let statement else { throw PlannerError.storage(String(cString:sqlite3_errmsg(handle))) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        guard json.withCString({ sqlite3_bind_text(statement,1,$0,-1,transient) }) == SQLITE_OK,
              day.withCString({ sqlite3_bind_text(statement,2,$0,-1,transient) }) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw PlannerError.storage(String(cString:sqlite3_errmsg(handle)))
        }
    }

    @MainActor func testInjectedStoreURLLoadsNormalState() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("injected.sqlite3")
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Только временная база",project:"Тест",minutes:25))
        }

        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let loaded = await waitUntil { !model.isOpeningStore && !model.isReloading }

        XCTAssertTrue(loaded)
        XCTAssertTrue(model.dataReady)
        XCTAssertNil(model.startupError)
        XCTAssertEqual(model.store?.url.standardizedFileURL,url.standardizedFileURL)
        XCTAssertEqual(model.databaseURL.standardizedFileURL,url.standardizedFileURL)
        XCTAssertEqual(model.dataDirectory.standardizedFileURL,directory.standardizedFileURL)
        XCTAssertEqual(model.tasks.map(\.title),["Только временная база"])
    }

    @MainActor func testSaveTeamMemberCreatesInRequestedWorkspace() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("team-member-workspace.sqlite3")
        let workspaceID = TeamEntityID(
            rawValue:UUID(uuidString:"f1000000-0000-0000-0000-000000000002")!
        )
        do { _ = try PlannerStore(url:database,backupBeforeNative:false) }
        let stamp = PlannerClock.now()
        try executeSQL(at:database,sql:"""
        INSERT INTO team_workspaces(id,name,created_at,updated_at,version,archived_at)
        VALUES('\(workspaceID.storageValue)','Второе пространство','\(stamp)','\(stamp)',1,NULL)
        """)

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        let saved = try await model.saveTeamMember(
            existing:nil,workspaceID:workspaceID,
            input:TeamMemberInput(displayName:"Участник второго пространства")
        )

        XCTAssertEqual(saved.workspaceID,workspaceID)
        XCTAssertEqual(model.teamDirectory.members.first { $0.id == saved.id }?.workspaceID,workspaceID)
        let reader = try PlannerStore(url:database,backupBeforeNative:false)
        XCTAssertEqual(try reader.teamDirectory().members.first { $0.id == saved.id }?.workspaceID,workspaceID)
    }

    @MainActor func testMergeTeamMembersUpdatesDirectoryFiltersAndPersistentHistoryWithoutReload() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("team-member-merge.sqlite3")
        let projectID:Int64
        let taskID:Int64
        let sourceID:TeamEntityID
        let survivorID:TeamEntityID
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            let project = try seed.createProject(input:ProjectInput(name:"Merge model")).project
            projectID = project.id
            let source = try seed.createTeamMember(input:TeamMemberInput(displayName:"Мария Иванова"))
            let survivor = try seed.createTeamMember(input:TeamMemberInput(
                displayName:"Мария И.",email:"survivor@example.test"
            ))
            sourceID = source.id
            survivorID = survivor.id
            _ = try seed.addProjectMember(projectID:project.id,memberID:source.id,role:.owner)
            _ = try seed.addProjectMember(projectID:project.id,memberID:survivor.id,role:.member)
            taskID = try seed.addTask(TaskInput(
                title:"Объединить карточки",project:project.name,result:"Одна личность"
            ))
            _ = try seed.setTaskTeamAssignment(
                projectID:project.id,taskID:taskID,
                assignment:TaskTeamAssignment(
                    primaryAssigneeID:source.id,watcherIDs:[source.id]
                )
            )
        }

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let tasksBefore = model.tasks
        model.taskAssigneeFilter = .member(sourceID)
        model.taskWatcherFilter = .member(sourceID)

        let result = try await model.mergeTeamMembers(from:sourceID,into:survivorID)

        XCTAssertEqual(result.preview.activeProjectCount,1)
        XCTAssertEqual(result.preview.activeMembershipCount,1)
        XCTAssertEqual(result.preview.activeAssignmentCount,3)
        XCTAssertEqual(result.preview.ownerTransferCount,1)
        XCTAssertEqual(result.directory,model.teamDirectory)
        XCTAssertEqual(model.tasks,tasksBefore,"Merge команды не должен требовать полной перезагрузки задач.")
        XCTAssertEqual(model.taskAssigneeFilter,.member(survivorID))
        XCTAssertEqual(model.taskWatcherFilter,.member(survivorID))
        XCTAssertEqual(model.toast,"Дубликат объединён; исходная карточка сохранена в истории")
        XCTAssertFalse(try XCTUnwrap(model.teamMember(id:sourceID)).isActive)
        XCTAssertEqual(try XCTUnwrap(model.teamMember(id:survivorID)).email,"survivor@example.test")
        XCTAssertTrue(model.teamDirectory.memberships.contains {
            $0.projectID == projectID && $0.memberID == sourceID &&
                $0.role == .owner && $0.metadata.isArchived
        })
        XCTAssertTrue(model.teamDirectory.assignments.contains {
            $0.projectID == projectID && $0.targetKind == .project &&
                $0.memberID == survivorID && $0.responsibility == .projectOwner && $0.isActive
        })
        XCTAssertTrue(model.teamDirectory.assignments.contains {
            $0.targetKind == .task && $0.targetID == taskID && $0.memberID == survivorID &&
                $0.responsibility == .primaryAssignee && $0.isActive
        })
        XCTAssertTrue(model.teamDirectory.assignments.contains {
            $0.targetKind == .task && $0.targetID == taskID && $0.memberID == survivorID &&
                $0.responsibility == .watcher && $0.isActive
        })

        let reader = try PlannerStore(url:database,backupBeforeNative:false)
        XCTAssertEqual(try reader.teamDirectory(),model.teamDirectory)
    }

    @MainActor func testWorkspaceDirectoryAndTaskFiltersUseOnlyPrimaryActiveWorkspace() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("workspace-scope.sqlite3")
        let secondaryWorkspaceID = TeamEntityID(
            rawValue:UUID(uuidString:"f2000000-0000-0000-0000-000000000002")!
        )
        let primaryMemberID:TeamEntityID
        let secondaryMemberID:TeamEntityID
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            primaryMemberID = try seed.createTeamMember(
                input:TeamMemberInput(displayName:"Основная команда")
            ).id
            let stamp = "2099-01-01T00:00:00Z"
            try executeSQL(at:database,sql:"""
            INSERT INTO team_workspaces(id,name,created_at,updated_at,version,archived_at)
            VALUES('\(secondaryWorkspaceID.storageValue)','Второе пространство','\(stamp)','\(stamp)',1,NULL)
            """)
            secondaryMemberID = try seed.createTeamMember(
                workspaceID:secondaryWorkspaceID,input:TeamMemberInput(displayName:"Другая команда")
            ).id
        }

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        XCTAssertEqual(model.workspaceTeamMembers(includeInactive:true).map(\.id),[primaryMemberID])
        XCTAssertFalse(model.workspaceTeamMembers(includeInactive:true).contains { $0.id == secondaryMemberID })
        model.taskAssigneeFilter = .member(primaryMemberID)
        let primary = try XCTUnwrap(model.teamMember(id:primaryMemberID))
        try await model.setTeamMemberActive(primary,isActive:false)
        XCTAssertEqual(model.taskAssigneeFilter,.all)
    }

    @MainActor func testTaskTeamFiltersMatchRootFamiliesAndKeepWatcherAxisIndependent() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("task-team-filter-semantics.sqlite3")
        let primaryRootID:Int64
        let collaboratorRootID:Int64
        let watcherRootID:Int64
        let unassignedRootID:Int64
        let parentID:Int64
        let memberID:TeamEntityID
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            let project = try seed.createProject(input:ProjectInput(name:"Командные фильтры")).project
            let member = try seed.createTeamMember(input:TeamMemberInput(displayName:"Мария"))
            memberID = member.id
            _ = try seed.addProjectMember(projectID:project.id,memberID:member.id)

            primaryRootID = try seed.addTask(TaskInput(title:"Основная",project:project.name))
            collaboratorRootID = try seed.addTask(TaskInput(title:"Совместная",project:project.name))
            watcherRootID = try seed.addTask(TaskInput(title:"Наблюдаемая",project:project.name))
            unassignedRootID = try seed.addTask(TaskInput(title:"Без команды",project:project.name))
            parentID = try seed.addTask(TaskInput(title:"Семейство",project:project.name))
            let childID = try seed.addSubtask(
                TaskInput(title:"Дочерняя",project:project.name),to:parentID
            )
            _ = try seed.setTeamAssignment(
                projectID:project.id,targetKind:.task,targetID:primaryRootID,
                responsibility:.primaryAssignee,memberID:member.id
            )
            _ = try seed.setTeamParticipants(
                projectID:project.id,targetKind:.task,targetID:collaboratorRootID,
                responsibility:.collaborator,memberIDs:[member.id]
            )
            _ = try seed.setTeamParticipants(
                projectID:project.id,targetKind:.task,targetID:watcherRootID,
                responsibility:.watcher,memberIDs:[member.id]
            )
            _ = try seed.setTeamAssignment(
                projectID:project.id,targetKind:.task,targetID:childID,
                responsibility:.primaryAssignee,memberID:member.id
            )
        }

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        model.taskStatus = .inProgress

        model.taskAssigneeFilter = .member(memberID)
        XCTAssertEqual(
            Set(model.filteredTasks.map(\.id)),
            Set([primaryRootID,collaboratorRootID,parentID]),
            "Исполнитель включает основного, соисполнителя и назначенную подзадачу, но не наблюдателя."
        )

        model.taskAssigneeFilter = .unassigned
        XCTAssertEqual(
            Set(model.filteredTasks.map(\.id)),Set([watcherRootID,unassignedRootID]),
            "Наблюдение не превращает задачу в назначенную исполнителю."
        )

        model.taskAssigneeFilter = .all
        model.taskWatcherFilter = .member(memberID)
        XCTAssertEqual(model.filteredTasks.map(\.id),[watcherRootID])

        model.taskWatcherFilter = .unassigned
        XCTAssertEqual(
            Set(model.filteredTasks.map(\.id)),
            Set([primaryRootID,collaboratorRootID,unassignedRootID,parentID])
        )

        let project = try XCTUnwrap(model.projectRecord(named:"Командные фильтры"))
        _ = try await model.setProjectArchived(project,isArchived:true)
        XCTAssertEqual(
            model.teamMemberImpact(memberID).activeAssignmentCount,0,
            "Связи read-only архива остаются историей и не блокируют lifecycle участника."
        )
    }

    @MainActor func testInactiveHistoricalTeamMemberRemainsVisibleWithoutBecomingActive() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let database = directory.appendingPathComponent("inactive-team-history.sqlite3")
        let taskID:Int64
        let formerID:TeamEntityID
        do {
            let seed = try PlannerStore(url:database,backupBeforeNative:false)
            let project = try seed.createProject(input:ProjectInput(name:"История команды")).project
            let currentOwner = try seed.createTeamMember(
                input:TeamMemberInput(displayName:"Текущий руководитель")
            )
            let former = try seed.createTeamMember(
                input:TeamMemberInput(displayName:"Бывший исполнитель")
            )
            formerID = former.id
            _ = try seed.addProjectMember(projectID:project.id,memberID:currentOwner.id,role:.owner)
            _ = try seed.addProjectMember(projectID:project.id,memberID:former.id,role:.member)
            taskID = try seed.addTask(TaskInput(
                title:"Сохранить автора",project:project.name,result:"История видна"
            ))
            _ = try seed.setTeamAssignment(
                projectID:project.id,targetKind:.task,targetID:taskID,
                responsibility:.primaryAssignee,memberID:former.id
            )
            _ = try seed.setTeamAssignment(
                projectID:project.id,targetKind:.task,targetID:taskID,
                responsibility:.primaryAssignee,memberID:nil
            )
            _ = try seed.setTeamParticipants(
                projectID:project.id,targetKind:.task,targetID:taskID,
                responsibility:.collaborator,memberIDs:[former.id]
            )
            _ = try seed.setTeamParticipants(
                projectID:project.id,targetKind:.task,targetID:taskID,
                responsibility:.collaborator,memberIDs:[]
            )
            _ = try seed.setTeamMemberActive(id:former.id,isActive:false)
        }

        let model = AppModel(storeURL:database,client:client,storeFactory:factory(for:database))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)

        let history = model.inactiveHistoricalTeamMembers(
            targetKind:.task,targetID:taskID,
            responsibilities:[.primaryAssignee,.collaborator,.watcher]
        )
        XCTAssertEqual(history.map(\.id),[formerID],"Несколько прошлых ролей не дублируют участника.")
        XCTAssertEqual(history.first?.displayName,"Бывший исполнитель")
        XCTAssertFalse(try XCTUnwrap(history.first).isActive)
        XCTAssertNil(model.taskTeamAssignment(taskID:taskID).primaryAssigneeID)
    }

    @MainActor func testAppModelCreatesPersistedSubtaskAndKeepsParentProject() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("subtask-editor.sqlite3")
        let parentID:Int64
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            parentID = try seed.addTask(TaskInput(title:"Большая задача",project:"Планировщик",minutes:90))
        }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let loaded = await waitUntil { model.dataReady }
        XCTAssertTrue(loaded)
        let parent = try XCTUnwrap(model.task(id:parentID))

        model.newSubtask(for:parent)
        let editor = try XCTUnwrap(model.editor)
        XCTAssertEqual(editor.parentTaskID,parentID)
        XCTAssertEqual(editor.title,"Новая подзадача")

        var input = editor.input
        input.title = "Проверить миграцию"
        input.project = "Нельзя перенести отдельно"
        input.minutes = 25
        try await model.save(input,editor:editor)
        let reloaded = await waitUntil { !model.isReloading && model.tasks.count == 2 }
        XCTAssertTrue(reloaded)

        let child = try XCTUnwrap(model.tasks.first { $0.parent_task_id == parentID })
        XCTAssertEqual(child.title,"Проверить миграцию")
        XCTAssertEqual(child.project,"Планировщик")
        XCTAssertEqual(child.subtask_position,0)
        XCTAssertEqual(model.subtaskProgress(of:parent),TaskProgress(completed:0,total:1))
    }

    @MainActor func testValidationFailureDoesNotEnterRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("validation.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        var validationFailed = false
        do {
            try await model.save(TaskInput(title:"",minutes:30),editor:TaskEditorItem())
        } catch {
            validationFailed = true
        }

        XCTAssertTrue(validationFailed)
        XCTAssertTrue(model.dataReady)
        XCTAssertNil(model.startupError)
        XCTAssertTrue(try XCTUnwrap(model.store).tasks().isEmpty)
    }

    @MainActor func testStartupSnapshotFailureEntersRecoveryAndBlocksWrites() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("startup-recovery.sqlite3")
        let day = PlannerClock.day()
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Сохранённая задача",minutes:30))
            _ = try seed.savePlan(PlanSettings(day:day,start:"10:00",end:"12:00"))
        }
        try executeSQL(at:url,sql:"UPDATE plans SET plan_json='{' WHERE day='\(day)'")

        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let recovered = await waitUntil { !model.isOpeningStore && model.startupError != nil }

        XCTAssertTrue(recovered)
        XCTAssertNotNil(model.store)
        XCTAssertFalse(model.dataReady)
        XCTAssertNil(model.recoveryError,"A first-load failure is not a runtime recovery.")
        XCTAssertFalse(model.hasRecoveryProtectedDraft)
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.plan)

        var writeWasRejected = false
        do {
            try await model.save(TaskInput(title:"Не должна сохраниться",minutes:30),editor:TaskEditorItem())
        } catch {
            writeWasRejected = true
        }
        XCTAssertTrue(writeWasRejected)
        XCTAssertEqual(try model.store?.tasks(includeArchived:true).count,1)
    }

    @MainActor func testRuntimeSnapshotFailureEntersRecoveryAndCanReopenAfterRepair() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("runtime-recovery.sqlite3")
        let day = PlannerClock.day()
        let savedPlan:DayPlan
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Задача до ошибки",minutes:30))
            savedPlan = try seed.savePlan(PlanSettings(day:day,start:"10:00",end:"12:00"))
        }
        let validJSON = String(decoding:try JSONEncoder().encode(savedPlan),as:UTF8.self)
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try replacePlanJSON(at:url,day:day,json:"{")
        try model.reload(resetForm:true)
        let enteredRecovery = await waitUntil { !model.isReloading && model.startupError != nil }
        XCTAssertTrue(enteredRecovery)
        XCTAssertFalse(model.dataReady)
        XCTAssertNotNil(model.store)
        XCTAssertNotNil(model.recoveryError)
        XCTAssertEqual(model.tasks.map(\.title),["Задача до ошибки"])
        XCTAssertEqual(model.plan,savedPlan,
                       "Runtime recovery must keep the last successfully loaded day plan visible.")

        var writeWasRejected = false
        do {
            try await model.save(TaskInput(title:"Запись в recovery",minutes:30),editor:TaskEditorItem())
        } catch {
            writeWasRejected = true
        }
        XCTAssertTrue(writeWasRejected)

        try replacePlanJSON(at:url,day:day,json:validJSON)
        model.openStore()
        let recovered = await waitUntil { model.dataReady }
        XCTAssertTrue(recovered)
        XCTAssertNil(model.startupError)
        XCTAssertNil(model.recoveryError)
        XCTAssertEqual(model.tasks.map(\.title),["Задача до ошибки"])
        XCTAssertEqual(model.plan,savedPlan)
    }

    @MainActor func testCancelledStaleReloadDoesNotEnterRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("cancelled-reload.sqlite3")
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Состояние после отмены",minutes:30))
        }
        let gate = SnapshotGate()
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url),
                             snapshotLoader:{ try gate.load(store:$0,day:$1) })
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try model.reload()
        let firstReloadStarted = await waitUntil { gate.secondLoadIsWaiting }
        XCTAssertTrue(firstReloadStarted)
        try model.reload()

        let reloadFinished = await waitUntil { !model.isReloading }
        XCTAssertTrue(reloadFinished)
        XCTAssertNil(model.startupError)
        XCTAssertTrue(model.dataReady)
        XCTAssertEqual(model.tasks.map(\.title),["Состояние после отмены"])
    }

    @MainActor func testRuntimeWriteStorageFailureEntersRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("write-recovery.sqlite3")
        do {
            let seed = try PlannerStore(url:url,backupBeforeNative:false)
            _ = try seed.addTask(TaskInput(title:"Исходная задача",minutes:30))
        }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try executeSQL(at:url,sql:"DROP TABLE events")
        let editor = TaskEditorItem(input:TaskInput(title:"Новая задача",minutes:30))
        model.editor = editor
        var writeWasRejected = false
        do {
            try await model.save(editor.input,editor:editor)
        } catch {
            writeWasRejected = true
        }

        XCTAssertTrue(writeWasRejected)
        XCTAssertNotNil(model.startupError)
        XCTAssertNotNil(model.recoveryError)
        XCTAssertFalse(model.dataReady)
        XCTAssertEqual(model.editor?.id,editor.id,"Recovery must not dismiss an editor containing unsaved input.")
        XCTAssertEqual(model.tasks.map(\.title),["Исходная задача"])
        XCTAssertTrue(model.hasRecoveryProtectedDraft)
        XCTAssertEqual(try model.store?.tasks(includeArchived:true).map(\.title),["Исходная задача"])
        XCTAssertThrowsError(try model.reload(),"A partial snapshot reload must not release the recovery write latch.")
        XCTAssertNotNil(model.startupError)
        XCTAssertFalse(model.dataReady)

        let recoveryMessage = model.startupError
        model.openStore()
        XCTAssertFalse(model.isOpeningStore,"Retry must be blocked while the editor draft is protected.")
        XCTAssertEqual(model.startupError,recoveryMessage)
        XCTAssertTrue(model.alert?.message.contains("несохранённый текст") == true)
    }

    @MainActor func testInitialChatStorageFailureRestoresComposer() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("chat-input-recovery.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let model = AppModel(storeURL:url,client:client,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        try executeSQL(at:url,sql:"DROP TABLE messages")
        let original = "Текст, который нельзя потерять при сбое записи"
        model.composer = original
        model.sendMessage()
        let enteredRecovery = await waitUntil { model.startupError != nil && !model.isChatBusy }

        XCTAssertTrue(enteredRecovery)
        XCTAssertEqual(model.composer,original)
        XCTAssertFalse(model.dataReady)
        XCTAssertNotNil(model.recoveryError)
        XCTAssertTrue(model.hasRecoveryProtectedDraft)

        let recoveryMessage = model.startupError
        model.openStore()
        XCTAssertFalse(model.isOpeningStore,"Retry must not replace an unsent composer draft.")
        XCTAssertEqual(model.startupError,recoveryMessage)
        model.composer = ""
        XCTAssertFalse(model.hasRecoveryProtectedDraft,
                       "After the user clears the draft, RootView may reveal the full recovery screen.")
    }

    @MainActor func testNoticeWriteStorageFailureEntersRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("notice-recovery.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let gate = ChatGate()
        let gatedClient = AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in try await gate.reply() }
        )
        let model = AppModel(storeURL:url,client:gatedClient,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        model.composer = "Сообщение перед ошибкой"
        model.sendMessage()
        let chatStarted = await waitForChatStart(gate)
        XCTAssertTrue(chatStarted)
        try executeSQL(at:url,sql:"DROP TABLE messages")
        await gate.fail()

        let enteredRecovery = await waitUntil { model.startupError != nil && !model.isChatBusy }
        XCTAssertTrue(enteredRecovery)
        XCTAssertFalse(model.dataReady)
        XCTAssertNotNil(model.store)
    }

    @MainActor func testLateChatResultCannotWriteAfterStoreSessionChanges() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("late-chat.sqlite3")
        do { _ = try PlannerStore(url:url,backupBeforeNative:false) }
        let gate = ChatGate()
        let gatedClient = AppModelClient(
            health:{ ModelHealth(connected:true,ready:true,message:"Тестовая модель готова") },
            chat:{ _,_,_,_,_ in try await gate.reply() }
        )
        let model = AppModel(storeURL:url,client:gatedClient,storeFactory:factory(for:url))
        let initiallyReady = await waitUntil { model.dataReady }
        XCTAssertTrue(initiallyReady)

        model.composer = "Сообщение старой сессии"
        model.sendMessage()
        let chatStarted = await waitForChatStart(gate)
        XCTAssertTrue(chatStarted)
        model.openStore()
        await gate.succeed()

        let reopened = await waitUntil { !model.isOpeningStore && !model.isChatBusy && model.dataReady }
        XCTAssertTrue(reopened)
        XCTAssertEqual(try model.store?.messages().map(\.role),["user"])
        XCTAssertEqual(try model.store?.messages().map(\.content),["Сообщение старой сессии"])
    }
}
