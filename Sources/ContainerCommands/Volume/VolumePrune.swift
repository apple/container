//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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
import Foundation

extension Application.VolumeCommand {
    public struct VolumePrune: AsyncLoggableCommand {
        public init() {}
        public static let configuration = CommandConfiguration(
            commandName: "prune",
            abstract: "Remove anonymous volumes with no container references")

        @OptionGroup
        public var logOptions: Flags.Logging

        @Flag(name: .shortAndLong, help: "Remove all unused volumes, not just anonymous ones")
        var all: Bool = false

        static func volumesToPrune(
            from allVolumes: [VolumeConfiguration],
            inUse volumesInUse: Set<String>,
            all: Bool
        ) -> [VolumeConfiguration] {
            allVolumes.filter { volume in
                !volumesInUse.contains(volume.name) && (all || volume.isAnonymous)
            }
        }

        public func run() async throws {
            let allVolumes = try await ClientVolume.list()

            // Find all volumes not used by any container
            let client = ContainerClient()
            let containers = try await client.list()
            var volumesInUse = Set<String>()
            for container in containers {
                for mount in container.configuration.mounts {
                    if mount.isVolume, let volumeName = mount.volumeName {
                        volumesInUse.insert(volumeName)
                    }
                }
            }

            let volumesToPrune = Self.volumesToPrune(
                from: allVolumes,
                inUse: volumesInUse,
                all: all
            )

            var prunedVolumes = [String]()
            var totalSize: UInt64 = 0
            var hadFailure = false

            for volume in volumesToPrune {
                do {
                    let actualSize = try await ClientVolume.volumeDiskUsage(name: volume.name)
                    try await ClientVolume.delete(name: volume.name)
                    totalSize += actualSize
                    prunedVolumes.append(volume.name)
                } catch {
                    hadFailure = true
                    log.error(
                        "failed to prune volume",
                        metadata: [
                            "id": "\(volume.name)",
                            "error": "\(error)",
                        ])
                }
            }

            for name in prunedVolumes {
                print(name)
            }

            let formatter = ByteCountFormatter()
            let freed = formatter.string(fromByteCount: Int64(totalSize))
            log.info("Reclaimed \(freed) in disk space")

            if hadFailure {
                throw ExitCode.failure
            }
        }
    }
}
