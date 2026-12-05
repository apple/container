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

import ContainerOS
import Containerization
import ContainerizationError
import Logging

/// Keeps a guest's virtiofs shares from filling the host's file tables.
///
/// The virtiofs device holds a host file descriptor for each inode the guest has
/// looked up and not yet forgotten. While host open files are above the policy's
/// threshold, this asks the guest to drop its unused dentries and inodes
/// (`vm.drop_caches=2`). The guest kernel then sends FORGET for each inode and the
/// device closes the matching descriptors. The guest's page cache is not touched.
struct VirtiofsCacheReclaimer: Sendable {
    let container: LinuxContainer
    let policy: VirtiofsReclaimPolicy
    let pollInterval: Duration
    let log: Logger

    init(
        container: LinuxContainer,
        policy: VirtiofsReclaimPolicy = .default,
        pollInterval: Duration = .seconds(5),
        log: Logger
    ) {
        self.container = container
        self.policy = policy
        self.pollInterval = pollInterval
        self.log = log
    }

    /// Polls until the task is cancelled.
    func run() async {
        let clock = ContinuousClock()
        var lastReclaim: ContinuousClock.Instant?
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: pollInterval)
            } catch {
                return
            }

            let pressure: OpenFilePressure
            do {
                pressure = try OpenFilePressure.current()
            } catch {
                log.debug("failed to read host open file counts", metadata: ["error": "\(error)"])
                continue
            }

            let now = clock.now
            guard policy.shouldReclaim(pressure, sinceLastReclaim: lastReclaim.map { now - $0 }) else {
                continue
            }
            lastReclaim = now

            do {
                try await dropGuestInodeCaches()
                log.info(
                    "host open files high; dropped guest dentry and inode caches to release virtiofs file descriptors",
                    metadata: [
                        "openFiles": "\(pressure.openFiles)",
                        "limit": "\(pressure.limit)",
                    ])
            } catch {
                log.warning("failed to drop guest dentry and inode caches", metadata: ["error": "\(error)"])
            }
        }
    }

    private func dropGuestInodeCaches() async throws {
        try await container.withVirtualMachineInstance { vm in
            let agent = try await vm.dialAgent()
            do {
                // The sysctl call is not part of the VirtualMachineAgent protocol.
                guard let vminitd = agent as? Vminitd else {
                    throw ContainerizationError(.unsupported, message: "guest agent does not support sysctl")
                }
                try await vminitd.sysctl(settings: ["vm.drop_caches": "2"])
            } catch {
                try? await agent.close()
                throw error
            }
            try await agent.close()
        }
    }
}
