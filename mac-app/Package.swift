// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DiskWatch",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "CNVMeSMART",
            path: "Sources/CNVMeSMART",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "DiskWatch",
            dependencies: ["CNVMeSMART"],
            path: "Sources/DiskWatch",
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        )
    ]
)
