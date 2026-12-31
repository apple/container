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
import ContainerResource
import ContainerizationError
import Darwin
import Foundation
import Logging
import SystemPackage
import Yams

extension ClusterHelper {
    // MARK: - Kubeconfig

    private static var kubeconfigDir: FilePath {
        FilePath(FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false))
            .appending(".kube")
    }

    // The kubeconfig holds sensitive information, so the directory and file should be owner-only.
    private static let kubeconfigDirMode = 0o700
    private static let kubeconfigFileMode: mode_t = 0o600

    /// Creates `dir` owner-only when absent, and leaves an existing directory untouched. Symlinks
    /// are followed.
    private static func ensureKubeconfigDirectory(_ dir: FilePath) throws {
        guard !FileManager.default.fileExists(atPath: dir.string) else { return }
        try FileManager.default.createDirectory(
            atPath: dir.string, withIntermediateDirectories: true,
            attributes: [.posixPermissions: kubeconfigDirMode])
    }

    /// Atomically writes `contents` to `path` with owner-only (0600) permissions.
    private static func writeKubeconfig(_ contents: String, to path: FilePath) throws {
        let dir = path.removingLastComponent()
        try ensureKubeconfigDirectory(dir)

        let tempPath = dir.appending(".config.\(UUID().uuidString).tmp")
        let fd: FileDescriptor
        do {
            fd = try FileDescriptor.open(
                tempPath, .writeOnly,
                options: [.create, .exclusiveCreate, .closeOnExec],
                permissions: FilePermissions(rawValue: kubeconfigFileMode))
        } catch {
            throw ContainerizationError(
                .internalError, message: "could not create temporary kubeconfig at \(tempPath): \(error)")
        }
        do {
            try fd.closeAfter {
                _ = try fd.writeAll(contents.utf8)
                try flushToStableStorage(fd)
            }
        } catch {
            try? FileManager.default.removeItem(atPath: tempPath.string)
            throw ContainerizationError(.internalError, message: "could not write kubeconfig: \(error)")
        }
        guard rename(tempPath.string, path.string) == 0 else {
            let err = Errno(rawValue: errno)
            try? FileManager.default.removeItem(atPath: tempPath.string)
            throw ContainerizationError(
                .internalError, message: "could not move kubeconfig into place at \(path): \(err)")
        }
    }

    /// Flushes `fd`'s data to stable storage.
    ///
    /// fsync(2) only pushes data from the OS cache to the drive, where it can still sit in the drive's volatile write
    /// cache and be lost on power failure. Therefore, prefer F_FULLFSYNC and fall back to fsync(2) only where
    /// F_FULLFSYNC is unsupported (e.g. network/virtiofs mounts).
    private static func flushToStableStorage(_ fd: FileDescriptor) throws {
        if fcntl(fd.rawValue, F_FULLFSYNC) == 0 { return }
        let code = errno
        guard code == ENOTSUP || code == ENOTTY || code == EINVAL || code == ENODEV else {
            throw Errno(rawValue: code)
        }
        guard fsync(fd.rawValue) == 0 else { throw Errno(rawValue: errno) }
    }

    static func fetchConfig(containerId: String, client: ContainerClient, log: Logger) async throws -> KubeConfig {
        log.info("Fetching kubeconfig", metadata: ["cluster": "\(containerId)"])

        let container = try await client.get(id: containerId)
        guard container.configuration.labels[ResourceLabelKeys.plugin] == pluginName else {
            log.error("container is not a cluster, refusing config fetch", metadata: ["name": "\(containerId)"])
            throw ContainerizationError(.invalidArgument, message: "\(containerId) is not a cluster")
        }

        let (exitCode, yaml) = try await execCapture(
            containerId: containerId, executable: "/bin/cat",
            arguments: [kubeconfigPath], client: client)
        guard exitCode == 0 else {
            throw ContainerizationError(.internalError, message: "failed to read kubeconfig from \(containerId): exit \(exitCode)")
        }
        do {
            return try YAMLDecoder().decode(KubeConfig.self, from: yaml)
        } catch {
            throw ContainerizationError(.internalError, message: "failed to decode kubeconfig from \(containerId): \(error)")
        }
    }

    /// Rewrites the kubeconfig fetched from a cluster container into a host-safe entry.
    ///
    /// The source document comes from `/etc/kubernetes/admin.conf` inside a container,
    /// which is untrusted. We rebuild the entry from explicitly allowed fields.
    ///
    /// Fields that provide code-execution primitives fail the whole operation, since a
    /// node image or compromised workload that supplies one needs the user's attention.
    /// Fields that are just not needed are dropped quietly.
    static func transformConfig(_ config: KubeConfig, containerId: String, fqdn: String?, client: ContainerClient) async throws -> KubeConfig {
        guard config.clusters.count == 1, config.users.count == 1, config.contexts.count == 1 else {
            throw ContainerizationError(
                .invalidArgument,
                message:
                    "admin.conf for cluster \(containerId) does not match the expected kubeadm shape (expected exactly one cluster, user, and context); refusing to merge into kubeconfig"
            )
        }

        let serverAddress: String
        if let fqdn {
            serverAddress = "https://\(fqdn):6443"
        } else {
            let snapshot = try await client.get(id: containerId)
            guard
                let hostPort = snapshot.configuration.publishedPorts
                    .first(where: { $0.containerPort == clusterContainerPort })?.hostPort
            else {
                throw ContainerizationError(.internalError, message: "no published port for cluster \(containerId)")
            }
            serverAddress = "https://127.0.0.1:\(hostPort)"
        }

        let rawCluster = config.clusters[0].cluster
        let sanitizedCluster = Cluster(
            server: serverAddress,
            certificateAuthorityData: rawCluster.certificateAuthorityData
        )

        let rawUser = config.users[0].authInfo
        guard rawUser.exec == nil else {
            throw ContainerizationError(
                .invalidArgument,
                message: "admin.conf for cluster \(containerId) contains an unsupported exec credential entry; refusing to merge into kubeconfig")
        }
        guard rawUser.authProvider == nil else {
            throw ContainerizationError(
                .invalidArgument,
                message: "admin.conf for cluster \(containerId) contains an unsupported auth-provider credential entry; refusing to merge into kubeconfig")
        }
        let sanitizedUser = AuthInfo(
            clientCertificateData: rawUser.clientCertificateData,
            clientKeyData: rawUser.clientKeyData,
            token: rawUser.token
        )

        let sanitizedContext = Context(
            cluster: containerId,
            user: containerId,
            namespace: config.contexts[0].context.namespace
        )

        // Rename all entries to containerId. kubeadm uses fixed names ("kubernetes",
        // "kubernetes-admin@kubernetes", etc.) rather than "default", so we rename
        // unconditionally.
        var result = KubeConfig()
        result.clusters = [NamedCluster(name: containerId, cluster: sanitizedCluster)]
        result.users = [NamedAuthInfo(name: containerId, authInfo: sanitizedUser)]
        result.contexts = [NamedContext(name: containerId, context: sanitizedContext)]
        result.currentContext = containerId
        return result
    }

    static func resolveKubeconfigMergePath() -> FilePath {
        let defaultPath = kubeconfigDir.appending("config")
        guard let raw = Darwin.getenv("KUBECONFIG") else { return defaultPath }
        let env = String(cString: raw)
        guard !env.isEmpty else { return defaultPath }
        let paths = env.split(separator: ":").map(String.init).filter { !$0.isEmpty }
        guard !paths.isEmpty else { return defaultPath }
        if paths.count == 1 { return FilePath(paths[0]) }
        for p in paths where FileManager.default.fileExists(atPath: p) {
            return FilePath(p)
        }
        return FilePath(paths[paths.count - 1])
    }

    /// Loads the kubeconfig at `path`, treating a missing or blank file as an
    /// empty configuration instead of failing with a confusing decoding error
    /// (e.g. `KUBECONFIG=$(mktemp)`).
    static func loadKubeConfig(at path: FilePath) throws -> KubeConfig {
        guard FileManager.default.fileExists(atPath: path.string) else { return .empty }
        let yaml = try String(contentsOfFile: path.string, encoding: .utf8)
        if yaml.allSatisfy(\.isWhitespace) { return .empty }
        return try YAMLDecoder().decode(KubeConfig.self, from: yaml)
    }

    /// Encodes `config` and quotes the strings that kubectl would read as a boolean, a number or null.
    ///
    /// `YAMLEncoder` never quotes a mapping key, and it leaves values such as `n` and `-.5` plain.
    private static func encodeKubeConfig(_ config: KubeConfig) throws -> String {
        let yaml = try YAMLEncoder().encode(config)
        guard let root = try Yams.compose(yaml: yaml) else { return yaml }
        return try Yams.serialize(node: quoteAmbiguousStrings(in: root))
    }

    private static func quoteAmbiguousStrings(in node: Node, isKey: Bool = false) -> Node {
        switch node {
        case .mapping(let mapping):
            let pairs = mapping.map { (quoteAmbiguousStrings(in: $0.key, isKey: true), quoteAmbiguousStrings(in: $0.value)) }
            return Node(pairs, mapping.tag, mapping.style)
        case .sequence(let sequence):
            return Node(sequence.map { quoteAmbiguousStrings(in: $0) }, sequence.tag, sequence.style)
        case .scalar(let scalar) where scalar.style == .plain && (isKey || node.tag == Tag(.str)):
            // The pattern covers the strings that Yams leaves plain and kubectl reads as a boolean or a number.
            guard node.tag != Tag(.str) || scalar.string.wholeMatch(of: /[yYnN]|[-+]?[._]*[0-9].*/) != nil else { return node }
            return Node(scalar.string, Tag(.str), .singleQuoted)
        default:
            return node
        }
    }

    static func mergeConfig(_ config: KubeConfig, containerId: String, targetPath: FilePath? = nil, setCurrentContext: Bool = false, log: Logger) throws {
        let path = targetPath ?? resolveKubeconfigMergePath()
        log.info("Writing kubeconfig", metadata: ["cluster": "\(containerId)", "path": "\(path)"])

        var existing: KubeConfig
        do {
            existing = try loadKubeConfig(at: path)
        } catch {
            throw ContainerizationError(
                .internalError,
                message: "kubeconfig at \(path) could not be parsed: \(error)"
            )
        }

        existing.clusters.removeAll { $0.name == containerId }
        existing.contexts.removeAll { $0.name == containerId }
        existing.users.removeAll { $0.name == containerId }

        existing.clusters.append(contentsOf: config.clusters)
        existing.contexts.append(contentsOf: config.contexts)
        existing.users.append(contentsOf: config.users)
        if setCurrentContext {
            existing.currentContext = containerId
        }

        let output = try encodeKubeConfig(existing)
        try writeKubeconfig(output, to: path)
    }

    static func removeConfig(containerId: String, log: Logger) throws {
        let path = resolveKubeconfigMergePath()
        log.info("Removing kubeconfig", metadata: ["cluster": "\(containerId)", "path": "\(path)"])

        guard FileManager.default.fileExists(atPath: path.string) else { return }

        let existing: KubeConfig
        do {
            existing = try loadKubeConfig(at: path)
        } catch {
            log.warning("kubeconfig exists but could not be parsed, skipping removal", metadata: ["path": "\(path)", "error": "\(error)"])
            return
        }

        // Nothing to remove from an empty or blank file; leave it untouched
        // instead of rewriting it as an unpopulated skeleton.
        if existing.clusters.isEmpty, existing.contexts.isEmpty, existing.users.isEmpty {
            return
        }

        var updated = existing

        updated.clusters.removeAll { $0.name == containerId }
        updated.contexts.removeAll { $0.name == containerId }
        updated.users.removeAll { $0.name == containerId }

        if updated.currentContext == containerId {
            updated.currentContext = nil
        }

        let output = try encodeKubeConfig(updated)
        try writeKubeconfig(output, to: path)
    }
}
