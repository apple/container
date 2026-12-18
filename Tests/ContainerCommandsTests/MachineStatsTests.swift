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
import Foundation
import Testing

@testable import ContainerCommands

private func makeStats(
    id: String = "my-machine-4c616f",
    memoryUsageBytes: UInt64? = 512 * 1024 * 1024,
    memoryLimitBytes: UInt64? = 2 * 1024 * 1024 * 1024,
    cpuUsageUsec: UInt64? = 2_000_000,
    networkRxBytes: UInt64? = 1024,
    networkTxBytes: UInt64? = 2048,
    blockReadBytes: UInt64? = 4096,
    blockWriteBytes: UInt64? = 0,
    numProcesses: UInt64? = 7
) -> ContainerResource.ContainerStats {
    ContainerResource.ContainerStats(
        id: id,
        memoryUsageBytes: memoryUsageBytes,
        memoryLimitBytes: memoryLimitBytes,
        cpuUsageUsec: cpuUsageUsec,
        networkRxBytes: networkRxBytes,
        networkTxBytes: networkTxBytes,
        blockReadBytes: blockReadBytes,
        blockWriteBytes: blockWriteBytes,
        numProcesses: numProcesses)
}

struct MachineStatsReportTests {
    @Test
    func reportIsLabeledWithTheMachineIdNotTheBackingContainerId() throws {
        let report = Application.MachineStats.report(
            stats: makeStats(id: "my-machine-4c616f"),
            cpuUtilization: 0.5,
            machineId: "my-machine")

        let data = try JSONEncoder().encode(report)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["id"] as? String == "my-machine")
        #expect(json["cpuUtilization"] as? Double == 0.5)
        #expect(json["numProcesses"] as? UInt64 == 7)
    }

    @Test
    func reportOmitsCpuUtilizationWhenUnavailable() throws {
        let report = Application.MachineStats.report(
            stats: makeStats(), cpuUtilization: nil, machineId: "my-machine")

        let data = try JSONEncoder().encode(report)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["cpuUtilization"] == nil)
    }
}

struct MachineStatsTableTests {
    @Test
    func headerUsesMachineIdAndIsPrintedWithoutASample() {
        let table = Application.MachineStats.statsTable(
            machineId: "my-machine", stats: nil, cpuUtilization: nil)

        #expect(table.contains("Machine ID"))
        #expect(table.contains("Cpu %"))
        #expect(table.contains("Memory Usage"))
        // Header only: no data row.
        #expect(table.split(separator: "\n").count == 1)
    }

    @Test
    func rowShowsTheMachineIdAndFormattedMetrics() {
        let table = Application.MachineStats.statsTable(
            machineId: "my-machine",
            stats: makeStats(id: "my-machine-4c616f"),
            cpuUtilization: 1.25)

        // The backing container id is an implementation detail and must not leak.
        #expect(table.contains("my-machine"))
        #expect(!table.contains("my-machine-4c616f"))
        #expect(table.contains("125.00%"))
        #expect(table.contains("512.00 MiB / 2.00 GiB"))
        #expect(table.contains("1.00 KiB / 2.00 KiB"))
        #expect(table.split(separator: "\n").count == 2)
    }

    @Test
    func missingMetricsRenderAsDashes() {
        let stats = makeStats(
            memoryUsageBytes: nil, memoryLimitBytes: nil, networkRxBytes: nil,
            networkTxBytes: nil, blockReadBytes: nil, blockWriteBytes: nil, numProcesses: nil)
        let table = Application.MachineStats.statsTable(
            machineId: "my-machine", stats: stats, cpuUtilization: nil)

        #expect(table.contains("--"))
    }
}
