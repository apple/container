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

import ContainerClusterServiceClient
import ContainerResource
import ContainerizationError
import Foundation
import Logging
import SystemPackage
import Testing

@testable import ContainerClusterService

@Suite("ClusterService")
struct ClusterServiceTests {
    private func makeRoot() -> FilePath {
        FilePath(FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path)
    }

    private func removeRoot(_ root: FilePath) {
        try? FileManager.default.removeItem(atPath: root.string)
    }

    private func makeService(
        root: FilePath, snapshots: [ContainerSnapshot] = [], provision: @escaping ClusterService.Provisioner = { _, _, _ in }
    ) throws -> ClusterService {
        try ClusterService(root: root, listContainers: { snapshots }, provision: provision, log: Logger(label: "test"))
    }

    private func expectCode(_ code: ContainerizationError.Code, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected error \(code)")
        } catch let error as ContainerizationError {
            #expect(error.code == code)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func createNewThenGet() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root, snapshots: [try makeControlPlane("dev")])
        let config = makeConfig("dev")
        let created = try await service.create(configuration: config, options: testOptions)
        #expect(created.configuration == config)
        #expect(created.status.state == .running)
        let info = try await service.get(name: "dev")
        #expect(info.status.state == .running)
        #expect(info.configuration == config)
    }

    @Test func createDuplicateWithLiveNodeThrowsExists() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root, snapshots: [try makeControlPlane("dev")])
        let config = makeConfig("dev")
        _ = try await service.create(configuration: config, options: testOptions)
        do {
            _ = try await service.create(configuration: makeConfig("dev", workers: 1), options: testOptions)
            Issue.record("expected error")
        } catch let error as ContainerizationError {
            #expect(error.code == .exists)
            #expect(error.message.contains("container cluster delete --name dev"))
        }
        #expect(try await service.get(name: "dev").configuration == config)
    }

    /// Lets a container lister call back into the service it belongs to.
    private actor ServiceBox {
        private var service: ClusterService?
        private var attempted = false
        private(set) var deleteError: Error?

        func set(_ service: ClusterService) {
            self.service = service
        }

        /// Attempts one delete, from the first listing.
        func tryDelete(named name: String) async {
            guard !attempted else { return }
            attempted = true
            do {
                try await service?.delete(name: name)
            } catch {
                deleteError = error
            }
        }
    }

    @Test func deleteDuringCreateIsRefused() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        _ = try await makeService(root: root).create(configuration: makeConfig("dev"), options: testOptions)
        let box = ServiceBox()
        let service = try ClusterService(
            root: root,
            listContainers: {
                await box.tryDelete(named: "dev")
                return []
            }, provision: { _, _, _ in }, log: Logger(label: "test"))
        await box.set(service)
        let replacement = makeConfig("dev", workers: 1)
        _ = try await service.create(configuration: replacement, options: testOptions)
        #expect((await box.deleteError as? ContainerizationError)?.code == .invalidState)
        #expect(try await makeService(root: root).get(name: "dev").configuration == replacement)
    }

    @Test func createReplacesStaleRecord() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root)
        _ = try await service.create(configuration: makeConfig("dev"), options: testOptions)
        let replacement = makeConfig("dev", workers: 1)
        _ = try await service.create(configuration: replacement, options: testOptions)
        #expect(try await service.get(name: "dev").configuration == replacement)
    }

    private struct ListFailure: Error {}

    @Test func createLeavesRecordWhenListFails() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let config = makeConfig("dev")
        _ = try await makeService(root: root).create(configuration: config, options: testOptions)
        let failing = try ClusterService(
            root: root, listContainers: { throw ListFailure() }, provision: { _, _, _ in }, log: Logger(label: "test"))
        do {
            _ = try await failing.create(configuration: makeConfig("dev", workers: 1), options: testOptions)
            Issue.record("expected error")
        } catch is ListFailure {
        }
        #expect(try await makeService(root: root).get(name: "dev").configuration == config)
    }

    @Test func getMissingThrowsNotFound() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root)
        await expectCode(.notFound) { _ = try await service.get(name: "nope") }
    }

    @Test func listIsSortedAndJoinsContainers() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root, snapshots: [try makeControlPlane("bb")])
        _ = try await service.create(configuration: makeConfig("bb"), options: testOptions)
        _ = try await service.create(configuration: makeConfig("aa"), options: testOptions)
        let infos = try await service.list()
        #expect(infos.map(\.configuration.name) == ["aa", "bb"])
        #expect(infos[0].status.state != .running)
        #expect(infos[1].status.state == .running)
    }

    @Test func deleteRemovesRecordThenReportsNotFound() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root)
        _ = try await service.create(configuration: makeConfig("dev"), options: testOptions)
        try await service.delete(name: "dev")
        #expect(try await service.list().isEmpty)
        await expectCode(.notFound) { try await service.delete(name: "dev") }
    }

    @Test func deleteLeavesNonClusterEntriesAlone() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root)
        let lock = root.appending("port.lock")
        try Data("x".utf8).write(to: URL(filePath: lock.string))
        let plain = root.appending("plain")
        try FileManager.default.createDirectory(atPath: plain.string, withIntermediateDirectories: true)
        await expectCode(.notFound) { try await service.delete(name: "port.lock") }
        await expectCode(.notFound) { try await service.delete(name: "plain") }
        await expectCode(.notFound) { try await service.delete(name: "missing") }
        #expect(FileManager.default.fileExists(atPath: lock.string))
        #expect(FileManager.default.fileExists(atPath: plain.string))
    }

    @Test func deleteInvalidNameThrowsAndLeavesSiblingsIntact() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root)
        let config = makeConfig("dev")
        _ = try await service.create(configuration: config, options: testOptions)
        let sibling = root.removingLastComponent().appending("sibling-\(UUID().uuidString)")
        try Data("x".utf8).write(to: URL(filePath: sibling.string))
        defer { try? FileManager.default.removeItem(atPath: sibling.string) }
        for bad in ["..", "", ".", "a/b"] {
            await expectCode(.invalidArgument) { try await service.delete(name: bad) }
        }
        #expect(try await service.get(name: "dev").configuration == config)
        #expect(FileManager.default.fileExists(atPath: sibling.string))
    }

    // MARK: - Provisioning

    @Test func clusterBeingCreatedIsReportedAndCannotBeCreatedOrDeletedAgain() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let gate = Gate()
        // No node containers exist while the first create runs, so the record looks stale to a plain liveness check.
        let service = try makeService(root: root) { _, _, _ in await gate.pass() }
        let config = makeConfig("dev")
        let first = Task { try await service.create(configuration: config, options: testOptions) }
        await gate.waitForArrival()

        #expect(try await service.get(name: "dev").status.state == .creating)
        #expect(try await service.list().map(\.status.state) == [.creating])
        await expectCode(.exists) { _ = try await service.create(configuration: makeConfig("dev", workers: 1), options: testOptions) }
        await expectCode(.invalidState) { try await service.delete(name: "dev") }

        gate.open()
        let created = try await first.value
        #expect(created.configuration == config)
        #expect(created.status.state == .stopped)
        #expect(try await service.get(name: "dev").status.state == .stopped)
    }

    @Test func createsOfDifferentClustersRunConcurrently() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let gate = Gate()
        let service = try makeService(root: root) { configuration, _, _ in
            if configuration.name == "aa" { await gate.pass() }
        }
        let held = Task { try await service.create(configuration: makeConfig("aa"), options: testOptions) }
        await gate.waitForArrival()
        _ = try await service.create(configuration: makeConfig("bb"), options: testOptions)
        #expect(try await service.list().map(\.status.state) == [.creating, .stopped])
        gate.open()
        _ = try await held.value
    }

    private struct ProvisionFailure: Error {}

    private actor Recorder {
        private(set) var options: ClusterCreateOptions?
        private(set) var descriptions: [String] = []

        func record(_ options: ClusterCreateOptions) { self.options = options }
        func append(_ description: String) { descriptions.append(description) }
    }

    @Test func failedProvisionRemovesRecordAndFreesName() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let service = try makeService(root: root) { _, _, _ in throw ProvisionFailure() }
        do {
            _ = try await service.create(configuration: makeConfig("dev"), options: testOptions)
            Issue.record("expected error")
        } catch is ProvisionFailure {
        }
        await expectCode(.notFound) { _ = try await service.get(name: "dev") }
        let config = makeConfig("dev")
        #expect(try await makeService(root: root).create(configuration: config, options: testOptions).configuration == config)
    }

    @Test func cancelledCreateRemovesRecordAndFreesName() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let gate = Gate()
        let service = try makeService(root: root) { _, _, _ in
            gate.arrive()
            try await Task.sleep(for: .seconds(3600))
        }
        let create = Task { try await service.create(configuration: makeConfig("dev"), options: testOptions) }
        await gate.waitForArrival()
        create.cancel()
        do {
            _ = try await create.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
        }
        await expectCode(.notFound) { _ = try await service.get(name: "dev") }
        await expectCode(.notFound) { try await service.delete(name: "dev") }
    }

    @Test func createPassesOptionsAndForwardsProgress() async throws {
        let root = makeRoot()
        defer { removeRoot(root) }
        let options = ClusterCreateOptions(
            nodeImage: "example.com/node:v1.35.5", workers: [.init(cpus: 4, memory: "8g")], environment: ["HTTPS_PROXY": "http://proxy:3128"])
        let recorder = Recorder()
        let service = try makeService(root: root) { _, options, progress in
            await recorder.record(options)
            await progress("Starting cluster")
            await progress("Running kubeadm init")
        }
        _ = try await service.create(configuration: makeConfig("dev", workers: 1), options: options) { description in
            await recorder.append(description)
        }
        #expect(await recorder.options == options)
        #expect(await recorder.descriptions == ["Starting cluster", "Running kubeadm init"])
    }
}
