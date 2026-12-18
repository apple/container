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
import ContainerPersistence
import ContainerResource
import ContainerizationError
import Foundation
import Logging

/// A worker and the time its start or setup began.
private struct PreparedWorker: Sendable {
    let provisioner: any NodeProvisioner
    let since: Date
}

extension ClusterBootstrapper {
    /// Builds a bootstrapper with a provisioner for each node in a stored cluster configuration.
    public init(configuration: ClusterConfiguration, containerSystemConfig: ContainerSystemConfig) throws {
        var controlPlane: LinuxNodeProvisioner?
        var workers: [LinuxNodeProvisioner] = []
        for node in configuration.nodes {
            let provisioner = try LinuxNodeProvisioner(
                name: node.name, clusterName: configuration.name, roles: node.roles,
                containerSystemConfig: containerSystemConfig)
            if node.name == configuration.name {
                controlPlane = provisioner
            } else {
                workers.append(provisioner)
            }
        }
        guard let controlPlane else {
            throw ContainerizationError(
                .internalError, message: "control plane \(configuration.name) not in cluster configuration")
        }
        self.init(
            name: configuration.name,
            kubernetesVersion: configuration.kubernetesVersion,
            cni: configuration.cni,
            fqdn: configuration.fqdn,
            sharedImageStore: configuration.sharedImageStore,
            controlPlane: controlPlane,
            workers: workers
        )
    }

    /// Starts the stopped nodes of an existing cluster, re-applies node setup on the running ones,
    /// waits for the cluster to be ready and refreshes its kubeconfig.
    /// On failure, stops the nodes it started before re-throwing.
    ///
    /// - Parameters:
    ///   - configuration: The stored configuration of the cluster.
    ///   - progress: Called with a description at the start of each step.
    ///   - log: Logger for node and bootstrap steps.
    /// - Throws: The first error from a provisioner or start step.
    public func start(configuration: ClusterConfiguration, progress: @Sendable (String) -> Void, log: Logger) async throws {
        try validateNodeNames()

        let client = ContainerClient()
        let snapshots = try await client.list(
            filters: ContainerListFilters().withPlugin(ClusterHelper.pluginName))
        let toStart = try ClusterHelper.nodesToStart(configuration: configuration, snapshots: snapshots)

        let restartNames = ClusterHelper.workersToRestart(
            configuration: configuration, snapshots: snapshots, controlPlaneStarting: toStart.contains(name))
        let startNames = toStart + restartNames

        try ClusterHelper.checkNodeStartPrerequisites(
            configuration: configuration, snapshots: snapshots, toStart: startNames,
            hostStoreSocketPath: ClusterHelper.hostStoreSocketPath)

        for workerName in restartNames {
            log.info("Stopping running worker to refresh the control-plane address", metadata: ["node": "\(workerName)"])
            try await client.stop(
                id: workerName,
                opts: ContainerStopOptions(timeoutInSeconds: ClusterHelper.nodeStopTimeoutSeconds, signal: nil))
        }

        do {
            try await startNodes(
                configuration: configuration, startNames: startNames, client: client, progress: progress, log: log)
            progress("Waiting for cluster to be ready")
            try await waitForStartedCluster(configuration: configuration, client: client, log: log)
        } catch {
            await stopNodes(names: startNames, client: client, log: log)
            throw error
        }

        progress("Writing kubeconfig")
        do {
            let rawConfig = try await ClusterHelper.fetchConfig(containerId: name, client: client, log: log)
            let kubeConfig = try await ClusterHelper.transformConfig(
                rawConfig, containerId: name, fqdn: configuration.fqdn, client: client)
            try ClusterHelper.mergeConfig(kubeConfig, containerId: name, setCurrentContext: true, log: log)
        } catch {
            log.warning("failed to write kubeconfig", metadata: ["name": "\(name)", "error": "\(error)"])
            log.info("cluster is running; use 'container cluster write-config --name \(name)' to write the kubeconfig")
        }
    }

    /// Boots the nodes in `startNames` and re-applies node setup on every other node, then waits for each
    /// node's kubelet to report to the API server.
    private func startNodes(
        configuration: ClusterConfiguration, startNames: [String], client: ContainerClient,
        progress: @Sendable (String) -> Void, log: Logger
    ) async throws {
        if startNames.contains(name) {
            progress("Starting control plane")
            let controlPlaneStart = Date()
            try await ClusterHelper.startNode(id: name, client: client)
            try await ClusterHelper.waitForNodeBooted(containerId: name, client: client, log: log)
            try await controlPlane.reapplyNetworkSettings(log: log)
            try await ClusterHelper.waitForAPIServer(containerId: name, client: client, log: log)
            try await ClusterHelper.waitForNodeLease(
                nodeName: name, clusterName: name, since: controlPlaneStart, client: client, log: log)
        } else {
            try await ClusterHelper.waitForNodeBooted(containerId: name, client: client, log: log)
            try await controlPlane.reapplyNetworkSettings(log: log)
            try await ClusterHelper.waitForAPIServer(containerId: name, client: client, log: log)
        }

        if workers.isEmpty {
            return
        }
        let controlPlaneAddress = try await controlPlane.address(log: log)
        let clusterName = name
        let preparedWorkers = try await withThrowingTaskGroup(of: PreparedWorker.self) { group in
            for worker in workers {
                let starting = startNames.contains(worker.name)
                if starting {
                    progress("Starting worker \(worker.name)")
                }
                group.addTask {
                    let since = Date()
                    if starting {
                        try await ClusterHelper.startNode(id: worker.name, client: client)
                    }
                    try await ClusterHelper.waitForNodeBooted(containerId: worker.name, client: client, log: log)
                    try await worker.reapplyNetworkSettings(log: log)
                    if configuration.fqdn == nil {
                        try await worker.setControlPlaneHost(host: clusterName, address: controlPlaneAddress, log: log)
                    }
                    return PreparedWorker(provisioner: worker, since: since)
                }
            }
            var results: [PreparedWorker] = []
            for try await result in group {
                results.append(result)
            }
            return results
        }

        for worker in preparedWorkers {
            try await ClusterHelper.waitForNodeLease(
                nodeName: worker.provisioner.name, clusterName: name, since: worker.since, client: client, log: log)
            if ClusterHelper.skipsCNI(cni: configuration.cni) {
                try await worker.provisioner.waitForRegistered(log: log)
            } else {
                try await worker.provisioner.waitForReady(log: log)
            }
        }
    }

    /// Waits for the API server and, when a CNI is installed, for node readiness, cluster DNS and pod network routes.
    private func waitForStartedCluster(configuration: ClusterConfiguration, client: ContainerClient, log: Logger) async throws {
        if ClusterHelper.skipsCNI(cni: configuration.cni) {
            try await ClusterHelper.waitForAPIServer(containerId: name, client: client, log: log)
            return
        }
        try await ClusterHelper.waitForReady(containerId: name, client: client, log: log)
        let currentAddress = try await controlPlane.address(log: log)
        try await ClusterHelper.waitForClusterDNS(
            clusterName: name, controlPlaneAddress: currentAddress, client: client, log: log)
        if ClusterHelper.usesDefaultCNI(cni: configuration.cni) && configuration.nodes.count > 1 {
            try await ClusterHelper.waitForPodNetworkRoutes(
                clusterName: name, expectedNodeCount: configuration.nodes.count, client: client, log: log)
        }
    }

    /// Stops the named nodes, logging each failure.
    private func stopNodes(names: [String], client: ContainerClient, log: Logger) async {
        for nodeName in names {
            log.warning("Stopping node after a failed start", metadata: ["node": "\(nodeName)"])
            do {
                try await client.stop(
                    id: nodeName,
                    opts: ContainerStopOptions(timeoutInSeconds: ClusterHelper.nodeStopTimeoutSeconds, signal: nil))
            } catch {
                log.error("failed to stop node", metadata: ["node": "\(nodeName)", "error": "\(error)"])
            }
        }
    }
}
