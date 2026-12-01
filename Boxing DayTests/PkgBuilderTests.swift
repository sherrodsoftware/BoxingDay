import CoreServices
import Foundation
import XCTest
@testable import Boxing_Day

final class PkgBuilderTests: XCTestCase {
    func testDefaultOptionsUseShortVersion() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app(
            "Metadata.app",
            bundleIdentifier: "com.example.Metadata",
            shortVersion: "4.5.6",
            bundleVersion: "456"
        )

        let options = try PkgBuilder.defaultOptions(for: app)

        XCTAssertEqual(options.identifier, "com.example.Metadata.pkg")
        XCTAssertEqual(options.version, "4.5.6")
    }

    func testDefaultOptionsFallBackToBundleVersion() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app(
            "Metadata.app",
            bundleIdentifier: "com.example.Metadata",
            shortVersion: nil,
            bundleVersion: "789"
        )

        let options = try PkgBuilder.defaultOptions(for: app)

        XCTAssertEqual(options.version, "789")
    }

    func testDerivesVersionedFilenameFromEnclosedAppBeforePackageMetadata() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Versioned.app")
        _ = try fixture.app(
            "Versioned.app/Contents/MacOS/Versioned Helper.app",
            shortVersion: "1.0"
        )
        let workDirectory = try fixture.directory("Work")
        let packageURL = fixture.url.appendingPathComponent("Versioned.pkg")
        _ = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: workDirectory,
            outputURL: packageURL,
            options: PkgOptions(
                identifier: "com.example.Versioned.pkg",
                version: "1.0"
            )
        )

        XCTAssertEqual(PkgBuilder.packageVersion(for: packageURL), "1.2.3")
        XCTAssertEqual(
            PkgBuilder.filename(for: packageURL, appending: "1.2.3"),
            "Versioned 1.2.3.pkg"
        )
    }

    func testPreservesFilenameThatAlreadyContainsAVersionNumber() {
        let packageURL = URL(fileURLWithPath: "/tmp/Vendor Installer 1.9.pkg")

        XCTAssertEqual(
            PkgBuilder.filename(for: packageURL, appending: "2.3.4"),
            "Vendor Installer 1.9.pkg"
        )
    }

    func testRenamesCopiedPackageToIncludeItsVersion() throws {
        let fixture = try TestWorkspace()
        let copiedPackage = try fixture.file("Qfinder Pro.pkg")

        let renamedPackage = try PkgBuilder.appendVersionToCopiedPackage(
            at: copiedPackage,
            version: "1.5.0"
        )

        XCTAssertEqual(renamedPackage.lastPathComponent, "Qfinder Pro 1.5.0.pkg")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copiedPackage.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamedPackage.path))
    }

    // MARK: - Quarantine and other attributes

    private let quarantine = "com.apple.quarantine"

    /// Quarantines an item the way a browser download does. A hand-written
    /// quarantine value without a matching download record can get the test
    /// process terminated by macOS, so use the system API instead.
    private func quarantineItem(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Boxing Day Tests",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String
        ]
        try url.setResourceValues(values)
    }

    private func setAttribute(_ name: String, _ value: String, on url: URL) throws {
        try ShellRunner.run("/usr/bin/xattr", ["-w", name, value, url.path])
    }

    private func attributes(of url: URL) throws -> String {
        try ShellRunner.run("/usr/bin/xattr", ["-s", url.path]).stdout
    }

    func testRemovesQuarantineFromEveryItemInsideTheApp() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Downloaded.app", executable: true)
        let tool = app.appendingPathComponent("Contents/Resources/tool")
        try FileManager.default.createDirectory(
            at: tool.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        XCTAssertTrue(FileManager.default.createFile(atPath: tool.path, contents: Data("#!/bin/sh\n".utf8)))
        for url in [app, app.appendingPathComponent("Contents"), tool] {
            try quarantineItem(url)
        }
        try setAttribute("com.example.keep", "value", on: tool)

        try PkgBuilder.removeQuarantine(from: app)

        for url in [app, app.appendingPathComponent("Contents"), tool] {
            XCTAssertFalse(try attributes(of: url).contains(quarantine), url.lastPathComponent)
        }
        XCTAssertTrue(try attributes(of: tool).contains("com.example.keep"), "Only quarantine is removed")
    }

    func testRemovesAttributeFromReadOnlyItemsAndRestoresTheirPermissions() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("ReadOnly.app")
        let file = app.appendingPathComponent("Contents/Resources/data")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        try quarantineItem(file)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }

        try PkgBuilder.removeQuarantine(from: app)

        XCTAssertFalse(try attributes(of: file).contains(quarantine))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o444, "Packaged permissions must not change")
    }

    func testDoesNotFollowSymbolicLinksOutOfTheApp() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Linked.app")
        let outside = fixture.url.appendingPathComponent("outside-file")
        XCTAssertTrue(FileManager.default.createFile(atPath: outside.path, contents: Data()))
        try quarantineItem(outside)
        try FileManager.default.createSymbolicLink(
            at: app.appendingPathComponent("Contents/link"),
            withDestinationURL: outside
        )

        try PkgBuilder.removeQuarantine(from: app)

        XCTAssertTrue(try attributes(of: outside).contains(quarantine), "Files outside the app aren't touched")
    }

    func testBuiltPackageContainsNoQuarantinedItems() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Downloaded.app", executable: true)
        try ShellRunner.run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])
        let tool = app.appendingPathComponent("Contents/MacOS/TestApp")
        try quarantineItem(app)
        try quarantineItem(tool)
        let output = fixture.url.appendingPathComponent("Downloaded.pkg")

        _ = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: try fixture.directory("Work"),
            outputURL: output,
            options: PkgOptions(identifier: "com.example.Downloaded.pkg", version: "1.0")
        )

        let expanded = fixture.url.appendingPathComponent("Expanded")
        try ShellRunner.run("/usr/sbin/pkgutil", ["--expand-full", output.path, expanded.path])
        let payloadApp = expanded.appendingPathComponent("Payload/Applications/Downloaded.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadApp.path))
        let listing = try ShellRunner.run("/usr/bin/xattr", ["-r", "-s", payloadApp.path]).stdout
        XCTAssertFalse(listing.contains(quarantine), listing)
        XCTAssertTrue(try attributes(of: tool).contains(quarantine), "The source app isn't changed")
    }

    // MARK: - Gatekeeper

    func testGatekeeperAcceptsASystemApp() {
        XCTAssertEqual(
            PkgBuilder.gatekeeperAssessment(for: URL(fileURLWithPath: "/System/Applications/Calculator.app")),
            .accepted
        )
    }

    func testGatekeeperRejectsAnAppThatIsNotNotarized() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("AdHoc.app", executable: true)
        try ShellRunner.run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])

        guard case .rejected(let reason) = PkgBuilder.gatekeeperAssessment(for: app) else {
            return XCTFail("An ad hoc signed app isn't notarized")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(reason.contains(app.path), "The reason shouldn't repeat the path")
    }

    func testBuildWarnsWhenGatekeeperWouldRejectTheApp() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("AdHoc.app", executable: true)
        try ShellRunner.run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])

        let result = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: try fixture.directory("Work"),
            outputURL: fixture.url.appendingPathComponent("AdHoc.pkg"),
            options: PkgOptions(identifier: "com.example.AdHoc.pkg", version: "1.0")
        )

        XCTAssertNil(result.signatureWarning, "The signature itself is valid")
        XCTAssertNotNil(result.gatekeeperWarning)
    }

    func testUnsignedAppGetsOnlyTheSignatureWarning() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Unsigned.app")

        let result = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: try fixture.directory("Work"),
            outputURL: fixture.url.appendingPathComponent("Unsigned.pkg"),
            options: PkgOptions(identifier: "com.example.Unsigned.pkg", version: "1.0")
        )

        XCTAssertNotNil(result.signatureWarning)
        XCTAssertNil(result.gatekeeperWarning)
    }

    func testBuildCanBeRepeatedWithoutLeavingStagingDirectories() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Unsigned.app")
        let workDirectory = try fixture.directory("Work")
        let options = PkgOptions(
            identifier: "com.example.Unsigned.pkg",
            version: "1.2.3"
        )

        let firstResult = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: workDirectory,
            outputURL: fixture.url.appendingPathComponent("First.pkg"),
            options: options
        )
        let secondResult = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: workDirectory,
            outputURL: fixture.url.appendingPathComponent("Second.pkg"),
            options: options
        )

        XCTAssertNotNil(firstResult.signatureWarning)
        XCTAssertNotNil(secondResult.signatureWarning)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.url.appendingPathComponent("First.pkg").path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: fixture.url.appendingPathComponent("Second.pkg").path
            )
        )
        XCTAssertTrue(try stagingDirectories(in: workDirectory).isEmpty)
    }

    func testValidSourceSignatureRemainsValidDuringStaging() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Signed.app", executable: true)
        try ShellRunner.run(
            "/usr/bin/codesign",
            ["--force", "--deep", "--sign", "-", app.path]
        )
        try ShellRunner.run(
            "/usr/bin/codesign",
            ["--verify", "--deep", "--strict", app.path]
        )
        let workDirectory = try fixture.directory("Work")

        let result = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: workDirectory,
            outputURL: fixture.url.appendingPathComponent("Signed.pkg"),
            options: PkgOptions(
                identifier: "com.example.Signed.pkg",
                version: "1.0"
            )
        )

        XCTAssertNil(result.signatureWarning)
        XCTAssertTrue(try stagingDirectories(in: workDirectory).isEmpty)
    }

    func testRemovingFinderInfoRestoresAStrictlyValidSignature() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Signed.app", executable: true)
        try ShellRunner.run(
            "/usr/bin/codesign",
            ["--force", "--deep", "--sign", "-", app.path]
        )
        // Some vendors' disk images ship files with Finder metadata set,
        // which the signature doesn't cover but --strict rejects.
        let executable = app.appendingPathComponent("Contents/MacOS/TestApp")
        try ShellRunner.run(
            "/usr/bin/xattr",
            // A file type and creator ("TEXT"/"ttxt"); all-zero Finder info
            // counts as absent and wouldn't fail the check.
            ["-wx", "com.apple.FinderInfo", "5445585474747874" + String(repeating: "00", count: 24), executable.path]
        )
        try ShellRunner.run(
            "/usr/bin/xattr",
            ["-w", "com.example.keep", "value", executable.path]
        )
        guard case .unsignedOrInvalid = PkgBuilder.codeSignatureStatus(for: app) else {
            return XCTFail("Expected Finder metadata to fail the strict check")
        }

        try PkgBuilder.removeFinderInfo(from: app)

        XCTAssertEqual(PkgBuilder.codeSignatureStatus(for: app), .valid)
        let remaining = try ShellRunner.run("/usr/bin/xattr", [executable.path]).stdout
        XCTAssertFalse(remaining.contains("com.apple.FinderInfo"))
        XCTAssertTrue(remaining.contains("com.example.keep"), "Only Finder metadata should be removed")
    }

    func testRemovingFinderInfoFromACleanAppSucceeds() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app("Clean.app", executable: true)

        XCTAssertNoThrow(try PkgBuilder.removeFinderInfo(from: app))
    }

    func testBuiltPackageDisablesBundleRelocation() throws {
        let fixture = try TestWorkspace()
        let app = try fixture.app(
            "FixedPath.app",
            bundleIdentifier: "com.example.FixedPath"
        )
        let workDirectory = try fixture.directory("Work")
        let packageURL = fixture.url.appendingPathComponent("FixedPath.pkg")

        _ = try PkgBuilder.buildPkg(
            appURL: app,
            workDir: workDirectory,
            outputURL: packageURL,
            options: PkgOptions(
                identifier: "com.example.FixedPath.pkg",
                version: "1.0"
            )
        )

        let expandedURL = fixture.url.appendingPathComponent("Expanded")
        try ShellRunner.run(
            "/usr/sbin/pkgutil",
            ["--expand", packageURL.path, expandedURL.path]
        )
        let packageInfo = try String(
            contentsOf: expandedURL.appendingPathComponent("PackageInfo"),
            encoding: .utf8
        )

        XCTAssertTrue(
            packageInfo.contains(
                #"path="./Applications/FixedPath.app""#
            )
        )
        XCTAssertNil(
            packageInfo.range(
                of: #"<relocate>\s*<bundle"#,
                options: .regularExpression
            ),
            "The package must not allow Installer to relocate the app."
        )
        XCTAssertTrue(try temporaryBuildItems(in: workDirectory).isEmpty)
    }

    private func stagingDirectories(in workDirectory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: workDirectory,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent.hasPrefix("staging-root-")
        }
    }

    private func temporaryBuildItems(in workDirectory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: workDirectory,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent.hasPrefix("staging-root-")
                || $0.lastPathComponent.hasPrefix("components-")
        }
    }
}
