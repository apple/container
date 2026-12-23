//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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

import Foundation
import Testing

@testable import ContainerPlugin

struct PluginConfigTest {
    @Test
    func testCLIPluginConfigLoad() async throws {
        let tempURL = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: .temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let configURL = tempURL.appending(path: "config.toml")
        let configToml = """
            abstract = "Default network management service"
            author = "Apple"
            """
        try configToml.write(to: configURL, atomically: true, encoding: .utf8)
        let config = try #require(try PluginConfig(configURL: configURL))

        #expect(config.isCLI)
        #expect(config.abstract == "Default network management service")
        #expect(config.author == "Apple")
    }

    @Test
    func testServicePluginConfigLoadWithEnvironment() async throws {
        let tempURL = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: .temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let configURL = tempURL.appending(path: "config.toml")
        let configToml = """
            abstract = "Runtime"
            author = "Apple"
            version = 0.1

            [servicesConfig]
            loadAtBoot = false
            runAtLoad = false
            defaultArguments = []

            [[servicesConfig.services]]
            type = "runtime"

            [servicesConfig.environment]
            DYLD_LIBRARY_PATH = "${CONTAINER_APP_ROOT}/plugin/lib"
            """
        try configToml.write(to: configURL, atomically: true, encoding: .utf8)
        let config = try #require(try PluginConfig(configURL: configURL))

        #expect(config.servicesConfig?.environment == ["DYLD_LIBRARY_PATH": "${CONTAINER_APP_ROOT}/plugin/lib"])
    }

    @Test
    func testServicePluginConfigRejectsReservedEnvironmentName() async throws {
        for name in ["CONTAINER_APP_ROOT", "CONTAINER_INSTALL_ROOT", "CONTAINER_LOG_ROOT", "CONTAINER_OTHER"] {
            let tempURL = try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: .temporaryDirectory,
                create: true
            )
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let configURL = tempURL.appending(path: "config.toml")
            let configToml = """
                abstract = "Runtime"
                author = "Apple"
                version = 0.1

                [servicesConfig]
                loadAtBoot = false
                runAtLoad = false
                defaultArguments = []

                [[servicesConfig.services]]
                type = "runtime"

                [servicesConfig.environment]
                \(name) = "/other"
                """
            try configToml.write(to: configURL, atomically: true, encoding: .utf8)
            #expect(throws: (any Error).self) { try PluginConfig(configURL: configURL) }
        }
    }

    @Test
    func testServicePluginConfigRejectsInvalidEnvironmentName() async throws {
        for name in ["", "A=B", "1A", "A-B", "A B"] {
            let tempURL = try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: .temporaryDirectory,
                create: true
            )
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let configURL = tempURL.appending(path: "config.toml")
            let configToml = """
                abstract = "Runtime"
                author = "Apple"
                version = 0.1

                [servicesConfig]
                loadAtBoot = false
                runAtLoad = false
                defaultArguments = []

                [[servicesConfig.services]]
                type = "runtime"

                [servicesConfig.environment]
                "\(name)" = "x"
                """
            try configToml.write(to: configURL, atomically: true, encoding: .utf8)
            #expect(throws: (any Error).self) { try PluginConfig(configURL: configURL) }
        }
    }

    @Test
    func testServicePluginConfigAllowsProxyEnvironment() async throws {
        let tempURL = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: .temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let configURL = tempURL.appending(path: "config.toml")
        let configToml = """
            abstract = "Runtime"
            author = "Apple"
            version = 0.1

            [servicesConfig]
            loadAtBoot = false
            runAtLoad = false
            defaultArguments = []

            [[servicesConfig.services]]
            type = "runtime"

            [servicesConfig.environment]
            https_proxy = "http://proxy:3128"
            """
        try configToml.write(to: configURL, atomically: true, encoding: .utf8)
        let config = try #require(try PluginConfig(configURL: configURL))
        #expect(config.servicesConfig?.environment == ["https_proxy": "http://proxy:3128"])
    }

    @Test
    func testServicesConfigInitRejectsInvalidEnvironmentName() async throws {
        for name in ["", "A=B", "1A", "CONTAINER_APP_ROOT", "CONTAINER_OTHER"] {
            #expect(throws: (any Error).self, "\(name)") {
                try PluginConfig.ServicesConfig(
                    loadAtBoot: false,
                    runAtLoad: false,
                    services: [],
                    defaultArguments: [],
                    environment: [name: "x"]
                )
            }
        }
        #expect(
            try PluginConfig.ServicesConfig(
                loadAtBoot: false,
                runAtLoad: false,
                services: [],
                defaultArguments: [],
                environment: ["https_proxy": "x"]
            ).environment == ["https_proxy": "x"])
    }

    @Test
    func testServicePluginConfigLoad() async throws {
        let tempURL = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: .temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let configURL = tempURL.appending(path: "config.toml")
        let configToml = """
            abstract = "Default network management service"
            author = "Apple"
            version = 0.1

            [servicesConfig]
            loadAtBoot = true
            runAtLoad = true
            defaultArguments = ["start"]

            [[servicesConfig.services]]
            type = "network"
            description = "foo"
            """
        try configToml.write(to: configURL, atomically: true, encoding: .utf8)
        let config = try #require(try PluginConfig(configURL: configURL))

        #expect(!config.isCLI)
        #expect(config.abstract == "Default network management service")
        #expect(config.author == "Apple")

        let servicesConfig = try #require(config.servicesConfig)
        #expect(servicesConfig.loadAtBoot)
        #expect(servicesConfig.runAtLoad)
        #expect(servicesConfig.services.count == 1)
        #expect(servicesConfig.services[0].type == .network)
        #expect(servicesConfig.services[0].description == "foo")
        #expect(servicesConfig.defaultArguments == ["start"])
    }

    @Test
    func testMalformedTomlThrows() async throws {
        let tempURL = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: .temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let configURL = tempURL.appending(path: "config.toml")
        let malformedToml = """
            abstract = "unclosed string
            [invalid
            """
        try malformedToml.write(to: configURL, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) {
            try PluginConfig(configURL: configURL)
        }
    }

    @Test
    func testUnsupportedExtensionReturnsNil() async throws {
        let tempURL = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: .temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let configURL = tempURL.appending(path: "config.yaml")
        let content = """
            abstract: "YAML config"
            author: "Apple"
            """
        try content.write(to: configURL, atomically: true, encoding: .utf8)
        let config = try PluginConfig(configURL: configURL)
        #expect(config == nil)
    }
}
