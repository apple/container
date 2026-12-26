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
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import TerminalProgress

extension Builder {
    public static let builderResourceDir = "builder"

    /// The arguments for `container-builder-shim`.
    ///
    /// Debug turns on debug logging for the shim and BuildKit, and debug and profiling endpoints
    /// (pprof on port 10000, BuildKit's debug address on port 10001) that are reachable at the
    /// builder's address without authentication.
    static func shimArguments(debug: Bool, useRosetta: Bool) -> [String] {
        [
            debug ? "--debug" : nil,
            "--vsock",
            useRosetta ? nil : "--enable-qemu",
        ].compactMap { $0 }
    }

    /// Whether a builder was started with debug, judging by the shim arguments it was started with.
    static func debugEnabled(inShimArguments arguments: [String]) -> Bool {
        arguments.contains("--debug")
    }

    /// Starts the builder, or reuses a builder that is already running with the same configuration.
    ///
    /// - Parameter debug: Run the builder with debug logging and debug endpoints. It is also on when
    ///   `[build] debug` is set. Like the other settings, a different value recreates a builder that
    ///   already exists, which stops any build in progress on it.
    public static func start(
        cpus: Int64?,
        memory: String?,
        log: Logger,
        ssh: Bool = false,
        debug: Bool = false,
        dnsNameservers: [String] = [],
        dnsDomain: String? = nil,
        dnsSearchDomains: [String] = [],
        dnsOptions: [String] = [],
        networks: [String] = [],
        progressUpdate: @escaping ProgressUpdateHandler,
        containerSystemConfig: ContainerSystemConfig,
    ) async throws {
        let debug = debug || containerSystemConfig.build.debug
        let dns = Utility.dnsConfiguration(
            from: .init(
                domain: dnsDomain,
                nameservers: dnsNameservers,
                options: dnsOptions,
                searchDomains: dnsSearchDomains
            ),
            defaults: containerSystemConfig.container.dns
        )

        await progressUpdate([
            .setDescription("Fetching BuildKit image"),
            .setItemsName("blobs"),
        ])
        let taskManager = ProgressTaskCoordinator()
        let fetchTask = await taskManager.startTask()

        let builderImage: String = containerSystemConfig.build.image
        let systemHealth = try await ClientHealthCheck.ping(timeout: .seconds(10))
        let exportsMount: String = systemHealth.appRoot
            .appendingPathComponent(Builder.builderResourceDir)
            .absolutePath()

        if !FileManager.default.fileExists(atPath: exportsMount) {
            try FileManager.default.createDirectory(
                atPath: exportsMount,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }

        let builderPlatform = ContainerizationOCI.Platform(arch: "arm64", os: "linux", variant: "v8")

        var targetEnvVars: [String] = []
        if let buildkitColors = ProcessInfo.processInfo.environment["BUILDKIT_COLORS"] {
            targetEnvVars.append("BUILDKIT_COLORS=\(buildkitColors)")
        }
        if ProcessInfo.processInfo.environment["NO_COLOR"] != nil {
            targetEnvVars.append("NO_COLOR=true")
        }
        targetEnvVars.sort()

        let defaultBuildCPUs: Int = containerSystemConfig.build.cpus
        let defaultBuildMemory = containerSystemConfig.build.memory
        let resources = try Parser.resources(
            cpus: cpus,
            memory: memory,
            defaultCPUs: defaultBuildCPUs,
            defaultMemory: defaultBuildMemory,
        )

        let client = ContainerClient()
        let existingContainer = try? await client.get(id: Builder.builderContainerId)

        let networkClient = NetworkClient()
        let desiredNetworks: [AttachmentConfiguration]
        if networks.isEmpty, let existingContainer {
            desiredNetworks = existingContainer.configuration.networks
        } else {
            let builtinNetworkId: String? =
                networks == [NetworkClient.noNetworkName]
                ? nil
                : try await networkClient.builtin?.id
            desiredNetworks = try Self.resolveDesiredNetworks(
                requested: networks,
                existing: existingContainer?.configuration.networks,
                builtinNetworkId: builtinNetworkId,
                dnsDomain: containerSystemConfig.dns.domain
            )
            for attachmentConfiguration in desiredNetworks {
                _ = try await networkClient.get(id: attachmentConfiguration.network)
            }
        }

        if let existingContainer {
            let existingImage = existingContainer.configuration.image.reference
            let existingResources = existingContainer.configuration.resources
            let existingEnv = existingContainer.configuration.initProcess.environment
            let existingDNS = existingContainer.configuration.dns
            let existingNetworks = existingContainer.configuration.networks

            let existingManagedEnv = existingEnv.filter { envVar in
                envVar.hasPrefix("BUILDKIT_COLORS=") || envVar.hasPrefix("NO_COLOR=")
            }.sorted()

            let envChanged = existingManagedEnv != targetEnvVars

            // Check if we need to recreate the builder due to different image
            let imageChanged = existingImage != builderImage
            let cpuChanged = existingResources.cpus != resources.cpus
            let memChanged = existingResources.memoryInBytes != resources.memoryInBytes
            let sshForwarded = existingContainer.configuration.ssh
            let sshWanted = ssh && ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] != nil
            let sshChanged = sshForwarded != sshWanted
            let dnsChanged = Self.dnsConfigurationChanged(existing: existingDNS, desired: dns)
            let debugChanged =
                Self.debugEnabled(inShimArguments: existingContainer.configuration.initProcess.arguments) != debug
            let networksChanged = Self.networksChanged(existing: existingNetworks, desired: desiredNetworks)

            switch existingContainer.status {
            case .running:
                guard imageChanged || cpuChanged || memChanged || envChanged || dnsChanged || sshChanged || debugChanged || networksChanged else {
                    // If image, mem, cpu, env, DNS, SSH and debug are the same, continue using the existing builder
                    return
                }
                // If they changed, stop and delete the existing builder
                try await client.stop(id: existingContainer.id)
                try await client.delete(id: existingContainer.id)
            case .stopped:
                // If the builder is stopped and matches our requirements, start it
                // Otherwise, delete it and create a new one
                if imageChanged || cpuChanged || memChanged || envChanged || dnsChanged || sshChanged || debugChanged || networksChanged {
                    try? await client.delete(id: existingContainer.id)
                } else {
                    do {
                        try await startBuildKit(client: client, id: existingContainer.id, progressUpdate, nil)
                        return
                    } catch {
                        log.warning(
                            "failed to restart existing stopped BuildKit container, recreating it",
                            metadata: [
                                "id": "\(existingContainer.id)",
                                "error": "\(error)",
                            ])
                    }
                    try? await client.delete(id: existingContainer.id)
                }
            case .stopping:
                throw ContainerizationError(
                    .invalidState,
                    message: "builder is stopping, please wait until it is fully stopped before proceeding"
                )
            case .unknown:
                break
            }
        }

        let useRosetta = containerSystemConfig.build.rosetta
        let shimArguments = Self.shimArguments(debug: debug, useRosetta: useRosetta)
        if debug {
            log.warning("builder debug is on: its pprof (port 10000) and BuildKit debug (port 10001) endpoints are reachable at the builder's address without authentication")
        }

        guard ManagedContainer.nameValid(Builder.builderContainerId) else {
            throw ContainerizationError(.invalidArgument, message: "container ID \(Builder.builderContainerId) is not a valid container ID")
        }

        let image = try await ClientImage.fetch(
            reference: builderImage,
            platform: builderPlatform,
            containerSystemConfig: containerSystemConfig,
            progressUpdate: ProgressTaskCoordinator.handler(for: fetchTask, from: progressUpdate)
        )
        // Unpack fetched image before use
        await progressUpdate([
            .setDescription("Unpacking BuildKit image"),
            .setItemsName("entries"),
        ])

        let unpackTask = await taskManager.startTask()
        _ = try await image.getCreateSnapshot(
            platform: builderPlatform,
            progressUpdate: ProgressTaskCoordinator.handler(for: unpackTask, from: progressUpdate)
        )

        let imageDesc = ImageDescription(
            reference: builderImage,
            descriptor: image.descriptor
        )

        let imageConfig = try await image.config(for: builderPlatform).config
        var environment = imageConfig?.env ?? []
        environment.append(contentsOf: targetEnvVars)

        let processConfig = ProcessConfiguration(
            executable: "/usr/local/bin/container-builder-shim",
            arguments: shimArguments,
            environment: environment,
            workingDirectory: "/",
            terminal: false,
            user: .id(uid: 0, gid: 0)
        )

        var config = ContainerConfiguration(id: Builder.builderContainerId, image: imageDesc, process: processConfig)
        config.resources = resources
        config.ssh = ssh && ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] != nil
        config.labels = [
            ResourceLabelKeys.plugin: "builder",
            ResourceLabelKeys.role: ResourceRoleValues.builder,
        ]
        config.capAdd = ["ALL"]
        config.mounts = [
            .init(
                type: .tmpfs,
                source: "",
                destination: "/run",
                options: []
            ),
            .init(
                type: .virtiofs,
                source: exportsMount,
                destination: "/var/lib/container-builder-shim/exports",
                options: []
            ),
        ]
        // Enable Rosetta only if the user didn't ask to disable it
        config.rosetta = useRosetta

        config.networks = desiredNetworks
        config.dns = ContainerConfiguration.DNSConfiguration(
            nameservers: dns.nameservers,
            domain: dns.domain,
            searchDomains: dns.searchDomains,
            options: dns.options
        )

        let kernel = try await {
            await progressUpdate([
                .setDescription("Fetching kernel"),
                .setItemsName("binary"),
            ])

            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            return kernel
        }()

        await progressUpdate([
            .setDescription("Starting BuildKit container")
        ])

        do {
            try await client.create(
                configuration: config,
                options: .default,
                kernel: kernel
            )
        } catch let error as ContainerizationError where error.code == .exists {
            // A concurrent `container build` invocation already created the builder
            // while we were fetching the image/kernel above. `bootstrap` below is
            // idempotent, so just proceed against the container the winner created.
        }

        try await startBuildKit(client: client, id: Builder.builderContainerId, progressUpdate, taskManager)
        log.debug("starting BuildKit and BuildKit-shim")
    }

    static func dnsConfigurationChanged(
        existing: ContainerConfiguration.DNSConfiguration?,
        desired: ContainerConfiguration.DNSConfiguration
    ) -> Bool {
        let existing = existing ?? .init()
        return existing.nameservers != desired.nameservers
            || existing.domain != desired.domain
            || existing.searchDomains != desired.searchDomains
            || existing.options != desired.options
    }

    static func resolveDesiredNetworks(
        requested: [String],
        existing: [AttachmentConfiguration]?,
        builtinNetworkId: String?,
        dnsDomain: String?
    ) throws -> [AttachmentConfiguration] {
        if requested.isEmpty, let existing {
            return existing
        }
        return try Utility.attachmentConfigurations(
            containerId: Builder.builderContainerId,
            builtinNetworkId: builtinNetworkId,
            networks: requested,
            dnsDomain: dnsDomain
        )
    }

    static func networksChanged(
        existing: [AttachmentConfiguration],
        desired: [AttachmentConfiguration]
    ) -> Bool {
        existing != desired
    }
}

// MARK: - BuildKit Start Helper

/// Starts the BuildKit process within the container
/// This function handles bootstrapping the container and starting the BuildKit process
private func startBuildKit(
    client: ContainerClient,
    id: String,
    _ progress: @escaping ProgressUpdateHandler,
    _ taskManager: ProgressTaskCoordinator? = nil
) async throws {
    do {
        let io = try ProcessIO.create(
            tty: false,
            interactive: false,
            detach: true
        )
        defer { try? io.close() }

        var dynamicEnv: [String: String] = [:]
        if let sshAuthSock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
            dynamicEnv["SSH_AUTH_SOCK"] = sshAuthSock
        }

        let process = try await client.bootstrap(id: id, stdio: io.stdio, dynamicEnv: dynamicEnv)
        try await process.start()
        await taskManager?.finish()
        try io.closeAfterStart()
    } catch {
        try? await client.stop(id: id)
        try? await client.delete(id: id)
        if error is ContainerizationError {
            throw error
        }
        throw ContainerizationError(.internalError, message: "failed to start BuildKit: \(error)")
    }
}
