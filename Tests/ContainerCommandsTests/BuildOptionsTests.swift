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

import ArgumentParser
import ContainerAPIClient
import ContainerizationError
import ContainerizationOCI
import Foundation
import Testing

@testable import ContainerCommands

@Suite(.serialized)
struct BuildOptionsTests {
    private static let hostArch = Arch.hostArchitecture().rawValue
    private static let envVar = DefaultPlatform.environmentVariable

    private func withDefaultPlatform(_ value: String?, _ body: () throws -> Void) rethrows {
        let original = Darwin.getenv(Self.envVar).map { String(cString: $0) }
        defer {
            if let original {
                setenv(Self.envVar, original, 1)
            } else {
                unsetenv(Self.envVar)
            }
        }
        if let value {
            setenv(Self.envVar, value, 1)
        } else {
            unsetenv(Self.envVar)
        }
        try body()
    }

    // MARK: - --os / --arch vs CONTAINER_DEFAULT_PLATFORM

    @Test
    func explicitArchAmd64OverridesEnvVarArm64() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--arch", "amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func explicitArchArm64OverridesEnvVarAmd64() throws {
        try withDefaultPlatform("linux/amd64") {
            let options = try BuildOptions.parse(["--arch", "arm64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/arm64")])
        }
    }

    @Test
    func explicitOsAndArchOverrideEnvVar() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--os", "linux", "--arch", "amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func explicitOsAloneOverridesEnvVarAndUsesHostArch() throws {
        try withDefaultPlatform("linux/amd64") {
            let options = try BuildOptions.parse(["--os", "linux"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/\(Self.hostArch)")])
        }
    }

    @Test
    func explicitOsAloneIgnoresEnvVarWhenDifferentOS() throws {
        try withDefaultPlatform("linux/amd64") {
            let options = try BuildOptions.parse(["--os", "windows"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "windows/\(Self.hostArch)")])
        }
    }

    @Test
    func explicitArchIgnoresInvalidEnvVar() throws {
        try withDefaultPlatform("garbage") {
            let options = try BuildOptions.parse(["--arch", "amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func explicitOsIgnoresInvalidEnvVar() throws {
        try withDefaultPlatform("garbage") {
            let options = try BuildOptions.parse(["--os", "linux"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/\(Self.hostArch)")])
        }
    }

    @Test
    func repeatedArchFlagsOverrideEnvVar() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--arch", "arm64", "--arch", "amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/arm64"), try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func commaSeparatedArchOverridesEnvVar() throws {
        try withDefaultPlatform("linux/amd64") {
            let options = try BuildOptions.parse(["--arch", "arm64,amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/arm64"), try Platform(from: "linux/amd64")])
        }
    }

    // MARK: - --platform precedence

    @Test
    func explicitPlatformOverridesEnvVar() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--platform", "linux/amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func explicitPlatformOverridesOsArchAndEnvVar() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--platform", "linux/amd64", "--os", "linux", "--arch", "arm64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func explicitPlatformIgnoresInvalidEnvVar() throws {
        try withDefaultPlatform("garbage") {
            let options = try BuildOptions.parse(["--platform", "linux/amd64"])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    // MARK: - Fallback to CONTAINER_DEFAULT_PLATFORM and host default

    @Test
    func envVarUsedWhenNoFlagsProvided() throws {
        try withDefaultPlatform("linux/amd64") {
            let options = try BuildOptions.parse([])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/amd64")])
        }
    }

    @Test
    func hostDefaultUsedWhenNoFlagsOrEnvVarProvided() throws {
        try withDefaultPlatform(nil) {
            let options = try BuildOptions.parse([])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/\(Self.hostArch)")])
        }
    }

    @Test
    func hostDefaultUsedWhenEnvVarEmpty() throws {
        try withDefaultPlatform("") {
            let options = try BuildOptions.parse([])
            let platforms = try options.resolvePlatforms()
            #expect(platforms == [try Platform(from: "linux/\(Self.hostArch)")])
        }
    }

    @Test
    func invalidEnvVarThrowsWhenNoFlagsProvided() throws {
        try withDefaultPlatform("garbage") {
            let options = try BuildOptions.parse([])
            #expect(throws: ContainerizationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    // MARK: - Validation errors

    @Test
    func invalidPlatformThrowsValidationError() throws {
        try withDefaultPlatform(nil) {
            let options = try BuildOptions.parse(["--platform", "not-a-valid-platform"])
            #expect(throws: ValidationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    @Test
    func invalidOsArchCombinationThrowsValidationError() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--os", "linux", "--arch", "invalid/arch/extra"])
            #expect(throws: ValidationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    @Test(arguments: ["", ",", "amd64,", ",amd64", "arm64,,amd64", " ", " , "])
    func emptyArchValueThrowsValidationError(_ value: String) throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--arch", value])
            #expect(throws: ValidationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    @Test(arguments: ["", ",", "linux,", ",linux", "linux,,windows", " ", " , "])
    func emptyOsValueThrowsValidationError(_ value: String) throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--os", value])
            #expect(throws: ValidationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    @Test
    func repeatedArchWithEmptyValueThrowsValidationError() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--arch", "amd64", "--arch", ""])
            #expect(throws: ValidationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    @Test
    func repeatedOsWithEmptyValueThrowsValidationError() throws {
        try withDefaultPlatform("linux/arm64") {
            let options = try BuildOptions.parse(["--os", "linux", "--os", ","])
            #expect(throws: ValidationError.self) {
                _ = try options.resolvePlatforms()
            }
        }
    }

    @Test
    func programmaticEmptyInnerOsOrArchArrayThrowsValidationError() throws {
        try withDefaultPlatform("linux/arm64") {
            var osOptions = try BuildOptions.parse([])
            osOptions.os = [[]]
            #expect(throws: ValidationError.self) {
                _ = try osOptions.resolvePlatforms()
            }

            var archOptions = try BuildOptions.parse([])
            archOptions.arch = [[]]
            #expect(throws: ValidationError.self) {
                _ = try archOptions.resolvePlatforms()
            }
        }
    }
}
