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
import ContainerPersistence
import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation
import Logging
import SystemPackage
import TerminalProgress

extension Application {
    public struct ImageLoad: AsyncLoggableCommand {
        public init() {}
        public static let configuration = CommandConfiguration(
            commandName: "load",
            abstract: "Load images from an OCI compatible tar archive"
        )

        @Option(
            name: .shortAndLong, help: "Path to the image tar archive", completion: .file(),
            transform: { str in
                FilePathOps.absolutePath(FilePath(str))
            })
        var input: FilePath?

        @Flag(name: .shortAndLong, help: "Load images even if the archive contains invalid files")
        public var force = false

        @OptionGroup
        public var logOptions: Flags.Logging

        public func run() async throws {
            let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tar")
            defer {
                try? FileManager.default.removeItem(at: tempFile)
            }

            // Read from stdin; otherwise read from the input file
            let resolvedPath: FilePath
            if let input {
                guard FileManager.default.fileExists(atPath: input.string) else {
                    log.error("file does not exist", metadata: ["path": "\(input)"])
                    Application.exit(withError: ArgumentParser.ExitCode(1))
                }
                resolvedPath = input
            } else {
                guard FileManager.default.createFile(atPath: tempFile.path(), contents: nil) else {
                    throw ContainerizationError(.internalError, message: "unable to create temporary file")
                }

                guard let fileHandle = try? FileHandle(forWritingTo: tempFile) else {
                    throw ContainerizationError(.internalError, message: "unable to open temporary file for writing")
                }

                let bufferSize = 4096
                while true {
                    let chunk = FileHandle.standardInput.readData(ofLength: bufferSize)
                    if chunk.isEmpty { break }
                    fileHandle.write(chunk)
                }
                try fileHandle.close()
                resolvedPath = FilePath(tempFile.path())
            }

            let containerSystemConfig = try await ClientHealthCheck.loadContainerSystemConfig()
            try await Self.load(from: resolvedPath, force: force, containerSystemConfig: containerSystemConfig, log: log)
        }

        static func load(
            from path: FilePath,
            force: Bool = false,
            containerSystemConfig: ContainerSystemConfig,
            log: Logger
        ) async throws {
            try checkInfraImages(in: path, containerSystemConfig: containerSystemConfig, log: log)

            let progressConfig = try ProgressConfig(
                showTasks: true,
                showItems: true,
                totalTasks: 2
            )
            let progress = ProgressBar(config: progressConfig)
            defer {
                progress.finish()
            }
            progress.start()

            progress.set(description: "Loading tar archive")
            let result = try await ClientImage.load(
                from: path.string,
                force: force)
            if !result.rejectedMembers.isEmpty {
                log.warning("archive contains invalid members", metadata: ["paths": "\(result.rejectedMembers)"])
            }

            let taskManager = ProgressTaskCoordinator()
            let unpackTask = await taskManager.startTask()
            progress.set(description: "Unpacking image")
            progress.set(itemsName: "entries")
            for image in result.images {
                try await image.unpack(platform: nil, progressUpdate: ProgressTaskCoordinator.handler(for: unpackTask, from: progress.handler))
            }
            await taskManager.finish()
            progress.finish()
            for image in result.images {
                print(image.reference)
            }
        }

        /// Refuses archives that would replace the image every container VM boots from,
        /// or the builder image. Debug builds allow it so `scripts/install-init.sh` can
        /// install a locally built init image for the integration tests.
        static func checkInfraImages(
            in path: FilePath,
            containerSystemConfig: ContainerSystemConfig,
            log: Logger
        ) throws {
            let names = try OCIImageArchive.imageNames(in: URL(filePath: path.string))
            let replaced = try Utility.infraImages(replacedBy: names, containerSystemConfig: containerSystemConfig)
            guard !replaced.isEmpty else {
                return
            }
            #if DEBUG
            log.warning("replacing container system image", metadata: ["images": "\(replaced)"])
            #else
            throw ContainerizationError(
                .invalidArgument,
                message: "cannot load archive: it would replace \(replaced.joined(separator: ", ")), which is reserved for container system images"
            )
            #endif
        }
    }
}
