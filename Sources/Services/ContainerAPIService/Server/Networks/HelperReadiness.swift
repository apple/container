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
import Synchronization

/// Waits for a network helper to answer its first request, and gives up on the helper if it takes too long.
///
/// The helper is started by launchd after its service is registered. A helper that can't create its network exits,
/// and launchd keeps respawning it. A request that was sent while no instance was running can then wait for a reply
/// or an error that doesn't come. Nothing in the XPC client bounds that wait, and `XPCClient.send(responseTimeout:)`
/// can't, because it waits for the pending request to finish before it returns.
///
/// Removing the helper's job from launchd does end the wait: the pending request fails with a connection error.
/// So the deadline action is `expire`, which should remove the job, and the request itself fails right after.
enum HelperReadiness {
    /// The helper didn't answer before the deadline, and `expire` was called.
    struct Expired: Error {}

    private enum State {
        case waiting
        case ready
        case expired
    }

    /// Runs `request`, and calls `expire` once if it hasn't finished after `timeout`.
    ///
    /// - Parameters:
    ///   - timeout: How long to wait for `request`.
    ///   - request: The request to the helper. It has to finish, by returning or by throwing, once `expire` has run.
    ///   - expire: Called at most once, from another task, when the deadline passes. It should remove the helper.
    /// - Returns: What `request` returned.
    /// - Throws: `Expired` if the deadline passed, even if `request` also returned a value or threw a different error
    ///   as a result. Otherwise, whatever `request` threw.
    static func awaitReady<T: Sendable>(
        timeout: Duration,
        request: @Sendable () async throws -> T,
        expire: @escaping @Sendable () async -> Void
    ) async throws -> T {
        let state = Mutex<State>(.waiting)
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            // Only expire a helper that hasn't answered. Once `request` has returned, the helper is in use.
            let expired = state.withLock { state -> Bool in
                guard state == .waiting else {
                    return false
                }
                state = .expired
                return true
            }
            if expired {
                await expire()
            }
        }
        defer { watchdog.cancel() }

        let value: T
        do {
            value = try await request()
        } catch {
            if state.withLock({ $0 == .expired }) {
                throw Expired()
            }
            throw error
        }
        // `request` can succeed just as the deadline passes. The helper has been removed in that case.
        let answeredInTime = state.withLock { state -> Bool in
            guard state == .waiting else {
                return false
            }
            state = .ready
            return true
        }
        guard answeredInTime else {
            throw Expired()
        }
        return value
    }
}
