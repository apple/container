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

import ContainerTestSupport
import Foundation
import Testing

@Suite(.serialized)
struct TestCLIVolumesSerial {
    private let alpine = WarmupImage.alpine320.rawValue

    @Test func testVolumePruneNoVolumes() async throws {
        try await ContainerFixture.with { f in
            let result = try f.run(["volume", "prune"]).check()
            #expect(result.error.contains("Zero KB"), "should show no space reclaimed")
        }
    }

    @Test func testVolumePruneUnusedVolumes() async throws {
        try await ContainerFixture.with { f in
            let v1 = "\(f.testID)-vol1"
            let v2 = "\(f.testID)-vol2"
            f.addCleanup {
                f.doVolumeDeleteIfExists(v1)
                f.doVolumeDeleteIfExists(v2)
            }

            try f.doVolumeCreate(v1)
            try f.doVolumeCreate(v2)
            let list = try f.run(["volume", "list", "--quiet"]).check().output
            #expect(list.contains(v1) && list.contains(v2))

            let result = try f.run(["volume", "prune", "--all"]).check()
            #expect(result.output.contains(v1))
            #expect(result.output.contains(v2))
            #expect(result.error.contains("Reclaimed"))

            let listAfter = try f.run(["volume", "list", "--quiet"]).check().output
            #expect(!listAfter.contains(v1) && !listAfter.contains(v2))
        }
    }

    @Test func testVolumePruneAnonymousByDefault() async throws {
        try await ContainerFixture.with { f in
            let named = "\(f.testID)-named"
            let cInUse = "\(f.testID)-c-inuse"
            let cRemoved = "\(f.testID)-c-removed"
            try f.doPull(alpine)
            f.addCleanup {
                try? f.doStop(cInUse)
                try? f.doRemoveIfExists(cInUse, force: true, ignoreFailure: true)
                try? f.doStop(cRemoved)
                try? f.doRemoveIfExists(cRemoved, force: true, ignoreFailure: true)
                f.doVolumeDeleteIfExists(named)
            }

            try f.doVolumeCreate(named)

            try await f.doLongRun(name: cInUse, image: alpine, args: ["-v", "/data"], autoRemove: false, waitUntilRunning: true)
            let inUseAnonVolumes = try f.getContainerMountedVolumeNames(cInUse)
            try #require(inUseAnonVolumes.count == 1, "expected one anonymous volume on running container")
            let anonInUse = inUseAnonVolumes[0]
            f.addCleanup { f.doVolumeDeleteIfExists(anonInUse) }

            try await f.doLongRun(name: cRemoved, image: alpine, args: ["-v", "/data"], autoRemove: false, waitUntilRunning: true)
            let removedAnonVolumes = try f.getContainerMountedVolumeNames(cRemoved)
            try #require(removedAnonVolumes.count == 1, "expected one anonymous volume on stopped container")
            let anonUnused = removedAnonVolumes[0]
            f.addCleanup { f.doVolumeDeleteIfExists(anonUnused) }

            try f.doStop(cRemoved)
            try f.doRemove(cRemoved)

            let defaultResult = try f.run(["volume", "prune"]).check()
            #expect(defaultResult.output.contains(anonUnused))
            #expect(!(try f.volumeExists(anonUnused)), "unreferenced anonymous volume should be pruned by default")
            #expect(try f.volumeExists(anonInUse), "in-use anonymous volume should NOT be pruned")
            #expect(try f.volumeExists(named), "named volume should NOT be pruned without --all")

            let allResult = try f.run(["volume", "prune", "-a"]).check()
            #expect(allResult.output.contains(named))
            #expect(!(try f.volumeExists(named)), "named volume should be pruned with -a")
            #expect(try f.volumeExists(anonInUse), "in-use anonymous volume should NOT be pruned with -a")

            try f.doStop(cInUse)
            try? f.doRemoveIfExists(cInUse, force: true, ignoreFailure: true)
            f.doVolumeDeleteIfExists(anonInUse)
        }
    }

    @Test func testVolumePruneSkipsVolumeInUse() async throws {
        try await ContainerFixture.with { f in
            let vInUse = "\(f.testID)-inuse"
            let vUnused = "\(f.testID)-unused"
            let c = "\(f.testID)-c1"
            try f.doPull(alpine)
            let image = alpine
            f.addCleanup {
                try? f.doStop(c)
                try? f.doRemoveIfExists(c, force: true, ignoreFailure: true)
                f.doVolumeDeleteIfExists(vInUse)
                f.doVolumeDeleteIfExists(vUnused)
            }

            try f.doVolumeCreate(vInUse)
            try f.doVolumeCreate(vUnused)
            try await f.doLongRun(name: c, image: image, args: ["-v", "\(vInUse):/data"], autoRemove: false, waitUntilRunning: true)

            try f.run(["volume", "prune", "--all"]).check()

            let listAfter = try f.run(["volume", "list", "--quiet"]).check().output
            #expect(listAfter.contains(vInUse), "in-use volume should NOT be pruned")
            #expect(!listAfter.contains(vUnused), "unused volume should be pruned")

            try f.doStop(c)
            try? f.doRemoveIfExists(c, force: true, ignoreFailure: true)
            f.doVolumeDeleteIfExists(vInUse)
        }
    }

    @Test func testVolumePruneSkipsVolumeAttachedToStoppedContainer() async throws {
        try await ContainerFixture.with { f in
            let vol = "\(f.testID)-vol"
            let c = "\(f.testID)-c1"
            try f.doPull(alpine)
            let image = alpine
            f.addCleanup {
                try? f.doRemoveIfExists(c, force: true, ignoreFailure: true)
                f.doVolumeDeleteIfExists(vol)
            }

            try f.doVolumeCreate(vol)
            try f.doCreate(name: c, image: image, volumes: ["\(vol):/data"])
            try await Task.sleep(for: .seconds(1))

            try f.run(["volume", "prune", "--all"]).check()
            #expect(try f.volumeExists(vol), "volume attached to stopped container should NOT be pruned")

            try? f.doRemoveIfExists(c, force: true, ignoreFailure: true)
            try f.run(["volume", "prune", "--all"]).check()
            #expect(!(try f.volumeExists(vol)), "volume should be pruned after container is deleted")
        }
    }

}
