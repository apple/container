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

/// Runs a network for the life of a helper process.
public enum NetworkLifecycle {
    private enum Outcome: Sendable {
        case served
        case signal(Int32)
        case signalsEnded
    }

    /// Starts `network`, runs `serve` until it returns or a signal arrives on `signals`, then
    /// stops the network. Once `start()` succeeds, `stop()` runs on every exit, so a failed or
    /// signalled helper doesn't strand the network's host resources.
    ///
    /// - Returns: The signal that ended the run, or `nil` if `serve` returned.
    @discardableResult
    public static func run(
        _ network: any Network,
        until signals: AsyncStream<Int32>,
        serve: @escaping @Sendable () async throws -> Void
    ) async throws -> Int32? {
        // In a task of its own, so cancellation of the caller can't cut the start short.
        try await Task { try await network.start() }.value
        // Stopped as soon as a signal arrives: `serve` may take long to unwind.
        var stopped = false
        let signal: Int32?
        do {
            signal = try await withThrowingTaskGroup(of: Outcome.self) { group in
                group.addTask {
                    try await serve()
                    return .served
                }
                group.addTask {
                    for await signal in signals {
                        return .signal(signal)
                    }
                    return .signalsEnded
                }
                for try await outcome in group {
                    switch outcome {
                    case .served:
                        group.cancelAll()
                        return nil
                    case .signal(let signal):
                        // A second one ends the process if stopping hangs.
                        Foundation.signal(signal, SIG_DFL)
                        group.cancelAll()
                        await stop(network)
                        stopped = true
                        return signal
                    case .signalsEnded:
                        continue
                    }
                }
                return nil
            }
        } catch {
            if !stopped { await stop(network) }
            throw error
        }
        if !stopped { await stop(network) }
        return signal
    }

    /// Stops `network` in a task of its own, so cancellation of the caller can't cut it short.
    private static func stop(_ network: any Network) async {
        await Task { await network.stop() }.value
    }
}
