// swift-tools-version: 6.0

// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import PackageDescription

// The library behind DeepCut: the SQLite store and its queries, feeds, chapters and
// transcripts, search, the sync bookkeeping and backups. No interface code.
// Apple's SDKs have SQLite and CryptoKit. Elsewhere SQLite is the system's library (3.45 or
// later, with FTS5) and the hashes and ciphers are swift-crypto's. Decided here, where the
// package is built, so an Apple build resolves nothing from outside.
var dependencies: [Package.Dependency] = []
var kitDependencies: [Target.Dependency] = []
var kitExcludes: [String] = []
var extraTargets: [Target] = []
#if os(Linux)
dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"))
kitDependencies += [
    "CSQLite",
    "CCurlFetch",
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "_CryptoExtras", package: "swift-crypto"),
]
// String catalogs are compiled by Xcode's tools alone: the words are read from the source.
kitExcludes.append("Localizable.xcstrings")
extraTargets.append(.systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]))
// A fetch held to a speed is libcurl's own, which the open Foundation already runs on.
extraTargets.append(.target(name: "CCurlFetch", linkerSettings: [.linkedLibrary("curl")]))
#endif

let package = Package(
    name: "DeepCutKit",
    defaultLocalization: "en",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "DeepCutKit", targets: ["DeepCutKit"]),
        // A command-line tool on the library alone: `swift run deepcut help`.
        .executable(name: "deepcut", targets: ["deepcut"])
    ],
    dependencies: dependencies,
    targets: [
        // The package's own privacy manifest, which Xcode gathers into an app's report.
        .target(
            name: "DeepCutKit", dependencies: kitDependencies, exclude: kitExcludes,
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .executableTarget(name: "deepcut", dependencies: ["DeepCutKit"]),
        .testTarget(name: "DeepCutKitTests", dependencies: ["DeepCutKit"])
    ] + extraTargets,
    swiftLanguageModes: [.v6]
)
