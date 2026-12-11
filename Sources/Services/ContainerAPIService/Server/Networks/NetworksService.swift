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
import ContainerNetworkClient
import ContainerPersistence
import ContainerPlugin
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOS
import Foundation
import Logging
import SystemPackage

public actor NetworksService {
    struct NetworkEntry {
        var configuration: NetworkConfiguration
        var status: NetworkStatus
        var client: ContainerNetworkClient.NetworkClient
    }

    private let pluginLoader: PluginLoader
    private let resourceRoot: FilePath
    private let containersService: ContainersService
    private let log: Logger
    private let debugHelpers: Bool

    private let store: FilesystemEntityStore<NetworkConfiguration>
    private let networkPlugins: [Plugin]
    private var busyNetworks = Set<String>()

    /// How long `create` waits for a new network's helper to answer. A helper normally answers in milliseconds, but the
    /// first one started on a fresh system can take several seconds.
    private static let helperReadyTimeout: Duration = .seconds(20)

    private let stateLock = AsyncLock()
    private var serviceStates = [String: NetworkEntry]()

    public init(
        pluginLoader: PluginLoader,
        resourceRoot: FilePath,
        containersService: ContainersService,
        defaultNetworkConfiguration: NetworkConfiguration,
        log: Logger,
        debugHelpers: Bool = false,
    ) async throws {
        self.pluginLoader = pluginLoader
        self.resourceRoot = resourceRoot
        self.containersService = containersService
        self.log = log
        self.debugHelpers = debugHelpers

        try FileManager.default.createDirectory(atPath: resourceRoot.string, withIntermediateDirectories: true)
        self.store = try FilesystemEntityStore<NetworkConfiguration>(
            path: resourceRoot,
            type: "network",
            log: log
        )

        let networkPlugins =
            pluginLoader
            .findPlugins()
            .filter { $0.hasType(.network) }
        guard !networkPlugins.isEmpty else {
            throw ContainerizationError(.internalError, message: "cannot find any plugins with type network")
        }
        self.networkPlugins = networkPlugins

        let configurations = try await store.list()
        for configuration in configurations {
            var effectiveConfiguration = configuration

            // If there's a default network in the store, always update it with the
            // computed default network configuration from the apiserver to ensure we
            // have the correct default values configured.
            if effectiveConfiguration.id == NetworkClient.defaultNetworkName {
                effectiveConfiguration = defaultNetworkConfiguration
                try await store.update(effectiveConfiguration)
            }

            // Start up the network.
            // This call will normally take ~20-100ms to complete after service
            // registration, but on a fresh system (e.g. CI runner), it may take
            // 5 seconds or considerably more from the registration of this first
            // network service to its execution.
            do {
                try await registerService(configuration: effectiveConfiguration)
                let client = try Self.getClient(configuration: effectiveConfiguration)
                let networkStatus = try await client.status()
                serviceStates[effectiveConfiguration.id] = NetworkEntry(
                    configuration: effectiveConfiguration,
                    status: networkStatus,
                    client: client
                )
                // Not awaited: a helper that answers status but stalls on retain would block API server start.
                let id = effectiveConfiguration.id
                Task { await self.retain(network: id) }
            } catch {
                log.error(
                    "failed to start network",
                    metadata: [
                        "id": "\(effectiveConfiguration.id)",
                        "error": "\(error)",
                    ])
            }
        }
    }

    /// List all networks registered with the service.
    public func list() async throws -> [NetworkResource] {
        log.debug("NetworksService: enter", metadata: ["func": "\(#function)"])
        defer { log.debug("NetworksService: exit", metadata: ["func": "\(#function)"]) }

        return serviceStates.values
            .map { NetworkResource(configuration: $0.configuration, status: $0.status) }
            .sorted { $0.id < $1.id }
    }

    /// Create a new network from the provided configuration.
    public func create(configuration: NetworkConfiguration) async throws -> NetworkResource {
        log.debug(
            "NetworksService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(configuration.id)",
            ]
        )
        defer {
            log.debug(
                "NetworksService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(configuration.id)",
                ]
            )
        }

        //Ensure that the network is not named "none"
        if configuration.id == NetworkClient.noNetworkName {
            throw ContainerizationError(.unsupported, message: "network \(configuration.id) is not a valid name")
        }

        // Ensure nobody is manipulating the network already.
        guard !busyNetworks.contains(configuration.id) else {
            throw ContainerizationError(.exists, message: "network \(configuration.id) has a pending operation")
        }

        busyNetworks.insert(configuration.id)
        defer { busyNetworks.remove(configuration.id) }

        // Ensure the network doesn't already exist.
        return try await self.stateLock.withLock { _ in
            guard await self.serviceStates[configuration.id] == nil else {
                throw ContainerizationError(.exists, message: "network \(configuration.id) already exists")
            }
            // A network that is persisted but isn't in the state is one that failed to start, or whose record this
            // version couldn't read. It exists either way, and its record must not be touched.
            if try self.store.hasMetadata(configuration.id) {
                let path = try self.store.entityPath(configuration.id)
                let reason = try await self.store.retrieve(configuration.id) == nil ? "its record could not be read" : "it is not running"
                throw ContainerizationError(
                    .exists,
                    message: "network \(configuration.id) exists on disk at \(path) but \(reason)"
                )
            }

            do {
                // The network isn't running and isn't persisted, so a launchd job with its label was left behind by
                // an attempt that failed or was interrupted. Remove it first: launchd refuses to load a second job
                // with the same label, and the helper would be started with the old job's arguments.
                try? await self.deregisterService(configuration: configuration)

                // Create and start the network.
                try await self.registerService(configuration: configuration)
                let client = try Self.getClient(configuration: configuration)

                // Ensure the network is running. The helper is started by launchd, and one that can't create its network
                // exits and is respawned. A request to it can then wait without ever getting a reply or an error.
                let networkStatus: NetworkStatus
                do {
                    networkStatus = try await HelperReadiness.awaitReady(
                        timeout: Self.helperReadyTimeout,
                        request: { try await client.status() },
                        expire: { try? await self.deregisterService(configuration: configuration) }
                    )
                } catch is HelperReadiness.Expired {
                    throw ContainerizationError(
                        .timeout,
                        message:
                            "the helper for network \(configuration.id) did not become ready within \(Self.helperReadyTimeout), "
                            + "it may have exited, check `container system logs`"
                    )
                } catch let error as ContainerizationError where error.code == .interrupted {
                    throw await self.helperExitedError(configuration: configuration, underlying: error)
                }

                let finalConfiguration = try NetworkConfiguration(
                    name: configuration.name,
                    mode: configuration.mode,
                    ipv4Subnet: configuration.ipv4Subnet,
                    ipv6Subnet: configuration.ipv6Subnet,
                    labels: configuration.labels,
                    plugin: configuration.plugin,
                    options: configuration.options
                )

                let entry = NetworkEntry(configuration: finalConfiguration, status: networkStatus, client: client)
                await self.setServiceState(key: finalConfiguration.id, value: entry)

                // Persist the configuration data.
                try await self.store.create(finalConfiguration)
                return NetworkResource(configuration: finalConfiguration, status: networkStatus)
            } catch {
                await self.cleanUpFailedCreate(configuration: configuration)
                throw error
            }
        }
    }

    /// The error for a network helper that went away before it could report its status.
    ///
    /// The helper starts on its own after its service is registered. When it can't create the network it logs why and
    /// exits, and all the caller sees is the connection to it dropping. Don't pass that on as it is: it reads as if the
    /// connection to the API server had failed, which it hasn't.
    private func helperExitedError(configuration: NetworkConfiguration, underlying: ContainerizationError) -> ContainerizationError {
        log.error(
            "network helper exited before reporting its status",
            metadata: [
                "id": "\(configuration.id)",
                "error": "\(underlying)",
            ])

        let message = "the helper for network \(configuration.id) exited before it was ready, check `container system logs`"
        return ContainerizationError(.internalError, message: message)
    }

    /// Undo whatever a failed `create` left behind. The helper starts on its own after the service is
    /// registered, so the failure can come after the launchd job exists, for example when the helper
    /// exits because it cannot create the network.
    private func cleanUpFailedCreate(configuration: NetworkConfiguration) async {
        removeServiceState(key: configuration.id)

        do {
            try await deregisterService(configuration: configuration)
        } catch {
            log.error(
                "failed to deregister network service after failed creation",
                metadata: [
                    "id": "\(configuration.id)",
                    "error": "\(error.localizedDescription)",
                ])
        }

        // Registering the service created the network's directory. `create` checked that there was no record on disk
        // before it registered anything, and nothing else writes the network's directory while it holds the lock, so
        // anything in it, including a record that was only partly written, belongs to the attempt that failed.
        guard let path = try? store.entityPath(configuration.id) else {
            return
        }
        try? FileManager.default.removeItem(atPath: path.string)
    }

    /// Delete a network.
    public func delete(id: String) async throws {
        log.debug(
            "NetworksService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "NetworksService: enter",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        // check actor busy state
        guard !busyNetworks.contains(id) else {
            throw ContainerizationError(.exists, message: "network \(id) has a pending operation")
        }

        // make actor state busy for this network
        busyNetworks.insert(id)
        defer { busyNetworks.remove(id) }

        log.info(
            "deleting network",
            metadata: [
                "id": "\(id)"
            ]
        )

        try await stateLock.withLock { _ in
            guard let serviceState = await self.serviceStates[id] else {
                throw ContainerizationError(.notFound, message: "no network for id \(id)")
            }

            // basic sanity checks on network itself
            if serviceState.configuration.labels.isBuiltin {
                throw ContainerizationError(.invalidArgument, message: "cannot delete builtin network: \(id)")
            }

            // prevent container operations while we atomically check and delete
            try await self.containersService.withContainerList(logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { containers in
                // find all containers that refer to the network
                var referringContainers = Set<String>()
                for container in containers {
                    for attachmentConfiguration in container.configuration.networks {
                        if attachmentConfiguration.network == id {
                            referringContainers.insert(container.configuration.id)
                            break
                        }
                    }
                }

                // bail if any referring containers
                guard referringContainers.isEmpty else {
                    throw ContainerizationError(
                        .invalidState,
                        message: "cannot delete subnet \(id) with referring containers: \(referringContainers.joined(separator: ", "))"
                    )
                }

                // start network deletion, this is the last place we'll want to throw
                do {
                    try await self.deregisterService(configuration: serviceState.configuration)
                } catch {
                    self.log.error(
                        "failed to deregister network service",
                        metadata: [
                            "id": "\(id)",
                            "error": "\(error.localizedDescription)",
                        ])
                }

                // deletion is underway, do not throw anything now
                if serviceState.configuration.plugin == Self.preferredAddressPlugin {
                    try? FileManager.default.removeItem(atPath: PluginStateRoot(plugin: Self.preferredAddressPlugin).path.appending(id).string)
                }
                do {
                    try await self.store.delete(id)
                } catch {
                    self.log.error(
                        "failed to delete network from configuration store",
                        metadata: [
                            "id": "\(id)",
                            "error": "\(error.localizedDescription)",
                        ])
                }
            }

            // having deleted successfully, remove the runtime state
            await self.removeServiceState(key: id)
        }
    }

    /// Perform a hostname lookup on all networks.
    ///
    /// The name can be the hostname of an attachment, an alias of it, or a name below a subtree alias.
    /// A hostname or an exact alias is returned as soon as a network reports it. Otherwise every network
    /// is asked, and the subtree alias with the longest base wins.
    ///
    /// The network helpers are called without holding `stateLock`. Network create and delete hold it
    /// for as long as a helper takes to start or stop, and a DNS answer must not wait for them. A
    /// network that cannot answer, because its helper is starting or stopping, is skipped.
    ///
    /// - Parameter hostname: A canonical DNS hostname with a trailing dot (e.g. `"example.com."`).
    public func lookup(hostname: String) async throws -> Attachment? {
        let sources = self.serviceStates.map { id, entry in
            let client = entry.client
            return (name: id, lookup: { @Sendable in try await client.lookup(name: hostname) })
        }
        let log = self.log
        let match = await NetworkMatchSelector.select(from: sources) { network, error in
            log.warning(
                "network lookup failed",
                metadata: [
                    "network": "\(network)",
                    "name": "\(hostname)",
                    "error": "\(error)",
                ])
        }
        return match?.attachment
    }

    /// Have a network forget the preferred addresses of MAC addresses that no container uses.
    public func retain(network id: String) async {
        guard let state = serviceStates[id], state.configuration.plugin == Self.preferredAddressPlugin else {
            return
        }
        do {
            let macAddresses = try await containersService.list().flatMap { $0.configuration.networks }
                .filter { $0.network == id }
                .compactMap { $0.options.macAddress }
            try await state.client.retain(macAddresses: macAddresses)
        } catch {
            log.warning("failed to retain network addresses", metadata: ["id": "\(id)", "error": "\(error)"])
        }
    }

    /// Have a network forget the preferred addresses of a deleted container's MAC addresses.
    public func forget(network id: String, macAddresses: [MACAddress]) async {
        guard let state = serviceStates[id], state.configuration.plugin == Self.preferredAddressPlugin, !macAddresses.isEmpty else {
            return
        }
        do {
            try await state.client.forget(macAddresses: macAddresses)
        } catch {
            log.warning("failed to forget network addresses", metadata: ["id": "\(id)", "error": "\(error)"])
        }
    }

    // Only the built-in helper keeps preferred addresses and has the retain and forget routes; third-party helpers would reject it.
    private static let preferredAddressPlugin = "container-network-vmnet"

    public func plugin(for id: String) throws -> String {
        guard let serviceState = serviceStates[id] else {
            throw ContainerizationError(.notFound, message: "no network for id \(id)")
        }
        return serviceState.configuration.plugin
    }

    private static func getClient(configuration: NetworkConfiguration) throws -> ContainerNetworkClient.NetworkClient {
        NetworkClient(id: configuration.id, plugin: configuration.plugin)
    }

    private func registerService(configuration: NetworkConfiguration) async throws {
        guard configuration.mode == .nat || configuration.mode == .hostOnly else {
            throw ContainerizationError(.invalidArgument, message: "unsupported network mode \(configuration.mode.rawValue)")
        }

        guard let networkPlugin = self.networkPlugins.first(where: { $0.name == configuration.plugin }) else {
            throw ContainerizationError(
                .notFound,
                message: "unable to locate network plugin \(configuration.plugin)"
            )
        }

        guard let serviceIdentifier = networkPlugin.getMachService(instanceId: configuration.id, type: .network) else {
            throw ContainerizationError(.invalidArgument, message: "unsupported network mode \(configuration.mode.rawValue)")
        }
        var args = [
            "start",
            "--id",
            configuration.id,
            "--service-identifier",
            serviceIdentifier,
            "--mode",
            configuration.mode.rawValue,
        ]
        if debugHelpers {
            args.append("--debug")
        }

        if let ipv4Subnet = configuration.ipv4Subnet {
            var existingCidrs: [CIDRv4] = []
            for serviceState in serviceStates.values {
                existingCidrs.append(serviceState.status.ipv4Subnet)
            }
            let overlap = existingCidrs.first {
                $0.contains(ipv4Subnet.lower)
                    || $0.contains(ipv4Subnet.upper)
                    || ipv4Subnet.contains($0.lower)
                    || ipv4Subnet.contains($0.upper)
            }
            if let overlap {
                throw ContainerizationError(.exists, message: "IPv4 subnet \(ipv4Subnet) overlaps an existing network with subnet \(overlap)")
            }

            args += ["--subnet", ipv4Subnet.description]
        }

        if let ipv6Subnet = configuration.ipv6Subnet {
            var existingCidrs: [CIDRv6] = []
            for serviceState in serviceStates.values {
                if let otherIPv6Subnet = serviceState.status.ipv6Subnet {
                    existingCidrs.append(otherIPv6Subnet)
                }
            }
            let overlap = existingCidrs.first {
                $0.contains(ipv6Subnet.lower)
                    || $0.contains(ipv6Subnet.upper)
                    || ipv6Subnet.contains($0.lower)
                    || ipv6Subnet.contains($0.upper)
            }
            if let overlap {
                throw ContainerizationError(.exists, message: "IPv6 subnet \(ipv6Subnet) overlaps an existing network with subnet \(overlap)")
            }

            args += ["--subnet-v6", ipv6Subnet.description]
        }

        if let variant = configuration.options["variant"] {
            args += ["--variant", variant]
        }

        let entityPath = try store.entityPath(configuration.id)
        try pluginLoader.registerWithLaunchd(
            plugin: networkPlugin,
            pluginStateRoot: URL(filePath: entityPath.string),
            args: args,
            instanceId: configuration.id
        )
    }

    private func deregisterService(configuration: NetworkConfiguration) async throws {
        guard let networkPlugin = self.networkPlugins.first(where: { $0.name == configuration.plugin }) else {
            throw ContainerizationError(
                .notFound,
                message: "unable to locate network plugin \(configuration.plugin)"
            )
        }
        try self.pluginLoader.deregisterWithLaunchd(plugin: networkPlugin, instanceId: configuration.id)
    }
}

extension NetworksService {
    private func removeServiceState(key: String) {
        self.serviceStates.removeValue(forKey: key)
    }

    private func setServiceState(key: String, value: NetworkEntry) {
        self.serviceStates[key] = value
    }
}
