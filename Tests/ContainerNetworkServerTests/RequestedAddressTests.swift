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

import ContainerResource
import ContainerXPC
import ContainerizationError
import ContainerizationExtras
import Logging
import Testing

@testable import ContainerNetworkServer

private struct FakeNetwork: Network {
    let status: NetworkStatus?
    var id: String { "fake" }
    var variant: String? { nil }
    func withAdditionalData(_ handler: (XPCMessage?) throws -> Void) throws { try handler(nil) }
    func start() async throws {}
}

struct RequestedAddressTests {
    private func service() async throws -> DefaultNetworkService {
        let status = NetworkStatus(
            ipv4Subnet: try CIDRv4("192.168.70.0/24"),
            ipv4Gateway: try IPv4Address("192.168.70.1"),
            ipv6Subnet: try CIDRv6("fd00:70::/64")
        )
        return try await DefaultNetworkService(network: FakeNetwork(status: status), log: Logger(label: "test"))
    }

    private func allocate(
        _ service: DefaultNetworkService,
        _ hostname: String,
        ipv4: String? = nil,
        ipv6: String? = nil
    ) async throws -> ContainerResource.Attachment {
        try await service.allocate(
            hostname: hostname,
            macAddress: nil,
            aliases: [],
            ipv4Address: try ipv4.map { try IPv4Address($0) },
            ipv6Address: try ipv6.map { try IPv6Address($0) },
            session: XPCServerSession()
        ).attachment
    }

    private func expectError(_ code: ContainerizationError.Code, _ body: () async throws -> Void) async {
        let error = await #expect(throws: ContainerizationError.self) { try await body() }
        #expect(error?.code == code)
    }

    @Test func requestedAddressesAreUsed() async throws {
        let service = try await service()
        let attachment = try await allocate(service, "a", ipv4: "192.168.70.50", ipv6: "fd00:70::50")
        #expect(attachment.ipv4Address.address == (try IPv4Address("192.168.70.50")))
        #expect(attachment.ipv6Address?.address == (try IPv6Address("fd00:70::50")))

        let found = try #require(try await service.lookup(name: "a"))
        #expect(found.attachment.ipv4Address == attachment.ipv4Address)
        #expect(found.attachment.ipv6Address == attachment.ipv6Address)
    }

    @Test func addressInUseIsRejected() async throws {
        let service = try await service()
        _ = try await allocate(service, "a", ipv4: "192.168.70.50", ipv6: "fd00:70::50")
        await expectError(.exists) { _ = try await self.allocate(service, "b", ipv4: "192.168.70.50") }
        await expectError(.exists) { _ = try await self.allocate(service, "b", ipv6: "fd00:70::50") }
        // The same hostname cannot switch to another requested address.
        await expectError(.exists) { _ = try await self.allocate(service, "a", ipv6: "fd00:70::51") }
    }

    @Test func unusableAddressesAreRejected() async throws {
        let service = try await service()
        for address in ["192.168.71.5", "192.168.70.0", "192.168.70.1", "192.168.70.254", "192.168.70.255"] {
            await expectError(.invalidArgument) { _ = try await self.allocate(service, "a", ipv4: address) }
        }
        for address in ["fd00:71::5", "fd00:70::", "fd00:70::1", "fd00:70::ffff:ffff:ffff:ffff"] {
            await expectError(.invalidArgument) { _ = try await self.allocate(service, "a", ipv6: address) }
        }
        // Nothing was allocated by the failed requests.
        #expect(try await service.lookup(name: "a") == nil)
    }

    @Test func concurrentRequestsForOneIPv6AddressConflict() async throws {
        let service = try await service()
        async let first: Bool = (try? await allocate(service, "a", ipv6: "fd00:70::60")) != nil
        async let second: Bool = (try? await allocate(service, "b", ipv6: "fd00:70::60")) != nil
        let results = await [first, second]
        #expect(results.filter { $0 }.count == 1)
    }
}
