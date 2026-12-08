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

import ContainerTestSupport
import Foundation
import Testing

@Suite(.serialized)
struct TestClusterCreateCleanupSerial {

    /// If a container occupying the control-plane name already exists and isn't owned by
    /// the cluster plugin, `cluster create` must fail (name collision) without deleting it.
    @Test func testFailedCreateDoesNotTeardownUnrelatedControlPlaneNameContainer() async throws {
        try await ContainerFixture.with { f in
            let name = "cluster-\(f.testID)"

            try await f.doLongRun(name: name, autoRemove: false, waitUntilRunning: true)
            f.addCleanup {
                try? f.doStop(name)
                try? f.doRemove(name, force: true)
            }
            let preExistingId = try f.getContainerId(name)

            try f.restoreWarmupImage(.kindestNodeV1_35_5)
            let result = try f.run(["cluster", "create", "--name", name])
            print("[cluster-create-cleanup] cluster create stderr: \(result.error)")
            #expect(result.status != 0)

            // The pre-existing, unrelated container must survive untouched.
            #expect(try f.getContainerId(name) == preExistingId)
        }
    }

    /// If a container occupying a would-be worker name already exists and isn't owned by
    /// the cluster plugin, the control-plane node that *was* legitimately created should be
    /// torn down on failure, but the unrelated worker-named container must be left alone.
    @Test func testFailedCreateDoesNotTeardownUnrelatedWorkerNameContainer() async throws {
        try await ContainerFixture.with { f in
            let name = "cluster-\(f.testID)"
            let workerName = "\(name)-worker-1"
            f.addCleanup { _ = try? f.run(["cluster", "delete", "--name", name]) }

            try await f.doLongRun(name: workerName, autoRemove: false, waitUntilRunning: true)
            f.addCleanup {
                try? f.doStop(workerName)
                try? f.doRemove(workerName, force: true)
            }
            let preExistingId = try f.getContainerId(workerName)

            try f.restoreWarmupImage(.kindestNodeV1_35_5)
            let result = try f.run(["cluster", "create", "--name", name, "--workers", "1"])
            print("[cluster-create-cleanup] cluster create stderr: \(result.error)")
            #expect(result.status != 0)

            // The unrelated worker-named container must survive untouched.
            #expect(try f.getContainerId(workerName) == preExistingId)

            // The control-plane node this run legitimately created should have been torn down.
            #expect(throws: (any Error).self) { try f.getContainerStatus(name) }
        }
    }

    /// While a create is still provisioning, it has no running nodes, so a second create for the
    /// same name used to treat its record as stale and replace it. The second create must fail instead.
    @Test func testConcurrentCreateOfSameNameFails() async throws {
        try await ContainerFixture.with { f in
            let name = "cluster-\(f.testID)"
            let first = Task.detached { try f.createCluster(name: name) }
            try await f.waitForClusterState(name: name, "creating")

            let second = try f.run(["cluster", "create", "--name", name, "--workers", "1"])
            print("[cluster-create-cleanup] second cluster create stderr: \(second.error)")
            #expect(second.status != 0)
            #expect(second.error.contains("already being created"))

            _ = try await first.value
            #expect(try f.clusterState(name: name) == "running")
            #expect(throws: (any Error).self) { try f.getContainerStatus("\(name)-worker-1") }
        }
    }

    /// Interrupting `cluster create` closes its connection to the cluster service, which must
    /// tear down the nodes it started and remove the cluster record.
    @Test func testInterruptedCreateTearsDownNodes() async throws {
        try await ContainerFixture.with { f in
            let name = "cluster-\(f.testID)"
            f.addCleanup { _ = try? f.run(["cluster", "delete", "--name", name]) }
            try f.restoreWarmupImage(.kindestNodeV1_35_5)

            let create = Task.detached { try f.run(["cluster", "create", "--name", name]) }
            try await f.waitForContainerRunning(name, attempts: 120)

            let interrupt = Process()
            interrupt.executableURL = URL(filePath: "/usr/bin/pkill")
            interrupt.arguments = ["-INT", "-f", "create --name \(name)"]
            try interrupt.run()
            interrupt.waitUntilExit()
            #expect(try await create.value.status != 0)

            var removed = false
            for _ in 0..<60 where !removed {
                removed = (try? f.getContainerStatus(name)) == nil
                if !removed { try await Task.sleep(for: .seconds(1)) }
            }
            #expect(removed)
            #expect(throws: (any Error).self) { try f.clusterState(name: name) }
        }
    }

    /// Invalid `--workers` values must be rejected before any node is created.
    @Test(arguments: ["count=0,cpus=4", "memory=x", "cpus=0", "1025"])
    func testInvalidWorkersFailsBeforeCreatingNodes(_ workers: String) async throws {
        try await ContainerFixture.with { f in
            let name = "cluster-\(f.testID)"
            f.addCleanup { _ = try? f.run(["cluster", "delete", "--name", name]) }

            let result = try f.run(["cluster", "create", "--name", name, "--workers", workers])
            print("[cluster-create-cleanup] cluster create stderr: \(result.error)")
            #expect(result.status != 0)

            #expect(throws: (any Error).self) { try f.getContainerStatus(name) }
            #expect(throws: (any Error).self) { try f.getContainerStatus("\(name)-worker-1") }
        }
    }
}
