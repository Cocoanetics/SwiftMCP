// swift-tools-version: 6.1

// Regression fixture for #360: a consumer that depends on SwiftMCP with only
// the `Server` trait must still compile `@MCPServer` types. The nested
// `Client` that the macro always emits then binds to the `MCPServerProxy`
// placeholder, so this catches the placeholder drifting from the macro's
// generated calls. Built by the `build-server-only` CI job.

import PackageDescription

let package = Package(
	name: "ServerOnlyConsumer",
	platforms: [
		.macOS("13.0")
	],
	dependencies: [
		.package(name: "SwiftMCP", path: "../../..", traits: ["Server"])
	],
	targets: [
		.target(
			name: "ServerOnlyConsumer",
			dependencies: [.product(name: "SwiftMCP", package: "SwiftMCP")]
		)
	]
)
