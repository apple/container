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
import ContainerPlugin
import ContainerizationError
import Foundation
import SystemPackage
import TerminalProgress

extension Application {
    public struct ContainerExport: AsyncLoggableCommand {
        public init() {}
        public static var configuration: CommandConfiguration {
            CommandConfiguration(
                commandName: "export",
                abstract: "Export a container's filesystem as a tar archive",
            )
        }

        @OptionGroup
        public var logOptions: Flags.Logging

        @Option(
            name: .shortAndLong, help: "Pathname for the saved container filesystem (defaults to stdout)", completion: .file(),
            transform: {
                FilePath(FileManager.default.currentDirectoryPath).resolve($0, defaultPath: FilePath($0))
            })
        var output: FilePath?

        @Argument(help: "container ID")
        var id: String

        public func validate() throws {
            guard let output else {
                return
            }
            guard !output.isEmpty else {
                throw ContainerizationError(.invalidArgument, message: "output path must not be empty")
            }
            // Fail before the export runs, which can take a while for a large container.
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: output.string, isDirectory: &isDirectory), isDirectory.boolValue {
                throw Self.directoryError(output)
            }
        }

        public func run() async throws {
            let client = ContainerClient()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            let archive = tempDir.appendingPathComponent("archive.tar")
            try await client.export(id: id, archive: archive)

            if let output {
                try Self.replaceItem(at: output, with: FilePath(archive.path(percentEncoded: false)))
            } else {
                guard let fileHandle = try? FileHandle(forReadingFrom: archive) else {
                    throw ContainerizationError(.internalError, message: "unable to open archive for reading")
                }
                let bufferSize = 4096
                while true {
                    let chunk = fileHandle.readData(ofLength: bufferSize)
                    if chunk.isEmpty { break }
                    FileHandle.standardOutput.write(chunk)
                }
                try fileHandle.close()
            }
        }

        /// Moves `archive` over `path` with `rename`. An existing file is replaced in one step, a directory
        /// at `path` is an error instead of being deleted, and a failure leaves the old file where it was.
        static func replaceItem(at path: FilePath, with archive: FilePath) throws {
            if rename(archive.string, path.string) == 0 {
                return
            }
            let err = errno
            guard err == EXDEV else {
                throw renameError(path, err: err)
            }
            // The archive is in the temporary directory, which can be on another volume than `path`.
            // Move it next to the destination first, then rename within that directory.
            let name = path.lastComponent?.string ?? "archive"
            let staged = path.removingLastComponent().appending(".\(name).\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(atPath: staged.string) }
            try FileManager.default.moveItem(atPath: archive.string, toPath: staged.string)
            if rename(staged.string, path.string) != 0 {
                throw renameError(path, err: errno)
            }
        }

        private static func directoryError(_ path: FilePath) -> ContainerizationError {
            ContainerizationError(.invalidArgument, message: "output path '\(path)' is a directory, specify a file name instead")
        }

        private static func renameError(_ path: FilePath, err: Int32) -> ContainerizationError {
            if err == EISDIR {
                return directoryError(path)
            }
            return ContainerizationError(.internalError, message: "failed to write \(path): \(String(cString: strerror(err)))")
        }
    }
}
