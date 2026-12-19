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

    @Test func testNewDirectoryIsExcludedAndExistingChoiceIsKept() throws {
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
        #expect(try Self.isExcludedFromBackup(snapshots))
        #expect(try !Self.isExcludedFromBackup(volumes))

        // `volumes` already exists and is included in backups, so it must stay included.
        // Don't clear the exclusion on `snapshots` and read it back instead: the system can
        // still be writing the exclusion set above when the read happens, so that read
        // sometimes sees it excluded again (#2474).
        try PathUtils.createDirectoryExcludingFromBackup(volumes)
        #expect(try !Self.isExcludedFromBackup(volumes))
    }

    private static func isExcludedFromBackup(_ url: URL) throws -> Bool {
        // Read through a new URL so a value cached by an earlier read can't be returned.
        let values = try URL(fileURLWithPath: url.path, isDirectory: true).resourceValues(forKeys: [.isExcludedFromBackupKey])
        return values.isExcludedFromBackup == true
    }
}
