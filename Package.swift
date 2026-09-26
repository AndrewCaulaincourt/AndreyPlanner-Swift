// swift-tools-version: 5.9
import PackageDescription

var products: [Product] = [
    .library(name: "PlannerCore", targets: ["PlannerCore"]),
    .executable(name: "PlannerTool", targets: ["PlannerTool"])
]
var targets: [Target] = [
    .systemLibrary(name: "CSQLite"),
    .target(name: "PlannerCore", dependencies: ["CSQLite"]),
    .executableTarget(name: "PlannerTool", dependencies: ["PlannerCore"]),
    .testTarget(name: "PlannerCoreTests", dependencies: ["PlannerCore", "CSQLite"])
]
#if os(macOS)
products.append(.executable(name: "AndreyPlannerApp", targets: ["PlannerApp"]))
targets.append(.executableTarget(name: "PlannerApp", dependencies: ["PlannerCore"]))
targets.append(.testTarget(
    name: "PlannerAppTests",
    dependencies: ["PlannerApp", "PlannerCore", "CSQLite"],
    resources: [.copy("__Snapshots__")]
))
#endif
let package = Package(
    name: "AndreyPlanner", platforms: [.macOS(.v13)],
    products: products, targets: targets, swiftLanguageVersions: [.v5]
)
