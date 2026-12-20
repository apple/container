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

import ContainerAPIService
import ContainerPersistence
import ContainerPlugin
import ContainerResource
import ContainerTestSupport
import ContainerizationError
import Foundation
import Logging
import SystemPackage
import Testing

/// Tests that `NetworksService.create` refuses a name whose record is already on disk.
///
/// These tests don't start any helper, so they don't touch launchd. The cases that do, a helper that can't create its
/// network, are covered through the CLI by `TestCLINetwork`.
struct NetworksServiceCreateTests {
    private static let pluginConfig = """
        abstract = "test network plugin"

        [servicesConfig]
        loadAtBoot = false
        runAtLoad = false
        defaultArguments = []

        [[servicesConfig.services]]
        type = "network"
        """

    private let log = Logger(label: "test")

    /// Installs a network plugin that is never started. `NetworksService` needs one to exist.
    private static func installPlugin(named name: String, appRoot: URL) throws -> URL {
        let plugins = appRoot.appendingPathComponent("plugins")
        let directory = plugins.appendingPathComponent(name)
        let bin = directory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try pluginConfig.write(to: directory.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let binary = bin.appendingPathComponent(name)
        try "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return plugins
    }

    private func makeService(appRoot: URL, pluginName: String) async throws -> NetworksService {
        let loader = try PluginLoader(
            appRoot: appRoot,
            installRoot: appRoot,
            logRoot: nil,
            pluginDirectories: [try Self.installPlugin(named: pluginName, appRoot: appRoot)],
            pluginFactories: [DefaultPluginFactory(logger: log)]
        )
        let containersService = try await ContainersService(
            appRoot: appRoot,
            pluginLoader: loader,
            containerSystemConfig: ContainerSystemConfig(),
            log: log
        )
        return try await NetworksService(
            pluginLoader: loader,
            resourceRoot: FilePath(appRoot.path).appending("networks"),
            containersService: containersService,
            defaultNetworkConfiguration: try NetworkConfiguration(name: "default", mode: .nat, plugin: pluginName),
            log: log
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func createDoesNotRemoveARecordThatWasNotLoaded() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let pluginName = "container-network-test"
            let id = "net-\(UUID().uuidString.prefix(8).lowercased())"

            // A record this version can't decode is skipped when the service starts, but it is still on disk.
            let directory = appRoot.appendingPathComponent("networks").appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let record = directory.appendingPathComponent("entity.json")
            let contents = "{ a record that can't be decoded"
            try contents.write(to: record, atomically: true, encoding: .utf8)

            let service = try await makeService(appRoot: appRoot, pluginName: pluginName)

            let configuration = try NetworkConfiguration(name: id, mode: .nat, plugin: pluginName)
            await #expect {
                _ = try await service.create(configuration: configuration)
            } throws: { error in
                guard let error = error as? ContainerizationError else {
                    return false
                }
                // The message names the directory and says why the network isn't listed.
                return error.code == .exists
                    && error.message.contains(directory.path)
                    && error.message.contains("its record could not be read")
            }

            #expect(try String(contentsOf: record, encoding: .utf8) == contents)
            // Registering a service writes its plist into the directory, so no plist means nothing was registered.
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("service.plist").path))
        }
    }
}
