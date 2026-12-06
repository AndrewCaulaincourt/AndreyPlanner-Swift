import AppKit
import SwiftUI
import XCTest

#if SWIFT_PACKAGE
@testable import PlannerApp
#else
@testable import AndreyPlanner
#endif

/// Small, deterministic image snapshots for the shared task-list surface.
///
/// The two fixtures deliberately exercise both branches of the responsive
/// status control: a compact menu and the full five-status row.  The comparison
/// is tolerant of tiny antialiasing differences but still fails on moved,
/// missing or incorrectly coloured controls.  No production database is
/// opened: AppModel is created with `automaticallyOpen: false`.
@MainActor
final class VisualRegressionTests: XCTestCase {
    private let updateEnvironmentKey = "UPDATE_VISUAL_SNAPSHOTS"

    func testTaskListCompactLightSnapshot() throws {
        try assertSnapshot(
            named: "task-list-compact-light",
            size: CGSize(width: 620, height: 520),
            colorScheme: .light,
            render:renderTaskList
        )
    }

    func testTaskListWideDarkSnapshot() throws {
        try assertSnapshot(
            named: "task-list-wide-dark",
            size: CGSize(width: 1180, height: 620),
            colorScheme: .dark,
            render:renderTaskList
        )
    }

    func testOnboardingLightSnapshot() throws {
        try assertSnapshot(
            named:"onboarding-light",
            size:CGSize(width:760,height:650),
            colorScheme:.light,
            render:renderOnboarding
        )
    }

    func testSettingsProfileLightSnapshot() throws {
        try assertSnapshot(
            named:"settings-profile-light",
            size:CGSize(width:720,height:700),
            colorScheme:.light,
            render:renderSettingsProfile
        )
    }

    private func assertSnapshot(
        named name: String,
        size: CGSize,
        colorScheme: ColorScheme,
        render:(CGSize,ColorScheme) throws -> Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let actual = try render(size,colorScheme)
        let referenceURL = snapshotsDirectory.appendingPathComponent("\(name).png")

        if ProcessInfo.processInfo.environment[updateEnvironmentKey] == "1" {
            try FileManager.default.createDirectory(
                at: snapshotsDirectory,
                withIntermediateDirectories: true
            )
            try actual.write(to: referenceURL, options: .atomic)
            return
        }

        guard let bundledReferenceURL = bundledSnapshotURL(named: name) else {
            XCTFail(
                "Нет эталона \(name).png в ресурсах тестового target. " +
                "Запусти UPDATE_VISUAL_SNAPSHOTS=1 swift test --filter VisualRegressionTests.",
                file: file,
                line: line
            )
            return
        }

        let reference = try Data(contentsOf: bundledReferenceURL)
        let difference = try pixelDifference(reference: reference, actual: actual)
        if difference.meanChannelDifference > 0.014 || difference.changedPixelFraction > 0.055 {
            let attachment = XCTAttachment(data: actual, uniformTypeIdentifier: "public.png")
            attachment.name = "\(name)-actual"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTFail(
                String(
                    format: "Визуальная регрессия %@: среднее отличие %.4f, изменено %.2f%% пикселей.",
                    name,
                    difference.meanChannelDifference,
                    difference.changedPixelFraction * 100
                ),
                file: file,
                line: line
            )
        }
    }

    private var snapshotsDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("__Snapshots__", isDirectory: true)
    }

    private func bundledSnapshotURL(named name: String) -> URL? {
        #if SWIFT_PACKAGE
        Bundle.module.url(
            forResource: name,
            withExtension: "png",
            subdirectory: "__Snapshots__"
        )
        #else
        Bundle(for: VisualRegressionTests.self).url(
            forResource: name,
            withExtension: "png",
            subdirectory: "__Snapshots__"
        )
        #endif
    }

    private func renderTaskList(size: CGSize, colorScheme: ColorScheme) throws -> Data {
        let model = AppModel(automaticallyOpen: false)
        model.page = .tasks
        let metrics = PlannerLayoutMetrics(viewport: size)
        let root = ZStack {
            WorkspaceBackground()
            TasksView()
        }
        .environmentObject(model)
        .environment(\.plannerLayout, metrics)
        .environment(\.locale, Locale(identifier: "ru_RU"))
        .environment(\.dynamicTypeSize, .medium)
        .environment(\.colorScheme, colorScheme)
        .frame(width: size.width, height: size.height)

        return try renderView(root,size:size,colorScheme:colorScheme)
    }

    private func renderOnboarding(size:CGSize,colorScheme:ColorScheme) throws -> Data {
        let model = AppModel(automaticallyOpen:false)
        model.showOnboarding = true
        let suiteName = "OnboardingVisualRegression-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName:suiteName) else {
            throw SnapshotError.cannotCreatePreferences
        }
        defer { defaults.removePersistentDomain(forName:suiteName) }
        let metrics = PlannerLayoutMetrics(viewport:size)
        let root = PlannerOnboardingView()
            .environmentObject(model)
            .environment(\.plannerLayout,metrics)
            .environment(\.locale,Locale(identifier:"ru_RU"))
            .environment(\.dynamicTypeSize,.medium)
            .environment(\.colorScheme,colorScheme)
            .defaultAppStorage(defaults)
            .frame(width:size.width,height:size.height)

        return try renderView(root,size:size,colorScheme:colorScheme)
    }

    private func renderSettingsProfile(size:CGSize,colorScheme:ColorScheme) throws -> Data {
        let model = AppModel(automaticallyOpen:false)
        let suiteName = "SettingsProfileVisualRegression-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName:suiteName) else {
            throw SnapshotError.cannotCreatePreferences
        }
        defer { defaults.removePersistentDomain(forName:suiteName) }
        defaults.set("Мария Иванова",forKey:PlannerProfilePreferences.displayNameKey)
        defaults.set("Руководитель проекта",forKey:PlannerProfilePreferences.roleKey)
        defaults.set("Команда продукта",forKey:PlannerProfilePreferences.workspaceNameKey)
        defaults.set(
            PlannerProfilePreferences.currentOnboardingVersion,
            forKey:PlannerProfilePreferences.onboardingVersionKey
        )
        let metrics = PlannerLayoutMetrics(viewport:size)
        let root = SettingsView()
            .environmentObject(model)
            .environment(\.plannerLayout,metrics)
            .environment(\.locale,Locale(identifier:"ru_RU"))
            .environment(\.dynamicTypeSize,.medium)
            .environment(\.colorScheme,colorScheme)
            .defaultAppStorage(defaults)
            .frame(width:size.width,height:size.height)

        return try renderView(root,size:size,colorScheme:colorScheme)
    }

    private func renderView<Content:View>(
        _ root:Content,size:CGSize,colorScheme:ColorScheme
    ) throws -> Data {

        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.appearance = NSAppearance(
            named: colorScheme == .dark ? .darkAqua : .aqua
        )

        let window = NSWindow(
            contentRect: hostingView.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = hostingView.appearance
        window.contentView = hostingView
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw SnapshotError.cannotCreateBitmap
        }
        bitmap.size = size
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        window.contentView = nil
        window.close()

        guard let data = bitmap.representation(
            using: NSBitmapImageRep.FileType.png,
            properties: [:]
        ) else {
            throw SnapshotError.cannotEncodePNG
        }
        return data
    }

    private func pixelDifference(reference: Data, actual: Data) throws -> PixelDifference {
        let lhs = try pixels(from: reference)
        let rhs = try pixels(from: actual)
        guard lhs.width == rhs.width, lhs.height == rhs.height else {
            throw SnapshotError.sizeMismatch(
                expected: CGSize(width: lhs.width, height: lhs.height),
                actual: CGSize(width: rhs.width, height: rhs.height)
            )
        }

        var absoluteDifference = 0
        var changedPixels = 0
        let pixelCount = lhs.width * lhs.height
        for index in 0..<pixelCount {
            let offset = index * 4
            var pixelDifference = 0
            for channel in 0..<3 {
                let difference = abs(Int(lhs.bytes[offset + channel]) - Int(rhs.bytes[offset + channel]))
                absoluteDifference += difference
                pixelDifference += difference
            }
            if pixelDifference > 96 { changedPixels += 1 }
        }
        return PixelDifference(
            meanChannelDifference: Double(absoluteDifference) / Double(pixelCount * 3 * 255),
            changedPixelFraction: Double(changedPixels) / Double(pixelCount)
        )
    }

    private func pixels(from pngData: Data) throws -> PixelBuffer {
        guard let source = NSBitmapImageRep(data: pngData) else {
            throw SnapshotError.cannotDecodePNG
        }
        let width = source.pixelsWide
        let height = source.pixelsHigh
        guard let normalized = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ), let context = NSGraphicsContext(bitmapImageRep: normalized) else {
            throw SnapshotError.cannotCreateBitmap
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        guard let data = normalized.bitmapData else { throw SnapshotError.cannotReadPixels }
        return PixelBuffer(
            width: width,
            height: height,
            bytes: Array(UnsafeBufferPointer(start: data, count: width * height * 4))
        )
    }
}

private struct PixelBuffer {
    let width: Int
    let height: Int
    let bytes: [UInt8]
}

private struct PixelDifference {
    let meanChannelDifference: Double
    let changedPixelFraction: Double
}

private enum SnapshotError: LocalizedError {
    case cannotCreatePreferences
    case cannotCreateBitmap
    case cannotEncodePNG
    case cannotDecodePNG
    case cannotReadPixels
    case sizeMismatch(expected: CGSize, actual: CGSize)

    var errorDescription: String? {
        switch self {
        case .cannotCreatePreferences:return "Не удалось создать изолированные настройки для визуального теста."
        case .cannotCreateBitmap: return "Не удалось создать bitmap для визуального теста."
        case .cannotEncodePNG: return "Не удалось закодировать визуальный снимок в PNG."
        case .cannotDecodePNG: return "Не удалось прочитать PNG визуального снимка."
        case .cannotReadPixels: return "Не удалось прочитать пиксели визуального снимка."
        case .sizeMismatch(let expected, let actual):
            return "Размер снимка изменился: ожидался \(expected), получен \(actual)."
        }
    }
}
