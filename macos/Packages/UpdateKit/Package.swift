// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "UpdateKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "UpdateKitCore", targets: ["UpdateKitCore"]),
        .library(name: "UpdateKitXPC", targets: ["UpdateKitXPC"]),
        .library(name: "UpdateKitSignature", targets: ["UpdateKitSignature"]),
        .library(name: "UpdateKitHelper", targets: ["UpdateKitHelper"]),
        .library(name: "UpdateKit", targets: ["UpdateKit"]),
        .library(name: "UpdateKitUI", targets: ["UpdateKitUI"]),
    ],
    targets: [
        // Ноль I/O: политика, версии, разбор ответа GitHub, тексты.
        .target(name: "UpdateKitCore"),
        // Зависимостей нет намеренно: через границу демона ходят только
        // числа и строки, доменные типы её не пересекают.
        .target(name: "UpdateKitXPC"),
        // Проверка подписи релиза: Ed25519 — это CryptoKit, а ядро системных
        // фреймворков не знает. Единственное место пакета с CryptoKit; его же берёт
        // терминальная версия (`WetoCLI`).
        .target(name: "UpdateKitSignature", dependencies: ["UpdateKitCore"]),
        .target(
            name: "UpdateKitHelper",
            dependencies: ["UpdateKitCore", "UpdateKitXPC", "UpdateKitSignature"]
        ),
        .target(name: "UpdateKit", dependencies: ["UpdateKitCore", "UpdateKitXPC"]),
        .target(name: "UpdateKitUI", dependencies: ["UpdateKitCore", "UpdateKit"]),
        .testTarget(name: "UpdateKitCoreTests", dependencies: ["UpdateKitCore"]),
        .testTarget(name: "UpdateKitXPCTests", dependencies: ["UpdateKitXPC"]),
        .testTarget(
            name: "UpdateKitSignatureTests",
            dependencies: ["UpdateKitSignature", "UpdateKitCore"]
        ),
        .testTarget(
            name: "UpdateKitHelperTests",
            dependencies: ["UpdateKitHelper", "UpdateKitCore", "UpdateKitSignature"]
        ),
        .testTarget(
            name: "UpdateKitTests",
            dependencies: ["UpdateKit", "UpdateKitCore", "UpdateKitXPC"]
        ),
    ]
)
