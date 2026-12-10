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

import Foundation
import Testing
import vmnet

@testable import ContainerNetworkVmnetServer

struct VmnetCompletionTests {
    @Test func returnsStatusDeliveredBeforeWait() async {
        let completion = VmnetCompletion()
        completion.complete(.VMNET_SUCCESS)
        #expect(await completion.wait(timeout: .seconds(5)) == .VMNET_SUCCESS)
    }

    @Test func returnsStatusDeliveredWhileWaiting() async {
        let completion = VmnetCompletion()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { completion.complete(.VMNET_FAILURE) }
        #expect(await completion.wait(timeout: .seconds(5)) == .VMNET_FAILURE)
    }

    @Test func timesOutWithoutStatus() async {
        let completion = VmnetCompletion()
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await completion.wait(timeout: .milliseconds(100)) == nil)
        let elapsed = clock.now - start
        #expect(elapsed >= .milliseconds(100))
        #expect(elapsed < .seconds(5))
    }

    @Test func keepsFirstStatus() async {
        let completion = VmnetCompletion()
        completion.complete(.VMNET_SUCCESS)
        completion.complete(.VMNET_FAILURE)
        #expect(await completion.wait(timeout: .seconds(5)) == .VMNET_SUCCESS)
    }

    @Test func waitsAgainAfterTimeout() async {
        let completion = VmnetCompletion()
        #expect(await completion.wait(timeout: .milliseconds(10)) == nil)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { completion.complete(.VMNET_SUCCESS) }
        #expect(await completion.wait(timeout: .seconds(5)) == .VMNET_SUCCESS)
    }

    @Test func returnsDeliveredStatusInCancelledTask() async {
        let completion = VmnetCompletion()
        completion.complete(.VMNET_SUCCESS)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await completion.wait(timeout: .seconds(5))
        }
        #expect(await task.value == .VMNET_SUCCESS)
    }

    @Test func deliversStatusAfterTimeout() async {
        let completion = VmnetCompletion()
        #expect(await completion.wait(timeout: .milliseconds(10)) == nil)
        completion.complete(.VMNET_SUCCESS)
        #expect(await completion.wait(timeout: .seconds(5)) == .VMNET_SUCCESS)
    }
}
