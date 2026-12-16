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
import Testing

@testable import ContainerNetworkVmnetServer

struct VmnetSubnetRulesTests {
    @Test(arguments: [
        "192.168.66.0/24",
        "192.168.0.0/16",
        "10.0.0.0/8",
        "10.77.0.0/16",
        "172.16.0.0/12",
        "172.31.255.0/24",
        "192.168.1.0/30",
        // The host bits that were typed are dropped, so this is the same subnet as 192.168.66.0/24.
        "192.168.66.77/24",
    ])
    func acceptsPrivateSubnets(cidr: String) throws {
        try VmnetSubnetRules.validate(CIDRv4(cidr))
    }

    @Test(arguments: [
        "132.124.0.0/16",
        "11.0.0.0/8",
        "172.15.255.0/24",
        "172.32.0.0/16",
        "192.167.0.0/16",
        "192.169.0.0/16",
        // Other special ranges are not RFC 1918.
        "100.64.0.0/10",
        "169.254.0.0/16",
        "198.18.0.0/15",
    ])
    func rejectsSubnetsOutsideThePrivateRanges(cidr: String) throws {
        #expect {
            try VmnetSubnetRules.validate(CIDRv4(cidr))
        } throws: { error in
            guard let error = error as? ContainerizationError else {
                return false
            }
            return error.code == .invalidArgument && error.message.contains("not in a private range")
        }
    }

    @Test(arguments: ["192.168.1.0/31", "192.168.1.0/32", "10.0.0.5/32"])
    func rejectsSubnetsSmallerThanASlash30(cidr: String) throws {
        #expect {
            try VmnetSubnetRules.validate(CIDRv4(cidr))
        } throws: { error in
            guard let error = error as? ContainerizationError else {
                return false
            }
            return error.code == .invalidArgument && error.message.contains("too small")
        }
    }

    @Test
    func checksTheFirstAddressAsVmnetDoes() throws {
        // Only the host address is tested, so a subnet that starts in a private range and runs past it passes.
        try VmnetSubnetRules.validate(CIDRv4("192.168.0.0/15"))
        // The first address of this subnet is 0.0.0.1.
        #expect(throws: ContainerizationError.self) {
            try VmnetSubnetRules.validate(CIDRv4("0.0.0.0/1"))
        }
    }

    @Test
    func theHostAddressIsTheFirstUsableAddress() throws {
        #expect(VmnetSubnetRules.hostAddress(of: try CIDRv4("192.168.66.0/24")).description == "192.168.66.1")
        #expect(VmnetSubnetRules.hostAddress(of: try CIDRv4("10.0.0.0/8")).description == "10.0.0.1")
    }
}
