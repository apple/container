//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerPersistence
import ContainerVersion
import Foundation
import SystemPackage
import Testing

struct PathUtilsTests {
    private static let homeFallback = FilePath(NSHomeDirectory() + "/.config").appending("container")
    private static let appRootFallback: FilePath = {
        let url = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!.appendingPathComponent("com.apple.container")
        return FilePath(url.path(percentEncoded: false))
    }()

    @Test func testHomeUsesXdgConfigHomeWhenSet() {
        let path = PathUtils.BaseConfigPath.home.basePath(env: ["XDG_CONFIG_HOME": "/tmp/xdg-test"])
        #expect(path == FilePath("/tmp/xdg-test/container"))
    }

    @Test func testHomeFallsBackToHomeDirectoryWhenXdgUnset() {
        let path = PathUtils.BaseConfigPath.home.basePath(env: [:])
        #expect(path == Self.homeFallback)
    }

    @Test func testHomeTreatsEmptyXdgAsUnset() {
        let path = PathUtils.BaseConfigPath.home.basePath(env: ["XDG_CONFIG_HOME": ""])
        #expect(path == Self.homeFallback)
    }

    @Test func testAppRootUsesContainerAppRootWhenSet() {
        let path = PathUtils.BaseConfigPath.appRoot.basePath(env: ["CONTAINER_APP_ROOT": "/tmp/foo"])
        #expect(path == FilePath("/tmp/foo"))
    }

    @Test func testAppRootFallsBackToApplicationSupportWhenUnset() {
        let path = PathUtils.BaseConfigPath.appRoot.basePath(env: [:])
        #expect(path == Self.appRootFallback)
    }

    @Test func testAppRootTreatsEmptyEnvAsUnset() {
        let path = PathUtils.BaseConfigPath.appRoot.basePath(env: ["CONTAINER_APP_ROOT": ""])
        #expect(path == Self.appRootFallback)
    }

    @Test func testAppRootIgnoresXdgConfigHome() {
        let path = PathUtils.BaseConfigPath.appRoot.basePath(env: ["XDG_CONFIG_HOME": "/tmp/xdg-test"])
        #expect(path == Self.appRootFallback)
    }

    @Test func testHomeIgnoresContainerAppRoot() {
        let path = PathUtils.BaseConfigPath.home.basePath(env: ["CONTAINER_APP_ROOT": "/tmp/foo"])
        #expect(path == Self.homeFallback)
    }

    @Test func testInstallRootFromEnvVar() {
        let path = PathUtils.BaseConfigPath.installRoot.basePath(env: ["CONTAINER_INSTALL_ROOT": "/usr/local"])
        #expect(path == FilePath("/usr/local"))
    }

    @Test func testNewDirectoryIsExcludedAndExistingChoiceIsKept() async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("container-backup-exclusion-\(UUID().uuidString)", isDirectory: true)
        let snapshots = parent.appendingPathComponent("snapshots", isDirectory: true)
        let volumes = parent.appendingPathComponent("volumes", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        try PathUtils.createDirectoryExcludingFromBackup(snapshots)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: snapshots.appendingPathComponent("snapshot").path,
            contents: Data("sparse".utf8)
        )
        #expect(try await Self.waitForExcludedFromBackup(snapshots, equals: true))
        #expect(try await Self.waitForExcludedFromBackup(volumes, equals: false))

        var included = URLResourceValues()
        included.isExcludedFromBackup = false
        var mutableSnapshots = snapshots
        try mutableSnapshots.setResourceValues(included)
        // The change is applied after the call returns. Wait for it, so that what follows starts from a settled
        // state and the next call is what is being tested.
        #expect(try await Self.waitForExcludedFromBackup(snapshots, equals: false))

        try PathUtils.createDirectoryExcludingFromBackup(snapshots)
        // A change that this call wrongly made would also arrive late, so give it time to show before checking.
        try await Task.sleep(for: .milliseconds(100))
        #expect(try !Self.isExcludedFromBackup(snapshots))
    }

    private static func isExcludedFromBackup(_ url: URL) throws -> Bool {
        // Foundation can cache resource values on a URL. Read through a new one, so that waiting for a change
        // can't keep seeing the first answer.
        let uncached = URL(fileURLWithPath: url.path, isDirectory: true)
        let values = try uncached.resourceValues(forKeys: [.isExcludedFromBackupKey])
        return values.isExcludedFromBackup == true
    }

    /// Whether the backup exclusion of `url` becomes `expected` within five seconds.
    ///
    /// Setting the exclusion returns before it is applied, so a read straight after a write can still see the old
    /// value, especially while other tests are running.
    private static func waitForExcludedFromBackup(_ url: URL, equals expected: Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while try isExcludedFromBackup(url) != expected {
            guard ContinuousClock.now < deadline else {
                return false
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
