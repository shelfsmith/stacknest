// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "StackNest",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "StackroomFormat", targets: ["StackroomFormat"]),
        .library(name: "LibraryStore", targets: ["LibraryStore"]),
        .library(name: "ImageCache", targets: ["ImageCache"]),
        .library(name: "ArchiveAdapter", targets: ["ArchiveAdapter"]),
        .library(name: "AppCore", targets: ["AppCore"]),
        .library(name: "LibraryServerAPI", targets: ["LibraryServerAPI"]),
        .library(name: "RemoteClient", targets: ["RemoteClient"]),
        .library(name: "LibraryServer", targets: ["LibraryServer"]),
        .executable(name: "stackroom-import", targets: ["StackroomImportCLI"]),
        .executable(name: "stacknest-cli", targets: ["StackNestCLI"]),
        .library(name: "EPUBAdapter", targets: ["EPUBAdapter"]),
        .library(name: "WashiEPUBAdapter", targets: ["WashiEPUBAdapter"]),
        .library(name: "StackNestL10n", targets: ["StackNestL10n"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        .package(url: "https://github.com/shunnag/Washi", revision: "27a5a5716585a224c5e605dddde95c1f0cfdca61"),
        // G63 段 4: 参照ファイルの型・宣言・名乗り（Core だけを使う）。版で固定する。
        .package(url: "https://github.com/shelfsmith/StackNestViewerKit", exact: "0.3.0"),
    ],
    targets: [
        .target(
            name: "StackroomFormat",
            path: "Sources/StackroomFormat"
        ),
        .target(
            name: "LibraryStore",
            dependencies: [
                "StackroomFormat",
                "StackNestL10n",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/LibraryStore",
            linkerSettings: [.linkedLibrary("icucore")]
        ),
        .target(
            name: "ImageCache",
            path: "Sources/ImageCache"
        ),
        .systemLibrary(
            name: "Carchive",
            path: "Sources/ArchiveAdapter/Carchive"
            // No pkgConfig — headers are resolved via __has_include in Carchive.h.
            // Linking uses the macOS SDK's universal libarchive.tbd (declared in module.modulemap)
            // so Universal (arm64 + x86_64) builds work even when Homebrew is arch-specific.
        ),
        .target(
            name: "ArchiveAdapter",
            dependencies: ["Carchive", "StackNestL10n"],
            path: "Sources/ArchiveAdapter",
            exclude: ["Carchive"],
            linkerSettings: [.linkedLibrary("archive")]
        ),
        .target(
            name: "AppCore",
            dependencies: ["LibraryStore", "ArchiveAdapter", "Carchive", "LibraryServerAPI", "StackroomFormat", "EPUBAdapter", "StackNestL10n",
                           .product(name: "StackNestViewerKitCore", package: "StackNestViewerKit")],
            path: "Sources/AppCore"
        ),
        .target(name: "LibraryServerAPI", dependencies: ["StackroomFormat"], path: "Sources/LibraryServerAPI"),
        .testTarget(name: "LibraryServerAPITests", dependencies: ["LibraryServerAPI", "StackroomFormat"], path: "Tests/LibraryServerAPITests"),
        .target(name: "RemoteClient", dependencies: ["LibraryServerAPI", "AppCore", "LibraryStore", "StackNestL10n", .product(name: "GRDB", package: "GRDB.swift")], path: "Sources/RemoteClient"),
        .testTarget(name: "RemoteClientTests", dependencies: ["RemoteClient", "LibraryServerAPI", "LibraryStore", "StackNestL10n"], path: "Tests/RemoteClientTests"),
        .target(
            name: "LibraryServer",
            dependencies: [
                "LibraryServerAPI",
                "LibraryStore",
                "AppCore",
                "ArchiveAdapter",
                "StackNestL10n",
                .product(name: "Hummingbird", package: "hummingbird"),
            ],
            path: "Sources/LibraryServer",
            resources: [.copy("Resources/web"), .copy("Resources/openapi")]
        ),
        .executableTarget(
            name: "StackroomImportCLI",
            dependencies: [
                "AppCore",
                "LibraryStore",
                "StackroomFormat",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/StackroomImportCLI"
        ),
        .executableTarget(
            name: "StackNestCLI",
            dependencies: [
                "LibraryServerAPI",
                "StackroomFormat",
                "StackNestL10n",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/StackNestCLI"
        ),
        .testTarget(
            name: "StackNestCLITests",
            dependencies: ["StackNestCLI"],
            path: "Tests/StackNestCLITests"
        ),
        .testTarget(
            name: "StackroomFormatTests",
            dependencies: ["StackroomFormat"],
            path: "Tests/StackroomFormatTests",
            resources: [.copy("../Fixtures")]
        ),
        .testTarget(
            name: "LibraryStoreTests",
            dependencies: ["LibraryStore", "StackroomFormat"],
            path: "Tests/LibraryStoreTests",
            resources: [.copy("../Fixtures")]
        ),
        .testTarget(
            name: "ImageCacheTests",
            dependencies: ["ImageCache"],
            path: "Tests/ImageCacheTests"
        ),
        .testTarget(
            name: "ArchiveAdapterTests",
            dependencies: ["ArchiveAdapter", "Carchive", "StackNestTestSupport"],
            path: "Tests/ArchiveAdapterTests",
            resources: [.copy("../Fixtures")]
        ),
        .testTarget(
            name: "AppCoreTests",
            dependencies: ["AppCore", "LibraryStore", "StackroomFormat", "LibraryServerAPI", "ArchiveAdapter", "EPUBAdapter", "StackNestL10n", "StackNestTestSupport"],
            path: "Tests/AppCoreTests",
            resources: [.copy("PDFFixtures"), .copy("VideoFixtures")]
        ),
        .testTarget(
            name: "LibraryServerTests",
            dependencies: [
                "LibraryServer",
                "LibraryStore",
                "StackroomFormat",
                "AppCore",
                "StackNestTestSupport",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ],
            path: "Tests/LibraryServerTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "StackroomImportCLITests",
            dependencies: ["StackroomImportCLI"],
            path: "Tests/StackroomImportCLITests",
            resources: [.copy("../Fixtures")]
        ),
        .target(name: "EPUBAdapter", dependencies: ["StackNestL10n"], path: "Sources/EPUBAdapter"),
        .testTarget(name: "EPUBAdapterTests", dependencies: ["EPUBAdapter", "EPUBAdapterTestSupport"], path: "Tests/EPUBAdapterTests"),
        .target(name: "EPUBAdapterTestSupport", dependencies: ["EPUBAdapter"], path: "Sources/EPUBAdapterTestSupport"),
        .target(
            name: "WashiEPUBAdapter",
            dependencies: ["EPUBAdapter", "StackNestL10n", .product(name: "WashiCore", package: "Washi"), .product(name: "Washi", package: "Washi")],
            path: "Sources/WashiEPUBAdapter"
        ),
        .testTarget(name: "WashiEPUBAdapterTests",
                    dependencies: ["WashiEPUBAdapter", "EPUBAdapter", "EPUBAdapterTestSupport"],
                    path: "Tests/WashiEPUBAdapterTests"),
        .target(name: "StackNestL10n", path: "Sources/StackNestL10n"),
        // G71: test-only helpers (polling waits, throwaway UserDefaults). Not a product.
        .target(name: "StackNestTestSupport", path: "Sources/StackNestTestSupport"),
        .testTarget(name: "StackNestTestSupportTests", dependencies: ["StackNestTestSupport"],
                    path: "Tests/StackNestTestSupportTests"),
        .testTarget(name: "StackNestL10nTests", dependencies: ["StackNestL10n"], path: "Tests/StackNestL10nTests"),
    ],
    swiftLanguageModes: [.v6]
)
