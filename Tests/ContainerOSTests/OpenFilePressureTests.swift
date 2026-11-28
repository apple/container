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

import Testing

@testable import ContainerOS

struct OpenFilePressureTests {
    private let policy = VirtiofsReclaimPolicy(threshold: 0.5, minimumInterval: .seconds(30))

    @Test func limitIsTheLowerOfFilesAndVnodes() {
        // A raised kern.maxfiles leaves the vnode table as the binding limit.
        let raised = OpenFilePressure(openFiles: 0, maxFiles: 2_147_483_647, maxVnodes: 263_168)
        #expect(raised.limit == 263_168)
        let stock = OpenFilePressure(openFiles: 0, maxFiles: 245_760, maxVnodes: 263_168)
        #expect(stock.limit == 245_760)
    }

    @Test func belowThresholdDoesNotReclaim() {
        let pressure = OpenFilePressure(openFiles: 131_583, maxFiles: 524_288, maxVnodes: 263_168)
        #expect(!policy.shouldReclaim(pressure, sinceLastReclaim: nil))
    }

    @Test func atThresholdReclaims() {
        let pressure = OpenFilePressure(openFiles: 131_584, maxFiles: 524_288, maxVnodes: 263_168)
        #expect(policy.shouldReclaim(pressure, sinceLastReclaim: nil))
    }

    @Test func reclaimIsRateLimited() {
        let pressure = OpenFilePressure(openFiles: 250_000, maxFiles: 524_288, maxVnodes: 263_168)
        #expect(!policy.shouldReclaim(pressure, sinceLastReclaim: .seconds(10)))
        #expect(policy.shouldReclaim(pressure, sinceLastReclaim: .seconds(30)))
    }

    @Test func zeroLimitNeverReclaims() {
        let pressure = OpenFilePressure(openFiles: 10, maxFiles: 0, maxVnodes: 263_168)
        #expect(!policy.shouldReclaim(pressure, sinceLastReclaim: nil))
    }

    @Test func readsHostValues() throws {
        let pressure = try OpenFilePressure.current()
        #expect(pressure.openFiles > 0)
        #expect(pressure.maxFiles > 0)
        #expect(pressure.maxVnodes > 0)
    }
}
