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
import ContainerizationError
import Foundation

extension Application {
    public struct ContainerPrune: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "prune",
            abstract: "Remove all stopped containers"
        )

        @Flag(name: .shortAndLong, help: "Do not prompt for confirmation")
        var force = false

        @OptionGroup
        public var logOptions: Flags.Logging

        public func run() async throws {
            let client = ContainerClient()
            let containersToPrune = try await client.list().filter { $0.status == .stopped }

            if containersToPrune.isEmpty {
                print("No stopped containers to remove")
                return
            }

            if !force {
                print("WARNING! This will remove all stopped containers.")
                print("Are you sure you want to continue? [y/N] ", terminator: "")
                guard let response = readLine()?.lowercased(), response == "y" || response == "yes" else {
                    print("Cancelled")
                    return
                }
            }

            var prunedContainerIds = [String]()
            var totalSize: UInt64 = 0

            for container in containersToPrune {
                do {
                    let actualSize = try await client.diskUsage(id: container.id)
                    totalSize += actualSize
                    try await client.delete(id: container.id)
                    prunedContainerIds.append(container.id)
                } catch {
                    log.error("Failed to prune container \(container.id): \(error)")
                }
            }

            let formatter = ByteCountFormatter()
            let freed = formatter.string(fromByteCount: Int64(totalSize))

            for name in prunedContainerIds {
                print(name)
            }
            print("Reclaimed \(freed) in disk space")
        }
    }
}
