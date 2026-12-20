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
import ContainerResource
import Foundation
import Testing

@testable import ContainerCommands

@Suite("VolumePrune flag and selection tests")
struct VolumePruneTests {
    private func makeVolume(name: String, anonymous: Bool = false) -> VolumeConfiguration {
        let labels = anonymous ? [VolumeConfiguration.anonymousLabel: ""] : [:]
        return VolumeConfiguration(
            name: name,
            source: "/tmp/\(name)/volume.img",
            labels: labels
        )
    }

    // MARK: - Argument Parsing Tests

    @Test func defaultArguments() throws {
        let cmd = try Application.VolumeCommand.VolumePrune.parse([])
        #expect(cmd.all == false)
    }

    @Test func parseAllFlagLong() throws {
        let cmd = try Application.VolumeCommand.VolumePrune.parse(["--all"])
        #expect(cmd.all == true)
    }

    @Test func parseAllFlagShort() throws {
        let cmd = try Application.VolumeCommand.VolumePrune.parse(["-a"])
        #expect(cmd.all == true)
    }

    // MARK: - Selection Tests

    @Test func defaultPrunesOnlyUnreferencedAnonymousVolumes() {
        let namedUnused = makeVolume(name: "named-unused")
        let namedInUse = makeVolume(name: "named-in-use")
        let anonUnused = makeVolume(name: "00000000-0000-0000-0000-000000000001", anonymous: true)
        let anonInUse = makeVolume(name: "00000000-0000-0000-0000-000000000002", anonymous: true)

        let selected = Application.VolumeCommand.VolumePrune.volumesToPrune(
            from: [namedUnused, namedInUse, anonUnused, anonInUse],
            inUse: [namedInUse.name, anonInUse.name],
            all: false
        )

        #expect(selected.map(\.name) == [anonUnused.name])
    }

    @Test func allFlagPrunesAllUnreferencedVolumes() {
        let namedUnused = makeVolume(name: "named-unused")
        let namedInUse = makeVolume(name: "named-in-use")
        let anonUnused = makeVolume(name: "00000000-0000-0000-0000-000000000001", anonymous: true)
        let anonInUse = makeVolume(name: "00000000-0000-0000-0000-000000000002", anonymous: true)

        let selected = Application.VolumeCommand.VolumePrune.volumesToPrune(
            from: [namedUnused, namedInUse, anonUnused, anonInUse],
            inUse: [namedInUse.name, anonInUse.name],
            all: true
        )

        #expect(selected.map(\.name) == [namedUnused.name, anonUnused.name])
    }

    @Test func skipsAllVolumesWhenEveryVolumeIsInUse() {
        let namedInUse = makeVolume(name: "named-in-use")
        let anonInUse = makeVolume(name: "00000000-0000-0000-0000-000000000002", anonymous: true)
        let inUse: Set<String> = [namedInUse.name, anonInUse.name]

        #expect(
            Application.VolumeCommand.VolumePrune.volumesToPrune(
                from: [namedInUse, anonInUse],
                inUse: inUse,
                all: false
            ).isEmpty
        )
        #expect(
            Application.VolumeCommand.VolumePrune.volumesToPrune(
                from: [namedInUse, anonInUse],
                inUse: inUse,
                all: true
            ).isEmpty
        )
    }
}
