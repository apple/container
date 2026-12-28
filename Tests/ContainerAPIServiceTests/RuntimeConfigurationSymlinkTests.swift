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

import ContainerResource
import ContainerRuntimeClient
import Containerization
import ContainerizationError
import Foundation
import Testing

/// `writeRuntimeConfiguration` must not follow or reuse anything that is already at the bundle path.
struct RuntimeConfigurationSymlinkTests {
    private func configuration(at path: URL) -> RuntimeConfiguration {
        RuntimeConfiguration(
            path: path,
            initialFilesystem: Filesystem.virtiofs(source: "/path/to/initfs", destination: "/", options: ["ro"]),
            kernel: Kernel(path: URL(fileURLWithPath: "/path/to/kernel"), platform: .linuxArm)
        )
    }

    private func withScratch(_ body: (URL) throws -> Void) throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("rc-symlink-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try body(scratch)
    }

    private func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    @Test func createsTheBundleAndAPrivateFile() throws {
        try withScratch { scratch in
            let bundle = scratch.appendingPathComponent("foo")
            let config = configuration(at: bundle)
            try config.writeRuntimeConfiguration()

            let file = try FileManager.default.attributesOfItem(atPath: config.runtimeConfigurationPath.path)
            #expect((file[.posixPermissions] as? Int) == 0o600)
            let directory = try FileManager.default.attributesOfItem(atPath: bundle.path)
            #expect((directory[.posixPermissions] as? Int) == 0o700)
            _ = try RuntimeConfiguration.readRuntimeConfiguration(from: bundle)
        }
    }

    /// The directory that holds the bundles is the trust anchor and may itself be reached through a link,
    /// for example when the app root is a symlink. Only the bundle's own name is refused.
    @Test func aSymlinkedParentDirectoryIsStillUsable() throws {
        try withScratch { scratch in
            let real = scratch.appendingPathComponent("real-root")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
            let linkedRoot = scratch.appendingPathComponent("linked-root")
            try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: real)

            let config = configuration(at: linkedRoot.appendingPathComponent("foo"))
            try config.writeRuntimeConfiguration()
            #expect(FileManager.default.fileExists(atPath: real.appendingPathComponent("foo/runtime-configuration.json").path))
        }
    }

    @Test func anExistingDirectoryIsRefusedAndLeftAlone() throws {
        try withScratch { scratch in
            let bundle = scratch.appendingPathComponent("foo")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
            let keep = bundle.appendingPathComponent("keep.txt")
            try "kept".write(to: keep, atomically: false, encoding: .utf8)

            let config = configuration(at: bundle)
            let error = #expect(throws: ContainerizationError.self) { try config.writeRuntimeConfiguration() }
            #expect(error?.code == .exists)
            #expect(!FileManager.default.fileExists(atPath: config.runtimeConfigurationPath.path))
            #expect(try String(contentsOf: keep, encoding: .utf8) == "kept")
        }
    }

    @Test func aSymlinkToADirectoryIsNotFollowed() throws {
        try withScratch { scratch in
            let target = scratch.appendingPathComponent("target")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let bundle = scratch.appendingPathComponent("foo")
            try FileManager.default.createSymbolicLink(at: bundle, withDestinationURL: target)

            let config = configuration(at: bundle)
            let error = #expect(throws: ContainerizationError.self) { try config.writeRuntimeConfiguration() }
            #expect(error?.code == .exists)
            #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
            #expect(isSymlink(bundle))
        }
    }

    @Test func aDanglingSymlinkIsNotFollowed() throws {
        try withScratch { scratch in
            let missing = scratch.appendingPathComponent("missing")
            let bundle = scratch.appendingPathComponent("foo")
            try FileManager.default.createSymbolicLink(at: bundle, withDestinationURL: missing)

            let config = configuration(at: bundle)
            let error = #expect(throws: ContainerizationError.self) { try config.writeRuntimeConfiguration() }
            #expect(error?.code == .exists)
            #expect(!FileManager.default.fileExists(atPath: missing.path))
        }
    }
}
