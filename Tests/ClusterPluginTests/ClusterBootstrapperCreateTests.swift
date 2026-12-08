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

import Logging
import Testing

@testable import ContainerCluster

@Suite("ClusterBootstrapper.create")
struct ClusterBootstrapperCreateTests {
    /// Tracks the calls made to a fake node.
    actor NodeLog {
        private(set) var provisioned = false
        private(set) var tornDown = false
        private(set) var cancelledDuringTeardown = false
        private var arrivals: [CheckedContinuation<Void, Never>] = []
        private var arrived = false

        func provision() { provisioned = true }

        func teardown() {
            tornDown = true
            cancelledDuringTeardown = Task.isCancelled
        }

        func arrive() {
            arrived = true
            arrivals.forEach { $0.resume() }
            arrivals = []
        }

        func waitForArrival() async {
            guard !arrived else { return }
            await withCheckedContinuation { arrivals.append($0) }
        }
    }

    /// A control-plane node that starts, then blocks in `address` until its task is cancelled.
    struct BlockingNode: NodeProvisioner {
        let name: String
        let roles = [StandardRoles.controlPlane, StandardRoles.worker]
        let log: NodeLog

        func provision(log _: Logger) async throws { await log.provision() }
        func address(log _: Logger) async throws -> String {
            await log.arrive()
            try await Task.sleep(for: .seconds(3600))
            return "192.168.64.2"
        }
        func join(controlPlaneEndpoint _: String, token _: String, caCertHash _: String, log _: Logger) async throws {}
        func setControlPlaneHost(host _: String, address _: String, log _: Logger) async throws {}
        func reapplyNetworkSettings(log _: Logger) async throws {}
        func waitForReady(log _: Logger) async throws {}
        func waitForRegistered(log _: Logger) async throws {}
        func teardown(log _: Logger) async throws { await log.teardown() }
    }

    @Test func cancelledCreateTearsDownStartedNodesWithoutCancellingTheTeardown() async throws {
        let nodeLog = NodeLog()
        let bootstrapper = ClusterBootstrapper(
            name: "dev", kubernetesVersion: "v1.35.5", cni: nil, fqdn: nil, sharedImageStore: false,
            controlPlane: BlockingNode(name: "dev", log: nodeLog), workers: [])
        let create = Task { try await bootstrapper.create(progress: { _ in }, log: Logger(label: "test")) }
        await nodeLog.waitForArrival()
        create.cancel()
        do {
            try await create.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
        }
        #expect(await nodeLog.provisioned)
        #expect(await nodeLog.tornDown)
        #expect(await !nodeLog.cancelledDuringTeardown)
    }
}
