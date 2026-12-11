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
import Testing

@testable import ContainerAPIClient

struct InfraImagesReplacedTests {
    private static let initImage = "ghcr.io/apple/containerization/vminit:0.54.0"
    private static let builderImage = "ghcr.io/apple/container-builder-shim/builder:0.13.3"

    private func config(initImage: String = initImage, builderImage: String = builderImage) -> ContainerSystemConfig {
        ContainerSystemConfig(
            build: BuildConfig(image: builderImage),
            vminit: VminitConfig(image: initImage)
        )
    }

    private func replaced(by names: [String], config: ContainerSystemConfig) throws -> [String] {
        try Utility.infraImages(replacedBy: names, containerSystemConfig: config)
    }

    @Test
    func detectsInitAndBuilderImages() throws {
        let names = ["docker.io/library/alpine:latest", Self.builderImage, Self.initImage]
        #expect(try replaced(by: names, config: config()) == [Self.initImage, Self.builderImage])
    }

    @Test
    func reportsEachInfraImageOnce() throws {
        #expect(try replaced(by: [Self.initImage, Self.initImage], config: config()) == [Self.initImage])
    }

    // The configured init reference isn't normalized by `ClientImage.get`, so only the
    // exact spelling resolves to it.
    @Test
    func matchesConfiguredInitImageAsWritten() throws {
        let config = config(initImage: "vminit:latest")
        #expect(try replaced(by: ["vminit:latest"], config: config) == ["vminit:latest"])
        #expect(try replaced(by: ["vminit", "docker.io/library/vminit:latest"], config: config).isEmpty)
    }

    @Test(arguments: ["vminit", "vminit:latest"])
    func matchesUntaggedInitImageWithDefaultTag(name: String) throws {
        #expect(try replaced(by: [name], config: config(initImage: "vminit")) == ["vminit"])
    }

    @Test(arguments: ["builder:1", "docker.io/library/builder:1"])
    func matchesNormalizedBuilderImage(name: String) throws {
        #expect(try replaced(by: [name], config: config(builderImage: "builder:1")) == ["builder:1"])
    }

    @Test
    func ignoresOtherNames() throws {
        let names = [
            "docker.io/library/alpine:latest",
            "ghcr.io/apple/containerization/vminit:0.53.0",
            "ghcr.io/apple/containerization/vminit",
            "not a reference",
        ]
        #expect(try replaced(by: names, config: config()).isEmpty)
    }
}
