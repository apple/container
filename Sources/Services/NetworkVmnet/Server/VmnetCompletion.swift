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

import ContainerizationExtras
import Synchronization
import vmnet

/// The status a vmnet completion handler delivers once. A stuck InternetSharing never calls the
/// handler, so every wait has a time limit.
final class VmnetCompletion: Sendable {
    private typealias Waiter = CheckedContinuation<vmnet_return_t?, Never>

    private struct State {
        var status: vmnet_return_t?
        var waiter: Waiter?
        var cancelled = false
    }

    private let state = Mutex(State())

    /// Delivers `status`. Later calls are ignored.
    func complete(_ status: vmnet_return_t) {
        let waiter = state.withLock { state -> Waiter? in
            guard state.status == nil else { return nil }
            state.status = status
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: status)
    }

    /// Waits for the status. Returns `nil` if it doesn't arrive within `timeout`.
    func wait(timeout: Duration) async -> vmnet_return_t? {
        if let status = state.withLock({ $0.status }) {
            return status
        }
        return (try? await Timeout.run(for: timeout) { await self.status() }) ?? nil
    }

    /// Waits for the status. Returns `nil` when the task is cancelled.
    private func status() async -> vmnet_return_t? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: Waiter) in
                let ready = state.withLock { state -> vmnet_return_t?? in
                    if let status = state.status { return status }
                    if state.cancelled {
                        state.cancelled = false
                        return .some(nil)
                    }
                    precondition(state.waiter == nil, "one wait at a time")
                    state.waiter = waiter
                    return nil
                }
                if let ready { waiter.resume(returning: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let waiter = state.waiter else {
                    // Cancelled before the waiter registered.
                    state.cancelled = true
                    return nil
                }
                state.waiter = nil
                return waiter
            }
            waiter?.resume(returning: nil)
        }
    }
}
