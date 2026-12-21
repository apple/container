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
import ContainerizationError
import ContainerizationExtras
import Testing

@testable import ContainerAPIService

struct AttachmentMACAssignerTests {
    private func attachment(_ network: String, mac: MACAddress? = nil) -> AttachmentConfiguration {
        AttachmentConfiguration(network: network, options: AttachmentOptions(hostname: "h.test.", macAddress: mac))
    }

    private let macA = MACAddress(0xf200_0000_000a)

    @Test func assignFillsMissingAndKeepsExplicit() throws {
        let assigned = AttachmentMACAssigner.assign(networks: [attachment("default"), attachment("other", mac: macA)])
        #expect(assigned[1].options.macAddress == macA)
        let generated = try #require(assigned[0].options.macAddress)
        #expect((generated.value >> 40) & 0x03 == 0x02)
    }

    @Test func networkAttachedTwiceIsRejected() {
        let error = #expect(throws: ContainerizationError.self) {
            try AttachmentMACAssigner.validate(networks: [attachment("default"), attachment("default")])
        }
        #expect(error?.code == .invalidArgument)
    }
}
