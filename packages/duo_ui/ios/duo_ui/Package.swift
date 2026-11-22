// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "duo_ui",
    platforms: [.iOS(.v15)],
    products: [.library(name: "duo-ui", targets: ["duo_ui"])],
    dependencies: [.package(name: "FlutterFramework", path: "../FlutterFramework")],
    targets: [
        .target(
            name: "duo_ui",
            dependencies: [.product(name: "FlutterFramework", package: "FlutterFramework")]
        )
    ]
)
