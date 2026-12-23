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
import ContainerizationError
import Foundation
import SystemPackage
import Testing

struct MachineConfigTests {
    @Test func virtualizationDefaultsToFalse() throws {
        let config = MachineConfig.default
        #expect(config.virtualization == false)
        #expect(config.kernelPath == nil)
    }

    @Test func withSetsVirtualizationTrue() throws {
        let updated = try MachineConfig.default.with(["virtualization": "true"])
        #expect(updated.virtualization == true)
    }

    @Test func withSetsVirtualizationFalse() throws {
        let enabled = try MachineConfig.default.with(["virtualization": "true"])
        let cleared = try enabled.with(["virtualization": "false"])
        #expect(cleared.virtualization == false)
    }

    @Test func withRejectsBogusBoolean() {
        #expect(throws: ContainerizationError.self) {
            try MachineConfig.default.with(["virtualization": "yes"])
        }
    }

    @Test func withSetsKernelPath() throws {
        let updated = try MachineConfig.default.with(["kernel": "/opt/kernels/vmlinux"])
        #expect(updated.kernelPath == FilePath("/opt/kernels/vmlinux"))
    }

    @Test func withEmptyKernelClearsKernelPath() throws {
        let withCustom = try MachineConfig.default.with(["kernel": "/opt/kernels/vmlinux"])
        #expect(withCustom.kernelPath == FilePath("/opt/kernels/vmlinux"))
        let cleared = try withCustom.with(["kernel": ""])
        #expect(cleared.kernelPath == nil)
    }

    @Test func withSetsClearsAndValidatesInitImage() throws {
        let set = try MachineConfig.default.with(["init-image": "ghcr.io/example/vminit:1.0"])
        #expect(set.initImage == "ghcr.io/example/vminit:1.0")
        #expect(try set.with(["cpus": "8"]).initImage == set.initImage)
        #expect(try set.with(["init-image": ""]).initImage == nil)
        #expect(throws: ContainerizationError.self) { try set.with(["init-image": "not a valid ref!"]) }
    }

    @Test func withPreservesUnchangedFields() throws {
        let updated = try MachineConfig.default.with([
            "virtualization": "true",
            "kernel": "/opt/kernels/vmlinux",
        ])
        #expect(updated.cpus == MachineConfig.default.cpus)
        #expect(updated.memory.toUInt64(unit: .bytes) == MachineConfig.default.memory.toUInt64(unit: .bytes))
        #expect(updated.homeMount == MachineConfig.default.homeMount)
    }

    @Test func decodingMissingFieldsUsesDefaults() throws {
        // Older boot-config.json files predate virtualization/kernel — they must still load.
        let legacy = #"{"cpus":4,"memory":"1gb","homeMount":"rw"}"#
        let data = Data(legacy.utf8)
        let decoded = try JSONDecoder().decode(MachineConfig.self, from: data)
        #expect(decoded.cpus == 4)
        #expect(decoded.virtualization == false)
        #expect(decoded.kernelPath == nil)
    }

    @Test func roundTripJSON() throws {
        let config = try MachineConfig.default.with([
            "virtualization": "true",
            "kernel": "/some/vmlinux",
        ])
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(MachineConfig.self, from: data)
        #expect(decoded.virtualization == true)
        #expect(decoded.kernelPath == FilePath("/some/vmlinux"))
    }

    @Test func withOutOfRangeMemoryThrows() {
        #expect(throws: (any Error).self) {
            _ = try MachineConfig.default.with(["memory": "99999999999999999999999p"])
        }
    }

    @Test func withNegativeMemoryThrows() {
        #expect {
            _ = try MachineConfig.default.with(["memory": "-1g"])
        } throws: { error in
            String(describing: error).contains("is negative")
        }
    }

    @Test func settableKeysIncludeNewFields() {
        let keys = MachineConfig.settableKeys.map(\.key)
        #expect(keys.contains("virtualization"))
        #expect(keys.contains("kernel"))
    }
}
