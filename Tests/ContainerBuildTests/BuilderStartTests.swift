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
import Testing

@testable import ContainerBuild

struct BuilderStartTests {
    @Test
    func dnsConfigurationChangedTreatsMissingAndEmptyAsEquivalent() {
        let desired = ContainerConfiguration.DNSConfiguration()

        #expect(!Builder.dnsConfigurationChanged(existing: nil, desired: desired))
    }

    @Test
    func dnsConfigurationChangedDetectsRemovedConfiguration() {
        let existing = ContainerConfiguration.DNSConfiguration(
            nameservers: ["1.1.1.1"],
            domain: "corp.local",
            searchDomains: ["corp.local"],
            options: ["ndots:2"]
        )
        let desired = ContainerConfiguration.DNSConfiguration()

        #expect(Builder.dnsConfigurationChanged(existing: existing, desired: desired))
    }

    @Test
    func dnsConfigurationChangedDetectsAddedConfiguration() {
        let desired = ContainerConfiguration.DNSConfiguration(
            nameservers: ["8.8.8.8"],
            domain: "lab.local",
            searchDomains: ["lab.local"],
            options: ["timeout:1"]
        )

        #expect(Builder.dnsConfigurationChanged(existing: nil, desired: desired))
    }

    // MARK: - Shim arguments

    @Test
    func shimArgumentsLeaveDebugOffByDefault() {
        #expect(Builder.shimArguments(debug: false, useRosetta: true) == ["--vsock"])
    }

    @Test
    func shimArgumentsAddDebugWhenAsked() {
        #expect(Builder.shimArguments(debug: true, useRosetta: true) == ["--debug", "--vsock"])
    }

    @Test(arguments: [true, false])
    func shimArgumentsUseQemuOnlyWithoutRosetta(debug: Bool) {
        let arguments = Builder.shimArguments(debug: debug, useRosetta: false)

        #expect(arguments.contains("--enable-qemu"))
        #expect(arguments.contains("--vsock"))
        #expect(arguments.contains("--debug") == debug)
        #expect(!Builder.shimArguments(debug: debug, useRosetta: true).contains("--enable-qemu"))
    }

    @Test(arguments: [true, false], [true, false])
    func debugEnabledReadsBackWhatShimArgumentsSet(debug: Bool, useRosetta: Bool) {
        let arguments = Builder.shimArguments(debug: debug, useRosetta: useRosetta)

        #expect(Builder.debugEnabled(inShimArguments: arguments) == debug)
    }

    @Test
    func debugEnabledRecognizesBuildersStartedByEarlierVersions() {
        // Earlier versions always started the shim with `--debug`.
        #expect(Builder.debugEnabled(inShimArguments: ["--debug", "--vsock"]))
        #expect(Builder.debugEnabled(inShimArguments: ["--debug", "--vsock", "--enable-qemu"]))
        #expect(!Builder.debugEnabled(inShimArguments: []))
    }
}
