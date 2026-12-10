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
import Foundation
import Synchronization
import Testing

@testable import ContainerNetworkServer

struct NetworkLifecycleTests {
    // The tests yield SIGUSR1/2 without raising them: the lifecycle resets a signal it receives to
    // its default action, which must not touch the test process's SIGTERM/SIGINT handling.
    struct Failure: Error {}

    /// Records `start()` and `stop()` calls, and fails `start()` on request.
    final class FakeNetwork: Network {
        let failStart: Bool
        let calls = Mutex<[String]>([])

        init(failStart: Bool = false) { self.failStart = failStart }

        var id: String { "fake" }
        var variant: String? { nil }
        var status: NetworkStatus? { nil }
        func withAdditionalData(_ handler: (XPCMessage?) throws -> Void) throws { try handler(nil) }

        func start() async throws {
            calls.withLock { $0.append("start") }
            if failStart { throw Failure() }
        }

        func stop() async {
            calls.withLock { $0.append("stop") }
        }

        var recorded: [String] { calls.withLock { $0 } }
    }

    @Test func stopsAfterServeReturns() async throws {
        let network = FakeNetwork()
        let (signals, _) = AsyncStream.makeStream(of: Int32.self)
        let signal = try await NetworkLifecycle.run(network, until: signals) {}
        #expect(signal == nil)
        #expect(network.recorded == ["start", "stop"])
    }

    @Test func stopsWhenServeThrows() async {
        let network = FakeNetwork()
        let (signals, _) = AsyncStream.makeStream(of: Int32.self)
        await #expect(throws: Failure.self) {
            try await NetworkLifecycle.run(network, until: signals) { throw Failure() }
        }
        #expect(network.recorded == ["start", "stop"])
    }

    @Test func stopsOnSignal() async throws {
        let network = FakeNetwork()
        let (signals, continuation) = AsyncStream.makeStream(of: Int32.self)
        continuation.yield(SIGUSR1)
        let signal = try await NetworkLifecycle.run(network, until: signals) {
            try await Task.sleep(for: .seconds(60))
        }
        #expect(signal == SIGUSR1)
        #expect(network.recorded == ["start", "stop"])
    }

    @Test func stopsOnSignalBeforeServeUnwinds() async throws {
        let network = FakeNetwork()
        let (signals, continuation) = AsyncStream.makeStream(of: Int32.self)
        continuation.yield(SIGUSR2)
        try await NetworkLifecycle.run(network, until: signals) {
            // Ignores cancellation until the network is stopped, like a slow handler.
            let deadline = ContinuousClock.now + .seconds(10)
            while !network.recorded.contains("stop"), ContinuousClock.now < deadline { await Task.yield() }
            network.calls.withLock { $0.append("served") }
        }
        #expect(network.recorded == ["start", "stop", "served"])
    }

    @Test func keepsServingWhenSignalsEnd() async throws {
        let network = FakeNetwork()
        let (signals, continuation) = AsyncStream.makeStream(of: Int32.self)
        continuation.finish()
        let signal = try await NetworkLifecycle.run(network, until: signals) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(signal == nil)
        #expect(network.recorded == ["start", "stop"])
    }

    @Test func doesNotServeOrStopWhenStartThrows() async {
        let network = FakeNetwork(failStart: true)
        let (signals, _) = AsyncStream.makeStream(of: Int32.self)
        let served = Mutex(false)
        await #expect(throws: Failure.self) {
            try await NetworkLifecycle.run(network, until: signals) { served.withLock { $0 = true } }
        }
        #expect(!served.withLock { $0 })
        #expect(network.recorded == ["start"])
    }
}
