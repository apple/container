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

import ArgumentParser
import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationOS
import Foundation
import MachineAPIClient

extension Application {
    public struct MachineStats: AsyncLoggableCommand {
        public static let configuration = CommandConfiguration(
            commandName: "stats",
            abstract: "Display resource usage statistics for a container machine")

        @Argument(help: "Container machine ID (uses default if not specified)")
        var id: String?

        @Option(name: .long, help: "Format of the output")
        var format: ListFormat = .table

        @Flag(name: .long, help: "Disable streaming stats and only pull the first result")
        var noStream = false

        @OptionGroup
        public var logOptions: Flags.Logging

        public init() {}

        public func run() async throws {
            let machineClient = MachineClient()
            let machineId = try await resolveMachineId(id, client: machineClient)

            // A running container machine is itself backed by a container, so its resource
            // usage is that container's stats. Resolve the backing container up front, which
            // also reports a stopped or missing machine before any streaming output starts.
            let machine = try await machineClient.inspect(id: machineId)
            guard machine.status == .running else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container machine \(machineId) is not running"
                )
            }
            guard let containerId = machine.containerId else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container machine \(machineId) is running but has no container ID"
                )
            }

            let client = ContainerClient()

            if format != .table || noStream {
                // Static mode - get stats once and exit.
                let sample = try await Self.sample(client: client, containerId: containerId)
                try Output.render(payload: Self.reports(for: sample, machineId: machineId), format: format) {
                    Self.statsTable(machineId: machineId, snapshot: sample)
                }
            } else {
                // Streaming mode - continuously update like top.
                // Enter alternate screen buffer and hide cursor.
                print("\u{001B}[?1049h\u{001B}[?25l", terminator: "")
                fflush(stdout)

                defer {
                    // Exit alternate screen buffer and show cursor again.
                    print("\u{001B}[?25h\u{001B}[?1049l", terminator: "")
                    fflush(stdout)
                }

                try await withThrowingTaskGroup(of: Void.self) { group in
                    defer { group.cancelAll() }
                    group.addTask {
                        let handler = AsyncSignalHandler.create(notify: [SIGINT, SIGTERM])
                        for await _ in handler.signals {
                            throw CancellationError()
                        }
                    }
                    group.addTask { [client, containerId, machineId] in
                        try await Self.runStreaming(
                            client: client, containerId: containerId, machineId: machineId)
                    }
                    do {
                        try await group.next()
                    } catch is CancellationError {
                        // Normal exit on signal, defer will restore the terminal
                    }
                }
            }
        }

        private static func runStreaming(
            client: ContainerClient, containerId: String, machineId: String
        ) async throws {
            ContainerStats.clearScreen()
            // Show header right away.
            print(statsTable(machineId: machineId, snapshot: nil))

            while true {
                do {
                    let sample = try await sample(client: client, containerId: containerId)

                    ContainerStats.clearScreen()
                    print(statsTable(machineId: machineId, snapshot: sample))

                    if sample == nil {
                        try await Task.sleep(for: ContainerStats.sampleInterval)
                    }
                } catch {
                    ContainerStats.clearScreen()
                    print("error collecting stats: \(error)")
                    try await Task.sleep(for: ContainerStats.sampleInterval)
                }
            }
        }

        /// Samples the machine's backing container, reusing the container stats sampler so
        /// both commands measure CPU utilization the same way.
        private static func sample(
            client: ContainerClient, containerId: String
        ) async throws -> ContainerStats.StatsSnapshot? {
            let containers = try await client.list(filters: ContainerListFilters(ids: [containerId]))
            return try await ContainerStats.collectStats(client: client, for: containers).first
        }

        /// The machine-readable payload, reported as a single-element array to match
        /// `container stats`.
        ///
        /// The sample is relabeled with the machine id: the backing container id is an
        /// implementation detail the caller did not ask about.
        static func reports(
            for snapshot: ContainerStats.StatsSnapshot?, machineId: String
        ) -> [ContainerStats.StatsReport] {
            guard let snapshot else {
                return []
            }
            return [
                report(
                    stats: snapshot.stats2,
                    cpuUtilization: snapshot.cpuUtilization,
                    machineId: machineId)
            ]
        }

        /// Relabels a sample with the machine id before encoding it.
        static func report(
            stats: ContainerResource.ContainerStats,
            cpuUtilization: Double?,
            machineId: String
        ) -> ContainerStats.StatsReport {
            var stats = stats
            stats.id = machineId
            return ContainerStats.StatsReport(stats: stats, cpuUtilization: cpuUtilization)
        }

        /// Renders the single-machine table, mirroring the columns of `container stats`.
        /// The header is always printed, even when there is no sample.
        static func statsTable(machineId: String, snapshot: ContainerStats.StatsSnapshot?) -> String {
            statsTable(
                machineId: machineId,
                stats: snapshot?.stats2,
                cpuUtilization: snapshot?.cpuUtilization)
        }

        static func statsTable(
            machineId: String,
            stats: ContainerResource.ContainerStats?,
            cpuUtilization: Double?
        ) -> String {
            let notAvailable = "--"
            var rows = [["Machine ID", "Cpu %", "Memory Usage", "Net Rx/Tx", "Block I/O", "Pids"]]

            if let stats {
                var row = [machineId]
                row.append(cpuUtilization.map { String(format: "%.2f%%", $0 * 100.0) } ?? notAvailable)

                let memUsage = stats.memoryUsageBytes.map { ContainerStats.formatBytes($0) } ?? notAvailable
                let memLimit = stats.memoryLimitBytes.map { ContainerStats.formatBytes($0) } ?? notAvailable
                row.append("\(memUsage) / \(memLimit)")

                let netRx = stats.networkRxBytes.map { ContainerStats.formatBytes($0) } ?? notAvailable
                let netTx = stats.networkTxBytes.map { ContainerStats.formatBytes($0) } ?? notAvailable
                row.append("\(netRx) / \(netTx)")

                let blockRead = stats.blockReadBytes.map { ContainerStats.formatBytes($0) } ?? notAvailable
                let blockWrite = stats.blockWriteBytes.map { ContainerStats.formatBytes($0) } ?? notAvailable
                row.append("\(blockRead) / \(blockWrite)")

                row.append(stats.numProcesses.map { "\($0)" } ?? notAvailable)

                rows.append(row)
            }

            return TableOutput(rows: rows).format()
        }
    }
}
