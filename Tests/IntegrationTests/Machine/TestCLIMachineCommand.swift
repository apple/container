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
import ContainerTestSupport
import Containerization
import Foundation
import MachineAPIClient
import Testing

@Suite
struct TestCLIMachineCommand {
    private let machineImage = "ghcr.io/linuxcontainers/alpine:3.20"

    @Test func testCreate() async throws {
        try await ContainerFixture.with { f in
            let name = "\(f.testID)-machine"
            f.addCleanup { f.cleanupMachine(name) }
            try f.doMachineCreate(name: name, image: machineImage)
            try f.doMachineRemove(name: name)
        }
    }

    @Test func testCreateUsesDaemonConfiguration() async throws {
        try await ContainerFixture.with { f in
            let defaults = try await ClientHealthCheck.loadContainerSystemConfig().machine
            let clientRoot = f.testDir.appending("client")
            let configDirectory = clientRoot.appending("config")
            try FileManager.default.createDirectory(atPath: configDirectory.string, withIntermediateDirectories: true)
            let clientCPUs = defaults.cpus == 1 ? 2 : 1
            let clientMemory = defaults.memory.toUInt64(unit: .bytes) == 1 << 30 ? "2g" : "1g"
            let clientHomeMount = defaults.homeMount.rawValue == "none" ? "ro" : "none"
            try """
            [machine]
            cpus = \(clientCPUs)
            memory = "\(clientMemory)"
            homeMount = "\(clientHomeMount)"
            """.write(toFile: configDirectory.appending("config.toml").string, atomically: true, encoding: .utf8)
            let env = [
                "CONTAINER_APP_ROOT": clientRoot.string,
                "CONTAINER_INSTALL_ROOT": f.testDir.appending("client-install").string,
            ]

            let name = "\(f.testID)-machine"
            f.addCleanup { f.cleanupMachine(name) }
            try f.runMachine(["create", "--no-boot", "--name", name, machineImage], env: env).check()
            let snapshot = try f.doMachineInspect(name: name)
            #expect(snapshot.cpus == defaults.cpus)
            #expect(snapshot.memory == defaults.memory.toUInt64(unit: .bytes))
            #expect(snapshot.homeMount == defaults.homeMount.rawValue)

            let overriddenName = "\(f.testID)-override"
            f.addCleanup { f.cleanupMachine(overriddenName) }
            try f.runMachine(
                [
                    "create", "--no-boot", "--name", overriddenName,
                    "--cpus", "\(clientCPUs)", "--memory", clientMemory, "--home-mount", clientHomeMount,
                    machineImage,
                ], env: env
            ).check()
            let overridden = try f.doMachineInspect(name: overriddenName)
            #expect(overridden.cpus == clientCPUs)
            #expect(overridden.memory == (clientMemory == "1g" ? 1 : 2) << 30)
            #expect(overridden.homeMount == clientHomeMount)
        }
    }

    @Test func testCreateRejectsDots() async throws {
        try await ContainerFixture.with { f in
            let result = try f.runMachine(["create", "--name", "my.bad.name", machineImage])
            #expect(result.status != 0, "create should reject names with dots")
            #expect(result.error.contains("must start and end"), "error should explain the constraint")
        }
    }

    @Test func testCreateNameLongestValid() async throws {
        try await ContainerFixture.with { f in
            // Start with container ID or DNS label length, whichever is shorter.
            // Reduce by length of UUID suffix.
            // Reduce by 1 for dash separator between ID and suffix.
            let maxHostnameLength = min(LinuxContainer.maxIDLength, 63)
            let maxNameLength = maxHostnameLength - MachineConfiguration.containerUUIDLength - 2
            let name = String(repeating: "a", count: maxNameLength)
            f.addCleanup { f.cleanupMachine(name) }
            try f.doMachineCreate(name: name, image: machineImage)
            try f.doMachineBoot(name: name)
        }
    }

    @Test func testCreateNameLongerThanMax() async throws {
        try await ContainerFixture.with { f in
            let maxNameLength = LinuxContainer.maxIDLength - MachineConfiguration.containerUUIDLength - 1
            let name = String(repeating: "a", count: maxNameLength + 1)
            let result = try f.runMachine(["create", "--no-boot", "--name", name, machineImage])
            #expect(result.status != 0, "create should reject names longer than max")
        }
    }

    @Test func testCopyValidation() async throws {
        try await ContainerFixture.with { f in
            // Rejects copying when neither argument is a container machine reference
            let resultLocalOnly = try f.runMachine(["cp", "foo.txt", "bar.txt"])
            #expect(resultLocalOnly.status != 0)
            #expect(resultLocalOnly.error.contains("must be a container machine reference"))

            // Rejects copying between two machines
            let resultMachineToMachine = try f.runMachine(["cp", "mach1:/foo", "mach2:/bar"])
            #expect(resultMachineToMachine.status != 0)
            #expect(resultMachineToMachine.error.contains("not supported"))

            // Rejects copying to an unknown machine
            let resultUnknown = try f.runMachine(["cp", "/tmp/nonexistent", "\(f.testID)-unknown:/tmp/out"])
            #expect(resultUnknown.status != 0)
        }
    }

    @Test func testCopyStoppedMachine() async throws {
        try await ContainerFixture.with { f in
            let name = "\(f.testID)-cp-stopped"
            f.addCleanup { f.cleanupMachine(name) }
            let createResult = try f.runMachine(["create", "--no-boot", "--name", name, machineImage])
            #expect(createResult.status == 0, "create --no-boot should succeed: \(createResult.error)")

            let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(f.testID)-stopped.txt")
            try "hello".write(to: tempFile, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: tempFile) }

            let result = try f.runMachine(["cp", tempFile.path, "\(name):/tmp/stopped.txt"])
            #expect(result.status != 0, "cp to a stopped machine should fail")
            #expect(result.error.contains("is not running"))
        }
    }

    @Test func testCopyInAndOut() async throws {
        try await ContainerFixture.with { f in
            let name = "\(f.testID)-cp"
            f.addCleanup { f.cleanupMachine(name) }
            try f.doMachineCreate(name: name, image: machineImage)
            try f.doMachineBoot(name: name)

            let payload = "hello-machine-cp-\(f.testID)\n"
            let srcFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(f.testID)-in.txt")
            let dstFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(f.testID)-out.txt")
            let colonDstFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(f.testID)-colon-out.txt")
            try payload.write(to: srcFile, atomically: true, encoding: .utf8)
            defer {
                try? FileManager.default.removeItem(at: srcFile)
                try? FileManager.default.removeItem(at: dstFile)
                try? FileManager.default.removeItem(at: colonDstFile)
            }

            // Copy a file in, then read it back
            let remotePath = "/tmp/cp-test-\(f.testID).txt"
            let copyInResult = try f.runMachine(["cp", srcFile.path, "\(name):\(remotePath)"])
            #expect(copyInResult.status == 0, "copy in should succeed: \(copyInResult.error)")

            let readBackResult = try f.runMachine(["run", "-n", name, "--", "cat", remotePath])
            #expect(readBackResult.status == 0, "cat inside machine should succeed: \(readBackResult.error)")
            #expect(readBackResult.output == payload)

            // Copy a file out and compare the content
            let copyOutResult = try f.runMachine(["cp", "\(name):\(remotePath)", dstFile.path])
            #expect(copyOutResult.status == 0, "copy out should succeed: \(copyOutResult.error)")
            let copiedContent = try String(contentsOf: dstFile, encoding: .utf8)
            #expect(copiedContent == payload)

            // Copy a file whose path contains a colon (issue #1969)
            let colonRemotePath = "/tmp/app-2026-07-20T10:30:00-\(f.testID).log"
            let colonInResult = try f.runMachine(["cp", srcFile.path, "\(name):\(colonRemotePath)"])
            #expect(colonInResult.status == 0, "copy in with colon in path should succeed: \(colonInResult.error)")

            let colonOutResult = try f.runMachine(["cp", "\(name):\(colonRemotePath)", colonDstFile.path])
            #expect(colonOutResult.status == 0, "copy out with colon in path should succeed: \(colonOutResult.error)")
            let colonCopiedContent = try String(contentsOf: colonDstFile, encoding: .utf8)
            #expect(colonCopiedContent == payload)
        }
    }

    @Test func testCreateRejectsNonNumericUserGroup() async throws {
        try await ContainerFixture.with { f in
            let name = "\(f.testID)-machine"
            let result = try f.runMachine(["create", "--no-boot", "--name", name, "--user", "devuser:notanumber", machineImage])
            #expect(result.status != 0, "create should reject a non-numeric group in --user")
            #expect(result.error.contains("must be numeric"), "error should explain the constraint")
        }
    }
}
