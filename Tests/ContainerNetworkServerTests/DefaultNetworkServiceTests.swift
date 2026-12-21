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
import ContainerizationExtras
import Foundation
import Logging
import Testing

@testable import ContainerNetworkServer
@testable import ContainerXPC

struct DefaultNetworkServiceTests {
    private struct StubNetwork: Network {
        let id = "test"
        let variant: String? = nil
        var status: NetworkStatus? {
            get async {
                // .2 through .5 are allocatable.
                NetworkStatus(ipv4Subnet: try! CIDRv4("192.168.0.0/29"), ipv4Gateway: try! IPv4Address("192.168.0.1"), ipv6Subnet: nil)
            }
        }
        func withAdditionalData(_ handler: (XPCMessage?) throws -> Void) throws { try handler(nil) }
        func start() async throws {}
    }

    // Third-party helpers get no retain calls, so a kept preference would never be freed.
    @Test func testWithoutStateFileAddressIsFreedOnDisconnect() async throws {
        let service = try await DefaultNetworkService(network: StubNetwork(), log: .init(label: "test"))
        let session = XPCServerSession()
        _ = try await service.allocate(hostname: "gone", macAddress: MACAddress(0xf200_0000_000a), aliases: [], session: session)
        await session.fireDisconnect()

        for i in 0..<4 {
            _ = try await service.allocate(hostname: "h\(i)", macAddress: nil, aliases: [], session: XPCServerSession())
        }
    }

    @Test func testWithStateFileStoppedContainerKeepsAddress() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "allocations-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let service = try await DefaultNetworkService(network: StubNetwork(), stateURL: url, log: .init(label: "test"))
        let mac = MACAddress(0xf200_0000_000a)
        let session = XPCServerSession()
        let first = try await service.allocate(hostname: "web", macAddress: mac, aliases: [], session: session).attachment
        await session.fireDisconnect()

        _ = try await service.allocate(hostname: "other", macAddress: nil, aliases: [], session: XPCServerSession())
        let again = try await service.allocate(hostname: "web", macAddress: mac, aliases: [], session: XPCServerSession()).attachment
        #expect(again.ipv4Address == first.ipv4Address)
    }
}
