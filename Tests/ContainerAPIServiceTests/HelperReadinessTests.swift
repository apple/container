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
import Foundation
import Synchronization
import Testing

@testable import ContainerAPIService

/// Tests of the watchdog that waits for a network helper to answer. They don't use launchd: the "helper" is a stream
/// that a test finishes, the way removing the helper's job ends a pending request.
struct HelperReadinessTests {
    private final class Counter: Sendable {
        private let count = Mutex(0)

        func increment() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    /// A request that waits until `finish` is called.
    private struct PendingRequest: Sendable {
        let stream: AsyncThrowingStream<Void, Error>
        let continuation: AsyncThrowingStream<Void, Error>.Continuation

        init() {
            (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        }

        func wait() async throws {
            for try await _ in stream {}
        }
    }

    private static let timeout: Duration = .milliseconds(150)
    private static let longerThanTimeout: Duration = .milliseconds(400)

    @Test
    func returnsWhatTheRequestReturnsAndDoesNotExpire() async throws {
        let expired = Counter()

        let value = try await HelperReadiness.awaitReady(
            timeout: Self.timeout,
            request: { 42 },
            expire: { expired.increment() }
        )
        // The watchdog has to be gone once the helper has answered.
        try await Task.sleep(for: Self.longerThanTimeout)

        #expect(value == 42)
        #expect(expired.value == 0)
    }

    @Test
    func expiresAHelperThatDoesNotAnswer() async throws {
        let expired = Counter()
        let pending = PendingRequest()

        await #expect(throws: HelperReadiness.Expired.self) {
            try await HelperReadiness.awaitReady(
                timeout: Self.timeout,
                request: { try await pending.wait() },
                // Removing the helper's job ends the pending request with a connection error.
                expire: {
                    expired.increment()
                    pending.continuation.finish(throwing: ContainerizationError(.interrupted, message: "connection interrupted"))
                }
            )
        }

        #expect(expired.value == 1)
    }

    @Test
    func anAnswerThatArrivesAfterTheDeadlineIsAFailure() async throws {
        let expired = Counter()
        let pending = PendingRequest()

        await #expect(throws: HelperReadiness.Expired.self) {
            try await HelperReadiness.awaitReady(
                timeout: Self.timeout,
                request: {
                    try await pending.wait()
                    return "answered"
                },
                // The request succeeds just as the helper is removed.
                expire: {
                    expired.increment()
                    pending.continuation.finish()
                }
            )
        }
        // Nothing may call \`expire\` a second time.
        try await Task.sleep(for: Self.timeout)

        #expect(expired.value == 1)
    }

    @Test
    func passesOnTheRequestsOwnErrorWithoutExpiring() async throws {
        let expired = Counter()

        await #expect {
            try await HelperReadiness.awaitReady(
                timeout: Self.timeout,
                request: { throw ContainerizationError(.interrupted, message: "the helper exited") },
                expire: { expired.increment() }
            ) as Int
        } throws: { error in
            (error as? ContainerizationError)?.code == .interrupted
        }
        try await Task.sleep(for: Self.longerThanTimeout)

        #expect(expired.value == 0)
    }
}
