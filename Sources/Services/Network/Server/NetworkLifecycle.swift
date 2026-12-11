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

import ContainerizationOS
import Foundation

/// Runs a network for the life of a helper process.
public enum NetworkLifecycle {
    private enum Outcome: Sendable {
        case served
        case signal(Int32)
        case signalsEnded
    }

    /// Starts `network`, runs `serve` until it returns or one of `signals` arrives, then stops the
    /// network. Once `start()` succeeds, `stop()` runs on every exit, so a failed or signalled
    /// helper doesn't strand the network's host resources. The signals get their default action back:
    /// after a signal before stopping, so another one ends the process if stopping hangs;
    /// otherwise after stopping.
    ///
    /// - Returns: The signal that ended the run, or `nil` if `serve` returned.
    @discardableResult
    public static func run(
        _ network: any Network,
        untilSignals signals: [Int32] = [SIGTERM, SIGINT],
        serve: @escaping @Sendable () async throws -> Void
    ) async throws -> Int32? {
        // Subscribe before `start()`: AsyncSignalHandler drops signals no stream is waiting for.
        let stream = AsyncSignalHandler.create(notify: signals).signals
        return try await run(network, until: stream, resetting: signals, serve: serve)
    }

    /// `run` with the signal stream given, for tests. `resetting` lists the signals the stream
    /// delivers, which the process otherwise ignores.
    @discardableResult
    static func run(
        _ network: any Network,
        until signals: AsyncStream<Int32>,
        resetting resetSignals: [Int32],
        serve: @escaping @Sendable () async throws -> Void
    ) async throws -> Int32? {
        func restoreSignals() {
            for signal in resetSignals { Foundation.signal(signal, SIG_DFL) }
        }
        // In a task of its own, so cancellation of the caller can't cut the start short.
        do {
            try await Task { try await network.start() }.value
        } catch {
            restoreSignals()
            throw error
        }
        // Called on every exit. After a signal the signals are reset first, so another one ends
        // the process if stopping hangs; otherwise after stopping, so one can't cut it short.
        var stopped = false
        func shutDown(signalled: Bool = false) async {
            guard !stopped else { return }
            stopped = true
            if signalled { restoreSignals() }
            await stop(network)
            if !signalled { restoreSignals() }
        }
        do {
            let signal = try await withThrowingTaskGroup(of: Outcome.self) { group -> Int32? in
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
                        group.cancelAll()
                        await shutDown(signalled: true)
                        return signal
                    case .signalsEnded:
                        continue
                    }
                }
                return nil
            }
            await shutDown()
            return signal
        } catch {
            await shutDown()
            throw error
        }
    }

    /// Stops `network` in a task of its own, so cancellation of the caller can't cut it short.
    private static func stop(_ network: any Network) async {
        await Task { await network.stop() }.value
    }
}
