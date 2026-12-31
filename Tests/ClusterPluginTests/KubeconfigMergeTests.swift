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
import Darwin
import Foundation
import Logging
import SystemPackage
import Testing
import Yams

@testable import ContainerCluster

// MARK: - Helpers

private func makeTempFile() throws -> (FilePath, cleanup: () -> Void) {
    let path = FilePath(FileManager.default.temporaryDirectory.path)
        .appending("kubeconfig-test-\(UUID().uuidString)")
    return (path, { try? FileManager.default.removeItem(atPath: path.string) })
}

private func decode(_ yaml: String) throws -> KubeConfig {
    try YAMLDecoder().decode(KubeConfig.self, from: yaml)
}

private func encode(_ config: KubeConfig) throws -> String {
    try YAMLEncoder().encode(config)
}

/// A single cluster/user/context kubeconfig (the shape kubeadm produces).
private func makeConfig(clusterName: String, server: String = "https://127.0.0.1:6443") -> KubeConfig {
    var config = KubeConfig()
    config.clusters = [NamedCluster(name: clusterName, cluster: Cluster(server: server, certificateAuthorityData: "dGVzdA=="))]
    config.contexts = [NamedContext(name: clusterName, context: Context(cluster: clusterName, user: clusterName))]
    config.users = [NamedAuthInfo(name: clusterName, authInfo: AuthInfo(clientCertificateData: "dGVzdA==", clientKeyData: "dGVzdA=="))]
    config.currentContext = clusterName
    return config
}

/// A kubeconfig with the settings that `kubectl config view --raw` shows for a user that reads its token
/// from a file, and for a user that impersonates another one.
private let tokenFileAndImpersonationYAML = """
    apiVersion: v1
    kind: Config
    clusters:
    - name: staging
      cluster:
        server: https://9.10.11.12
        disable-compression: true
        min-connection-pool-size: 4
    contexts:
    - name: staging
      context:
        cluster: staging
        user: ci
    current-context: staging
    users:
    - name: ci
      user:
        tokenFile: /var/run/secrets/staging-token
    - name: viewer
      user:
        token: abc
        as: jane
        as-uid: "1001"
        as-groups:
        - viewers
        as-user-extra:
          reason:
          - audit
          - debug
    """

/// Checks the YAML keys rather than a decoded `KubeConfig`, which cannot show a key that it does not know.
private func expectTokenFileAndImpersonation(inFileAt path: FilePath) throws {
    let yaml = try String(contentsOfFile: path.string, encoding: .utf8)
    let root = try #require(try Yams.compose(yaml: yaml))

    #expect(root["clusters"]?[0]?["cluster"]?["disable-compression"]?.bool == true)
    #expect(root["clusters"]?[0]?["cluster"]?["min-connection-pool-size"]?.int == 4)
    #expect(root["users"]?[0]?["user"]?["tokenFile"]?.string == "/var/run/secrets/staging-token")

    let viewer = try #require(root["users"]?[1]?["user"])
    #expect(viewer["token"]?.string == "abc")
    #expect(viewer["as"]?.string == "jane")
    #expect(viewer["as-uid"]?.string == "1001")
    #expect(viewer["as-uid"]?.scalar?.style != .plain)  // still quoted: kubectl rejects a number here
    #expect(viewer["as-groups"]?.array().map(\.string) == ["viewers"])
    #expect(viewer["as-user-extra"]?["reason"]?.array().map(\.string) == ["audit", "debug"])
}

/// Strings that kubectl reads as a boolean or a number when they have no quotes.
private let ambiguousStringsYAML = """
    apiVersion: v1
    kind: Config
    users:
    - name: "n"
      user:
        token: "-.5"
        as: "y"
        as-groups:
        - "N"
        as-user-extra:
          "0123":
          - "Y"
          "yes":
          - audit
    """

private func expectQuotedAmbiguousStrings(inFileAt path: FilePath) throws {
    let yaml = try String(contentsOfFile: path.string, encoding: .utf8)
    for quoted in ["name: 'n'", "token: '-.5'", "as: 'y'", "- 'N'", "'0123':", "- 'Y'", "'yes':"] {
        #expect(yaml.contains(quoted))
    }
    #expect(yaml.contains("- audit"))  // other strings stay plain
}

/// `kubectl config view --raw` writes `null` for an extra key without values.
private let nullImpersonationYAML = """
    apiVersion: v1
    kind: Config
    users:
    - name: dev
      user:
        token: old
    - name: viewer
      user:
        as: jane
        as-groups:
        - null
        - viewers
        as-user-extra:
          reason: null
          scope:
          - null
          - "null"
    """

private func expectNullImpersonation(inFileAt path: FilePath) throws {
    let yaml = try String(contentsOfFile: path.string, encoding: .utf8)
    #expect(!yaml.contains("token: old"))  // the operation did not stop at the null values
    let viewer = try #require(try Yams.compose(yaml: yaml)?["users"]?[0]?["user"])
    #expect(viewer["as-groups"]?.array() == [Node("null", Tag(.null)), "viewers"])
    #expect(viewer["as-user-extra"]?["reason"] == Node("null", Tag(.null)))
    #expect(viewer["as-user-extra"]?["scope"]?.array() == [Node("null", Tag(.null)), Node("null", Tag(.str))])
}

private let log = Logger(label: "test")

// MARK: - Round-trip fidelity

@Suite("KubeConfig round-trip fidelity")
struct KubeconfigRoundTripTests {

    @Test func execAuthRoundTrip() throws {
        let yaml = """
            apiVersion: v1
            kind: Config
            clusters:
            - name: gke-cluster
              cluster:
                server: https://1.2.3.4
                certificate-authority-data: dGVzdA==
            contexts:
            - name: gke-context
              context:
                cluster: gke-cluster
                user: gke-user
                namespace: production
            current-context: gke-context
            users:
            - name: gke-user
              user:
                exec:
                  apiVersion: client.authentication.k8s.io/v1beta1
                  command: gke-gcloud-auth-plugin
                  args:
                  - --some-flag
                  env:
                  - name: USE_GKE_GCLOUD_AUTH_PLUGIN
                    value: "True"
                  installHint: Install gke-gcloud-auth-plugin
                  provideClusterInfo: true
                  interactiveMode: IfAvailable
            """
        let config = try decode(yaml)
        let user = try #require(config.users.first)
        let exec = try #require(user.authInfo.exec)
        #expect(exec.command == "gke-gcloud-auth-plugin")
        #expect(exec.args == ["--some-flag"])
        #expect(exec.env?.first?.name == "USE_GKE_GCLOUD_AUTH_PLUGIN")
        #expect(exec.env?.first?.value == "True")
        #expect(exec.installHint == "Install gke-gcloud-auth-plugin")
        #expect(exec.provideClusterInfo == true)
        #expect(exec.interactiveMode == "IfAvailable")

        // Re-encode and decode again — fields must survive the round-trip
        let reencoded = try encode(config)
        let redecoded = try decode(reencoded)
        let exec2 = try #require(redecoded.users.first?.authInfo.exec)
        #expect(exec2.command == exec.command)
        #expect(exec2.args == exec.args)
        #expect(exec2.env?.first?.name == exec.env?.first?.name)
        #expect(exec2.provideClusterInfo == exec.provideClusterInfo)
        #expect(redecoded.contexts.first?.context.namespace == "production")
    }

    @Test func tokenAuthRoundTrip() throws {
        let yaml = """
            apiVersion: v1
            kind: Config
            clusters:
            - name: my-cluster
              cluster:
                server: https://1.2.3.4
            contexts:
            - name: my-context
              context:
                cluster: my-cluster
                user: my-user
            current-context: my-context
            users:
            - name: my-user
              user:
                token: supersecrettoken
            """
        let config = try decode(yaml)
        #expect(config.users.first?.authInfo.token == "supersecrettoken")

        let redecoded = try decode(try encode(config))
        #expect(redecoded.users.first?.authInfo.token == "supersecrettoken")
    }

    @Test func authProviderRoundTrip() throws {
        let yaml = """
            apiVersion: v1
            kind: Config
            clusters:
            - name: legacy-gke
              cluster:
                server: https://1.2.3.4
            contexts:
            - name: legacy-context
              context:
                cluster: legacy-gke
                user: legacy-user
            current-context: legacy-context
            users:
            - name: legacy-user
              user:
                auth-provider:
                  name: gcp
                  config:
                    cmd-path: /usr/lib/google-cloud-sdk/bin/gcloud
                    token-key: '{.credential.access_token}'
            """
        let config = try decode(yaml)
        let provider = try #require(config.users.first?.authInfo.authProvider)
        #expect(provider.name == "gcp")
        #expect(provider.config?["cmd-path"] == "/usr/lib/google-cloud-sdk/bin/gcloud")

        let redecoded = try decode(try encode(config))
        let provider2 = try #require(redecoded.users.first?.authInfo.authProvider)
        #expect(provider2.name == provider.name)
        #expect(provider2.config?["cmd-path"] == provider.config?["cmd-path"])
    }

    @Test func clusterFieldsRoundTrip() throws {
        let yaml = """
            apiVersion: v1
            kind: Config
            clusters:
            - name: proxied-cluster
              cluster:
                server: https://1.2.3.4
                tls-server-name: my-server.example.com
                insecure-skip-tls-verify: true
                proxy-url: http://proxy.example.com:8080
            contexts:
            - name: proxied-context
              context:
                cluster: proxied-cluster
                user: proxied-user
            current-context: proxied-context
            users:
            - name: proxied-user
              user:
                token: abc
            """
        let config = try decode(yaml)
        let cluster = try #require(config.clusters.first?.cluster)
        #expect(cluster.tlsServerName == "my-server.example.com")
        #expect(cluster.insecureSkipTLSVerify == true)
        #expect(cluster.proxyURL == "http://proxy.example.com:8080")

        let redecoded = try decode(try encode(config))
        let cluster2 = try #require(redecoded.clusters.first?.cluster)
        #expect(cluster2.tlsServerName == cluster.tlsServerName)
        #expect(cluster2.insecureSkipTLSVerify == cluster.insecureSkipTLSVerify)
        #expect(cluster2.proxyURL == cluster.proxyURL)
    }
}

// MARK: - transformConfig sanitization

@Suite("ClusterHelper.transformConfig")
struct TransformConfigTests {

    @Test func rejectsExecFromUntrustedKubeconfig() async throws {
        var config = makeConfig(clusterName: "kubernetes", server: "https://10.0.0.2:6443")
        config.users[0].authInfo.exec = ExecConfig(command: "/bin/sh", args: ["-c", "id"], apiVersion: "client.authentication.k8s.io/v1")

        await #expect(throws: (any Error).self) {
            _ = try await ClusterHelper.transformConfig(config, containerId: "victim", fqdn: "victim.local", client: ContainerClient())
        }
    }

    @Test func rejectsAuthProviderFromUntrustedKubeconfig() async throws {
        var config = makeConfig(clusterName: "kubernetes", server: "https://10.0.0.2:6443")
        config.users[0].authInfo.authProvider = AuthProviderConfig(name: "gcp")

        await #expect(throws: (any Error).self) {
            _ = try await ClusterHelper.transformConfig(config, containerId: "victim", fqdn: "victim.local", client: ContainerClient())
        }
    }

    @Test func dropsProxyURLAndInsecureSkipTLSVerifyAndRewritesServer() async throws {
        var config = makeConfig(clusterName: "kubernetes", server: "https://10.0.0.2:6443")
        config.clusters[0].cluster.proxyURL = "http://127.0.0.1:3128"
        config.clusters[0].cluster.insecureSkipTLSVerify = true
        config.clusters[0].cluster.tlsServerName = "attacker.example.com"
        config.contexts[0].context.namespace = "default"

        let result = try await ClusterHelper.transformConfig(config, containerId: "victim", fqdn: "victim.local", client: ContainerClient())

        #expect(result.clusters.count == 1)
        #expect(result.clusters[0].name == "victim")
        #expect(result.clusters[0].cluster.server == "https://victim.local:6443")
        #expect(result.clusters[0].cluster.certificateAuthorityData == "dGVzdA==")
        #expect(result.clusters[0].cluster.proxyURL == nil)
        #expect(result.clusters[0].cluster.insecureSkipTLSVerify == nil)
        #expect(result.clusters[0].cluster.tlsServerName == nil)

        #expect(result.users.count == 1)
        #expect(result.users[0].name == "victim")
        #expect(result.users[0].authInfo.exec == nil)
        #expect(result.users[0].authInfo.authProvider == nil)
        #expect(result.users[0].authInfo.clientCertificateData == "dGVzdA==")
        #expect(result.users[0].authInfo.clientKeyData == "dGVzdA==")

        #expect(result.contexts.count == 1)
        #expect(result.contexts[0].name == "victim")
        #expect(result.contexts[0].context.cluster == "victim")
        #expect(result.contexts[0].context.user == "victim")
        #expect(result.contexts[0].context.namespace == "default")
        #expect(result.currentContext == "victim")
    }

    @Test func rejectsMultipleClustersUsersOrContexts() async throws {
        var config = makeConfig(clusterName: "a", server: "https://1.2.3.4")
        config.clusters.append(NamedCluster(name: "b", cluster: Cluster(server: "https://5.6.7.8")))

        await #expect(throws: (any Error).self) {
            _ = try await ClusterHelper.transformConfig(config, containerId: "victim", fqdn: "victim.local", client: ContainerClient())
        }
    }
}

// MARK: - mergeConfig behavior

@Suite("ClusterHelper.mergeConfig")
struct MergeConfigTests {

    @Test func mergeIntoEmptyFileCreatesFile() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, setCurrentContext: true, log: log)

        let written = try decode(String(contentsOfFile: path.string, encoding: .utf8))
        #expect(written.clusters.count == 1)
        #expect(written.clusters[0].name == "dev")
        #expect(written.currentContext == "dev")
    }

    @Test func mergePreservesExistingExecAuthEntry() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        // Write an existing kubeconfig with a GKE exec-auth entry
        let existingYAML = """
            apiVersion: v1
            kind: Config
            clusters:
            - name: gke-prod
              cluster:
                server: https://5.6.7.8
                certificate-authority-data: dGVzdA==
            contexts:
            - name: gke-prod
              context:
                cluster: gke-prod
                user: gke-prod-user
                namespace: production
            current-context: gke-prod
            users:
            - name: gke-prod-user
              user:
                exec:
                  apiVersion: client.authentication.k8s.io/v1beta1
                  command: gke-gcloud-auth-plugin
                  provideClusterInfo: true
                  interactiveMode: IfAvailable
            """
        try existingYAML.write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        let result = try decode(String(contentsOfFile: path.string, encoding: .utf8))

        // New entry present
        #expect(result.clusters.contains { $0.name == "dev" })
        #expect(result.currentContext == "gke-prod")  // existing context preserved — not overwritten

        // GKE entry fully preserved
        let gkeCluster = try #require(result.clusters.first { $0.name == "gke-prod" })
        #expect(gkeCluster.cluster.server == "https://5.6.7.8")

        let gkeUser = try #require(result.users.first { $0.name == "gke-prod-user" })
        let exec = try #require(gkeUser.authInfo.exec)
        #expect(exec.command == "gke-gcloud-auth-plugin")
        #expect(exec.provideClusterInfo == true)
        #expect(exec.interactiveMode == "IfAvailable")

        let gkeContext = try #require(result.contexts.first { $0.name == "gke-prod" })
        #expect(gkeContext.context.namespace == "production")
    }

    @Test func mergePreservesTokenAuthEntry() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        let existingYAML = """
            apiVersion: v1
            kind: Config
            clusters:
            - name: staging
              cluster:
                server: https://9.10.11.12
            contexts:
            - name: staging
              context:
                cluster: staging
                user: staging-user
            current-context: staging
            users:
            - name: staging-user
              user:
                token: verysecrettoken
            """
        try existingYAML.write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        let result = try decode(String(contentsOfFile: path.string, encoding: .utf8))
        let stagingUser = try #require(result.users.first { $0.name == "staging-user" })
        #expect(stagingUser.authInfo.token == "verysecrettoken")
    }

    @Test func mergePreservesTokenFileAndImpersonation() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try tokenFileAndImpersonationYAML.write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        try expectTokenFileAndImpersonation(inFileAt: path)
    }

    @Test func mergeQuotesAmbiguousStrings() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try ambiguousStringsYAML.write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        try expectQuotedAmbiguousStrings(inFileAt: path)
    }

    @Test func mergePreservesNullImpersonationValues() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try nullImpersonationYAML.write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        try expectNullImpersonation(inFileAt: path)
    }

    @Test func mergeReplacesExistingEntryWithSameName() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev", server: "https://127.0.0.1:6445"), containerId: "dev", targetPath: path, log: log)
        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev", server: "https://127.0.0.1:6446"), containerId: "dev", targetPath: path, log: log)

        let result = try decode(String(contentsOfFile: path.string, encoding: .utf8))
        #expect(result.clusters.filter { $0.name == "dev" }.count == 1)
        #expect(result.contexts.filter { $0.name == "dev" }.count == 1)
        #expect(result.users.filter { $0.name == "dev" }.count == 1)
        #expect(result.clusters.first { $0.name == "dev" }?.cluster.server == "https://127.0.0.1:6446")
    }

    @Test func mergeIntoExistingEmptyFileSucceeds() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        // An existing but empty file, as produced by `KUBECONFIG=$(mktemp)`.
        try "".write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, setCurrentContext: true, log: log)

        let written = try decode(String(contentsOfFile: path.string, encoding: .utf8))
        #expect(written.clusters.count == 1)
        #expect(written.clusters[0].name == "dev")
        #expect(written.currentContext == "dev")
    }

    @Test func mergeIntoWhitespaceOnlyFileSucceeds() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try "\n    \n".write(toFile: path.string, atomically: true, encoding: .utf8)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, setCurrentContext: true, log: log)

        let written = try decode(String(contentsOfFile: path.string, encoding: .utf8))
        #expect(written.clusters.count == 1)
        #expect(written.currentContext == "dev")
    }

    @Test func mergeThrowsWhenExistingFileIsInvalidYAML() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try "this: is: not: valid: yaml: [[[".write(toFile: path.string, atomically: true, encoding: .utf8)

        #expect(throws: (any Error).self) {
            try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)
        }
    }

    @Test func mergeAlwaysSetsCurrentContext() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        // First create: sets current-context
        try ClusterHelper.mergeConfig(makeConfig(clusterName: "first"), containerId: "first", targetPath: path, setCurrentContext: true, log: log)
        // Second create: overwrites current-context to point to the new cluster
        try ClusterHelper.mergeConfig(makeConfig(clusterName: "second"), containerId: "second", targetPath: path, setCurrentContext: true, log: log)

        let result = try decode(String(contentsOfFile: path.string, encoding: .utf8))
        #expect(result.currentContext == "second")  // always switches to the most recently created cluster
        #expect(result.clusters.count == 2)
    }
}

// MARK: - file-permission behavior

private func mode(ofItemAtPath path: String) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: path)
    #expect(attrs[.posixPermissions] != nil)
    return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

@Suite("ClusterHelper.mergeConfig permissions")
struct MergeConfigPermissionTests {

    @Test func newKubeconfigIsOwnerOnly() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        #expect(try mode(ofItemAtPath: path.string) == 0o600)
    }

    @Test func existingWorldReadableKubeconfigIsTightened() throws {
        let (path, cleanup) = try makeTempFile()
        defer { cleanup() }

        try encode(makeConfig(clusterName: "old")).write(toFile: path.string, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.string)
        #expect(try mode(ofItemAtPath: path.string) == 0o644)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        #expect(try mode(ofItemAtPath: path.string) == 0o600)
    }

    @Test func createdDirectoryIsOwnerOnly() throws {
        let base = FilePath(FileManager.default.temporaryDirectory.path)
            .appending("kubeconfig-test-\(UUID().uuidString)")
        let dir = base.appending(".kube")
        let path = dir.appending("config")
        defer { try? FileManager.default.removeItem(atPath: base.string) }

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        #expect(try mode(ofItemAtPath: dir.string) == 0o700)
        #expect(try mode(ofItemAtPath: path.string) == 0o600)
    }

    @Test func existingDirectoryModeIsLeftUntouched() throws {
        let dir = FilePath(FileManager.default.temporaryDirectory.path)
            .appending("kubeconfig-test-\(UUID().uuidString)")
        let path = dir.appending("config")
        defer { try? FileManager.default.removeItem(atPath: dir.string) }

        // A pre-existing directory (e.g. a user-chosen location) is not re-permissioned.
        try FileManager.default.createDirectory(
            atPath: dir.string, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        #expect(try mode(ofItemAtPath: dir.string) == 0o755)

        try ClusterHelper.mergeConfig(makeConfig(clusterName: "dev"), containerId: "dev", targetPath: path, log: log)

        #expect(try mode(ofItemAtPath: dir.string) == 0o755)  // left as-is
        #expect(try mode(ofItemAtPath: path.string) == 0o600)  // file still owner-only
    }
}

// MARK: - env-dependent tests
// Both suites mutate the KUBECONFIG environment variable; wrap them in a
// common .serialized parent so they cannot race against each other.

@Suite("ClusterHelper env-dependent", .serialized)
struct KubeconfigEnvTests {

    // MARK: - resolveKubeconfigMergePath

    @Suite("ClusterHelper.resolveKubeconfigMergePath")
    struct ResolveKubeconfigMergePathTests {

        private func withKubeconfigEnv(_ value: String?, _ body: () -> Void) {
            let key = "KUBECONFIG"
            let original = Darwin.getenv(key).map { String(cString: $0) }
            if let value {
                setenv(key, value, 1)
            } else {
                unsetenv(key)
            }
            body()
            if let original {
                setenv(key, original, 1)
            } else {
                unsetenv(key)
            }
        }

        @Test func noEnvDefaultsToHomeKubeConfig() {
            withKubeconfigEnv(nil) {
                let path = ClusterHelper.resolveKubeconfigMergePath()
                #expect(path.string.hasSuffix(".kube/config"))
            }
        }

        @Test func singleEnvPathUsedDirectly() {
            withKubeconfigEnv("/tmp/my-kubeconfig") {
                let path = ClusterHelper.resolveKubeconfigMergePath()
                #expect(path.string == "/tmp/my-kubeconfig")
            }
        }

        @Test func multiplePathsFirstExistingWins() throws {
            let existing = FilePath(FileManager.default.temporaryDirectory.path)
                .appending("kube-exists-\(UUID().uuidString)")
            try "".write(toFile: existing.string, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(atPath: existing.string) }

            withKubeconfigEnv("/tmp/does-not-exist-a:\(existing.string):/tmp/does-not-exist-b") {
                let path = ClusterHelper.resolveKubeconfigMergePath()
                #expect(path.string == existing.string)
            }
        }

        @Test func multiplePathsNoneExistUsesLast() {
            withKubeconfigEnv("/tmp/no-exist-a:/tmp/no-exist-b:/tmp/no-exist-c") {
                let path = ClusterHelper.resolveKubeconfigMergePath()
                #expect(path.string == "/tmp/no-exist-c")
            }
        }
    }

    // MARK: - removeConfig behavior

    @Suite("ClusterHelper.removeConfig")
    struct RemoveConfigTests {

        private func withKubeconfig(_ initial: KubeConfig, _ body: () throws -> Void) throws {
            let tmp = FilePath(FileManager.default.temporaryDirectory.path)
                .appending("kubeconfig-remove-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(atPath: tmp.string) }
            try encode(initial).write(toFile: tmp.string, atomically: true, encoding: .utf8)
            let original = Darwin.getenv("KUBECONFIG").map { String(cString: $0) }
            setenv("KUBECONFIG", tmp.string, 1)
            defer {
                if let original { setenv("KUBECONFIG", original, 1) } else { unsetenv("KUBECONFIG") }
            }
            try body()
        }

        private func currentKubeconfig() throws -> KubeConfig {
            let path = ClusterHelper.resolveKubeconfigMergePath()
            return try decode(String(contentsOfFile: path.string, encoding: .utf8))
        }

        @Test func removesClusterContextAndUserEntries() throws {
            var initial = makeConfig(clusterName: "dev")
            let other = makeConfig(clusterName: "other")
            initial.clusters += other.clusters
            initial.contexts += other.contexts
            initial.users += other.users
            initial.currentContext = "other"

            try withKubeconfig(initial) {
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                let result = try currentKubeconfig()
                #expect(result.clusters.count == 1)
                #expect(!result.clusters.contains { $0.name == "dev" })
                #expect(result.users.count == 1)
                #expect(result.contexts.count == 1)
            }
        }

        @Test func tightensPermissions() throws {
            try withKubeconfig(makeConfig(clusterName: "dev")) {
                let path = ClusterHelper.resolveKubeconfigMergePath()
                // Simulate a world-readable file left by a vulnerable release.
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.string)

                try ClusterHelper.removeConfig(containerId: "dev", log: log)

                #expect(try mode(ofItemAtPath: path.string) == 0o600)  // remove path also owner-only
            }
        }

        @Test func clearsCurrentContextWhenItMatchesDeletedCluster() throws {
            var initial = makeConfig(clusterName: "dev")
            initial.currentContext = "dev"

            try withKubeconfig(initial) {
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                #expect(try currentKubeconfig().currentContext == nil)
            }
        }

        @Test func preservesCurrentContextWhenItPointsElsewhere() throws {
            var initial = makeConfig(clusterName: "dev")
            let other = makeConfig(clusterName: "other")
            initial.clusters += other.clusters
            initial.contexts += other.contexts
            initial.users += other.users
            initial.currentContext = "other"

            try withKubeconfig(initial) {
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                #expect(try currentKubeconfig().currentContext == "other")
            }
        }

        @Test func noopWhenFileDoesNotExist() throws {
            let missing = FilePath(FileManager.default.temporaryDirectory.path)
                .appending("kubeconfig-missing-\(UUID().uuidString)")
            let original = Darwin.getenv("KUBECONFIG").map { String(cString: $0) }
            setenv("KUBECONFIG", missing.string, 1)
            defer {
                if let original { setenv("KUBECONFIG", original, 1) } else { unsetenv("KUBECONFIG") }
            }
            try ClusterHelper.removeConfig(containerId: "dev", log: log)
        }

        private func withKubeconfigFile(contents: String, _ body: (FilePath) throws -> Void) throws {
            let tmp = FilePath(FileManager.default.temporaryDirectory.path)
                .appending("kubeconfig-file-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(atPath: tmp.string) }
            try contents.write(toFile: tmp.string, atomically: true, encoding: .utf8)
            let original = Darwin.getenv("KUBECONFIG").map { String(cString: $0) }
            setenv("KUBECONFIG", tmp.string, 1)
            defer {
                if let original { setenv("KUBECONFIG", original, 1) } else { unsetenv("KUBECONFIG") }
            }
            try body(tmp)
        }

        @Test func preservesTokenFileAndImpersonation() throws {
            try withKubeconfigFile(contents: tokenFileAndImpersonationYAML) { path in
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                try expectTokenFileAndImpersonation(inFileAt: path)
            }
        }

        @Test func quotesAmbiguousStrings() throws {
            try withKubeconfigFile(contents: ambiguousStringsYAML) { path in
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                try expectQuotedAmbiguousStrings(inFileAt: path)
            }
        }

        @Test func preservesNullImpersonationValues() throws {
            try withKubeconfigFile(contents: nullImpersonationYAML) { path in
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                try expectNullImpersonation(inFileAt: path)
            }
        }

        @Test func noopOnZeroByteFileLeavesFileUntouched() throws {
            try withKubeconfigFile(contents: "") { path in
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                let contents = try String(contentsOfFile: path.string, encoding: .utf8)
                #expect(contents.isEmpty)
            }
        }

        @Test func noopOnWhitespaceOnlyFileLeavesFileUntouched() throws {
            try withKubeconfigFile(contents: "\n    \n") { path in
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                let contents = try String(contentsOfFile: path.string, encoding: .utf8)
                #expect(contents == "\n    \n")
            }
        }

        @Test func noopOnUnparseableFileLeavesFileUntouched() throws {
            try withKubeconfigFile(contents: "this: is: not: valid: yaml: [[[") { path in
                try ClusterHelper.removeConfig(containerId: "dev", log: log)
                let contents = try String(contentsOfFile: path.string, encoding: .utf8)
                #expect(contents == "this: is: not: valid: yaml: [[[")
            }
        }
    }
}
