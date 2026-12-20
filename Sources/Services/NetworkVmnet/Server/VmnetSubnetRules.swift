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

import ContainerizationError
import ContainerizationExtras

/// The IPv4 subnets that vmnet accepts for a network.
///
/// `vmnet_network_configuration_set_ipv4_subnet` is documented to require a subnet in the private IPv4 range
/// (RFC 1918) that is no smaller than a /30. vmnet reports a subnet it refuses only as a general failure when the
/// network is created, so check here and say why.
///
/// vmnet applies the private range rule to the address that it is given as the host address. This helper gives it the
/// first usable address of the subnet, so that is the address checked here.
enum VmnetSubnetRules {
    private static let privateRanges: [CIDRv4] = [
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
    ].compactMap { try? CIDRv4($0) }

    /// The longest prefix vmnet accepts. A /31 or /32 has no room for a host and its guests.
    private static let longestPrefix: UInt8 = 30

    /// The address that the helper gives vmnet as the host address of `subnet`.
    static func hostAddress(of subnet: CIDRv4) -> IPv4Address {
        IPv4Address(subnet.lower.value + 1)
    }

    /// Throws if vmnet would refuse `subnet`.
    static func validate(_ subnet: CIDRv4) throws {
        guard subnet.prefix.length <= longestPrefix else {
            throw ContainerizationError(
                .invalidArgument,
                message: "subnet \(subnet) is too small: vmnet needs a prefix of /\(longestPrefix) or shorter"
            )
        }
        let host = hostAddress(of: subnet)
        guard privateRanges.contains(where: { $0.contains(host) }) else {
            throw ContainerizationError(
                .invalidArgument,
                message:
                    "subnet \(subnet) is not in a private range: vmnet needs its first address, \(host), to be in 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16"
            )
        }
    }
}
