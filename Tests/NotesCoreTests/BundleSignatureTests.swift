import Foundation
import Testing

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let declared = root.appendingPathComponent("Config/App.entitlements")
private let appleEvents = "com.apple.security.automation.apple-events"

private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, errors: String) {
    let process = Process()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardError = errors
    try process.run()
    let output = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: output, as: UTF8.self))
}

/// Signs a small app ad hoc with `options` and returns what the bundle script's check says about it.
private func check(signedWith options: [String]) throws -> (status: Int32, errors: String) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("App.app")
    let binaries = app.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binaries.appendingPathComponent("App"))
    let info = ["CFBundleIdentifier": "me.app", "CFBundleExecutable": "App", "CFBundlePackageType": "APPL"]
    try (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
    let signing = try run("/usr/bin/codesign", ["--force", "--sign", "-"] + options + [app.path])
    try #require(signing.status == 0, "\(signing.errors)")
    return try run(root.appendingPathComponent("scripts/check-signature.sh").path, [app.path])
}

private func check(entitlements: [String: Bool]) throws -> (status: Int32, errors: String) {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).entitlements")
    defer { try? FileManager.default.removeItem(at: file) }
    try (entitlements as NSDictionary).write(to: file)
    return try check(signedWith: ["--options", "runtime", "--entitlements", file.path])
}

@Suite struct BundleSignatureTests {
    @Test func theRuntimeWithTheDeclaredEntitlementsPasses() throws {
        let result = try check(signedWith: ["--options", "runtime", "--entitlements", declared.path])
        #expect(result.status == 0, "\(result.errors)")
    }

    @Test func aMissingRuntimeFlagFails() throws {
        let result = try check(signedWith: ["--entitlements", declared.path])
        #expect(result.status != 0)
        #expect(result.errors.contains("Hardened Runtime"))
    }

    @Test func missingEntitlementsFail() throws {
        let result = try check(signedWith: ["--options", "runtime"])
        #expect(result.status != 0)
        #expect(result.errors.contains("found: none"))
    }

    @Test(arguments: [
        [appleEvents: false],
        ["com.apple.security.cs.allow-jit": true],
        [appleEvents: true, "com.apple.security.cs.disable-library-validation": true],
    ])
    func otherEntitlementsFail(_ entitlements: [String: Bool]) throws {
        let result = try check(entitlements: entitlements)
        #expect(result.status != 0)
        #expect(result.errors.contains("must have exactly the entitlements"))
    }
}
