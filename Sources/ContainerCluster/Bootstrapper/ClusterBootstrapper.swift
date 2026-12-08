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
import ContainerizationError
import Logging

/// Bootstraps a Kubernetes cluster out of nodes managed by `NodeProvisioner`s.
///
/// The bootstrapper owns the cluster-level sequence: starting the control plane, running
/// kubeadm init, joining workers and waiting for readiness.
/// The caller decides the topology by supplying the provisioners; the bootstrapper delegates
/// the per-node lifecycle to them. `NodeProvisioner` is the extension point for new kinds
/// of node.
public struct ClusterBootstrapper: Sendable {
    let name: String
    let kubernetesVersion: String
    let cni: String?
    let fqdn: String?
    let sharedImageStore: Bool
    let controlPlane: any NodeProvisioner
    let workers: [any NodeProvisioner]

    /// - Parameters:
    ///   - name: Cluster name, also the control-plane node's name.
    ///   - kubernetesVersion: Exact Kubernetes version for kubeadm, e.g. `v1.35.5`. It must match the version installed on the nodes.
    ///   - cni: Path to a CNI manifest, `"NONE"` to skip installing one, or nil for the default.
    ///   - fqdn: DNS name for the API server, added to its certificate SANs.
    ///   - sharedImageStore: Points the kubelet at cluster-shim's image service. The provisioners
    ///     must install cluster-shim on the nodes.
    ///   - controlPlane: Provisioner for the control-plane node, whose name must be `name`. Its roles include
    ///     `StandardRoles.worker` when the cluster has no separate workers.
    ///   - workers: Provisioners for the worker nodes to join, in order. Each must be named
    ///     `ClusterHelper.workerName(cluster:index:)`, which `list` and `delete` rely on.
    public init(
        name: String,
        kubernetesVersion: String,
        cni: String?,
        fqdn: String?,
        sharedImageStore: Bool,
        controlPlane: any NodeProvisioner,
        workers: [any NodeProvisioner]
    ) {
        self.name = name
        self.kubernetesVersion = kubernetesVersion
        self.cni = cni
        self.fqdn = fqdn
        self.sharedImageStore = sharedImageStore
        self.controlPlane = controlPlane
        self.workers = workers
    }

    var skipCNI: Bool { ClusterHelper.skipsCNI(cni: cni) }

    /// `list` and `delete` find nodes by name, and the bootstrapper execs into the control plane
    /// by cluster name, so the provisioners' names must follow the cluster's naming scheme.
    func validateNodeNames() throws {
        guard controlPlane.name == name else {
            throw ContainerizationError(
                .invalidArgument,
                message: "control-plane node name \(controlPlane.name) must match cluster name \(name)")
        }
        for (index, worker) in workers.enumerated() {
            let expected = ClusterHelper.workerName(cluster: name, index: index + 1)
            guard worker.name == expected else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "worker node name \(worker.name) must be \(expected)")
            }
        }
    }

    /// Creates the cluster. It does not write a kubeconfig: that belongs to the caller, whose
    /// `KUBECONFIG` decides where it goes. On failure or cancellation, tears down every node this
    /// bootstrapper started before re-throwing.
    ///
    /// - Parameters:
    ///   - progress: Called with a description at the start of each step.
    ///   - log: Logger for node and bootstrap steps.
    /// - Throws: The first error from a provisioner or bootstrap step, or `CancellationError`, after cleanup.
    public func create(progress: @Sendable (String) async -> Void, log: Logger) async throws {
        let provisioner = controlPlane
        try validateNodeNames()
        func step(_ description: String) async throws {
            try Task.checkCancellation()
            await progress(description)
        }

        try await step("Starting cluster")
        try await provisioner.provision(log: log)

        let client = ContainerClient()
        var startedWorkers: [any NodeProvisioner] = []
        do {
            let vmIP = try await provisioner.address(log: log)
            var sans = ["127.0.0.1"]
            if let fqdn { sans.append(contentsOf: [vmIP, fqdn]) }

            let controlPlaneEndpoint = ClusterHelper.controlPlaneEndpointHost(clusterName: name, fqdn: fqdn)

            try await step("Running kubeadm init")
            try await bootstrapControlPlane(
                nodeID: name, apiServerSANs: sans, advertiseAddress: vmIP,
                controlPlaneEndpoint: controlPlaneEndpoint,
                schedulable: provisioner.roles.contains(StandardRoles.worker),
                client: client, log: log)

            if !workers.isEmpty {
                let (token, caCertHash) = try await createJoinToken(nodeID: name, client: client)
                let joinEndpoint = "\(controlPlaneEndpoint):\(ClusterHelper.clusterContainerPort)"
                for workerProvisioner in workers {
                    try await step("Joining worker \(workerProvisioner.name)")
                    try await workerProvisioner.provision(log: log)
                    startedWorkers.append(workerProvisioner)
                    if fqdn == nil {
                        try await workerProvisioner.setControlPlaneHost(host: name, address: vmIP, log: log)
                    }
                    try await workerProvisioner.join(
                        controlPlaneEndpoint: joinEndpoint,
                        token: token, caCertHash: caCertHash, log: log)
                    if skipCNI {
                        try await workerProvisioner.waitForRegistered(log: log)
                    } else {
                        try await workerProvisioner.waitForReady(log: log)
                    }
                }
            }

            if skipCNI {
                try await step("Waiting for API server")
                try await ClusterHelper.waitForAPIServer(containerId: name, client: client, log: log)
            } else {
                try await step("Waiting for cluster to be ready")
                try await ClusterHelper.waitForReady(containerId: name, client: client, log: log)
            }
        } catch {
            // An unstructured task does not inherit cancellation, so a cancelled create still removes every node.
            let startedNodes = startedWorkers + [provisioner]
            await Task {
                for node in startedNodes {
                    try? await node.teardown(log: log)
                }
            }.value
            throw error
        }
    }
}
