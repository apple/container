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

import ContainerAPIClient
import ContainerAPIService
import ContainerPersistence
import ContainerPlugin
import ContainerResource
import ContainerTestSupport
import ContainerXPC
import Containerization
import ContainerizationError
import Foundation
import Logging
import SystemPackage
import Testing

/// A container ID from a client names a directory under the container root. Every handler that
/// takes one has to refuse an ID that isn't a single valid name, and so does the service, because
/// the harness is not the only thing that could call it.
struct ContainerIDValidationTests {
    private let log = Logger(label: "test")

    /// IDs that name a directory outside the container root, or that can't be one directory name.
    private static let unsafePathIDs = ["..", ".", "../", "../../etc/passwd", "/etc/passwd", "a/b", "a/../b"]

    /// What the harness refuses: those, plus names that are one directory name but break the
    /// container naming rules.
    private static let unsafeIDs = unsafePathIDs + [".hidden", "bad\nname"]

    /// What the service refuses. It checks path safety only, so it also has to refuse the empty ID and
    /// an ID with a NUL, which an XPC string can't carry. It leaves the naming rules to the harness,
    /// because a container from an earlier release can have a name that those rules reject.
    private static let unsafeServiceIDs = unsafePathIDs + ["", "a\0b", "ab\0"]

    private func makeContainersService(appRoot: FilePath) async throws -> ContainersService {
        let appRoot = URL(fileURLWithPath: appRoot.string)
        let pluginLoader = try PluginLoader(
            appRoot: appRoot,
            installRoot: appRoot,
            logRoot: nil,
            pluginDirectories: [],
            pluginFactories: []
        )
        return try await ContainersService(
            appRoot: appRoot,
            pluginLoader: pluginLoader,
            containerSystemConfig: ContainerSystemConfig(),
            log: log
        )
    }

    private static func configuration(id: String) -> ContainerConfiguration {
        let image = ImageDescription(
            reference: "docker.io/library/alpine:latest",
            descriptor: .init(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: "sha256:" + String(repeating: "0", count: 64),
                size: 0
            )
        )
        let process = ProcessConfiguration(
            executable: "/bin/sh",
            arguments: [],
            environment: [],
            workingDirectory: "/",
            terminal: false,
            user: .id(uid: 0, gid: 0),
            supplementalGroups: [],
            rlimits: []
        )
        return ContainerConfiguration(id: id, image: image, process: process)
    }

    private static let kernel = Kernel(path: URL(fileURLWithPath: "/path/to/kernel"), platform: .linuxArm)

    /// Every path under `root`, relative to it.
    private static func listing(_ root: FilePath) -> [String] {
        let paths = FileManager.default.enumerator(atPath: root.string)?.allObjects as? [String] ?? []
        return paths.sorted()
    }

    private func message(_ route: XPCRoute, id: String) -> XPCMessage {
        let message = XPCMessage(route: route)
        message.set(key: .id, value: id)
        return message
    }

    // MARK: - Harness

    @Test("every handler that takes a container ID refuses an unsafe one", arguments: unsafeIDs)
    func handlersRejectUnsafeIdentifier(_ id: String) async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let harness = ContainersHarness(service: try await makeContainersService(appRoot: appRoot), log: log)
            let before = Self.listing(appRoot)

            let create = XPCMessage(route: XPCRoute.containerCreate)
            create.set(key: .containerConfig, value: try JSONEncoder().encode(Self.configuration(id: id)))
            create.set(key: .kernel, value: try JSONEncoder().encode(Self.kernel))

            let calls: [(String, () async throws -> Void)] = [
                ("create", { _ = try await harness.create(create) }),
                ("bootstrap", { _ = try await harness.bootstrap(self.message(.containerBootstrap, id: id)) }),
                ("delete", { _ = try await harness.delete(self.message(.containerDelete, id: id)) }),
                ("logs", { _ = try await harness.logs(self.message(.containerLogs, id: id)) }),
                ("export", { _ = try await harness.export(self.message(.containerExport, id: id)) }),
                ("diskUsage", { _ = try await harness.diskUsage(self.message(.containerDiskUsage, id: id)) }),
            ]

            for (name, call) in calls {
                do {
                    try await call()
                    Issue.record("\(name) should refuse the container ID \(id.debugDescription)")
                } catch let error as ContainerizationError {
                    #expect(error.code == .invalidArgument, "\(name): \(error.message)")
                    #expect(error.message.contains("not a valid container ID"), "\(name): \(error.message)")
                }
            }
            #expect(Self.listing(appRoot) == before, "a refused request must not change the disk")
        }
    }

    // MARK: - Service

    @Test("the service refuses an unsafe ID for disk usage", arguments: unsafeServiceIDs)
    func serviceDiskUsageRejectsUnsafeIdentifier(_ id: String) async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let service = try await makeContainersService(appRoot: appRoot)

            let error = await #expect(throws: ContainerizationError.self) {
                _ = try await service.containerDiskUsage(id: id)
            }
            #expect(error?.code == .invalidArgument)
        }
    }

    @Test("the service refuses to create a container with an unsafe ID", arguments: unsafeServiceIDs)
    func serviceCreateRejectsUnsafeIdentifier(_ id: String) async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let service = try await makeContainersService(appRoot: appRoot)
            let before = Self.listing(appRoot)

            let error = await #expect(throws: ContainerizationError.self) {
                try await service.create(configuration: Self.configuration(id: id), kernel: Self.kernel, options: .default)
            }
            #expect(error?.code == .invalidArgument)
            #expect(Self.listing(appRoot) == before, "a refused request must not change the disk")
        }
    }

    @Test("disk usage still reports the size of an ordinary container directory")
    func serviceDiskUsageReportsSizeForOrdinaryIdentifier() async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let service = try await makeContainersService(appRoot: appRoot)
            let directory = URL(fileURLWithPath: appRoot.appending("containers/web-1").string)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: 1 << 20).write(to: directory.appendingPathComponent("data.bin"))

            let size = try await service.containerDiskUsage(id: "web-1")
            #expect(size >= UInt64(1 << 20))
        }
    }
}
