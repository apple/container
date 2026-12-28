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
import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation
import SystemPackage

public struct RuntimeConfiguration: Codable, Sendable {
    static let runtimeConfigurationFilename = "runtime-configuration.json"

    public let path: URL
    // TODO: Remove runtime-specific fields (initialFilesystem, kernel, containerRootFilesystem).
    // These should be encoded into the opaque `runtimeData` field by the CLI.
    public let initialFilesystem: Filesystem
    public let kernel: Kernel
    public let containerConfiguration: ContainerConfiguration?
    public let containerRootFilesystem: Filesystem?
    public let options: ContainerCreateOptions?
    public let runtimeData: Data?

    public init(
        path: URL,
        initialFilesystem: Filesystem,
        kernel: Kernel,
        containerConfiguration: ContainerConfiguration? = nil,
        containerRootFilesystem: Filesystem? = nil,
        options: ContainerCreateOptions? = nil,
        runtimeData: Data? = nil
    ) {
        self.path = path
        self.initialFilesystem = initialFilesystem
        self.kernel = kernel
        self.containerConfiguration = containerConfiguration
        self.containerRootFilesystem = containerRootFilesystem
        self.options = options
        self.runtimeData = runtimeData
    }

    public var runtimeConfigurationPath: URL {
        self.path.appendingPathComponent(Self.runtimeConfigurationFilename)
    }

    /// Creates the bundle directory and writes the runtime configuration into it.
    ///
    /// The bundle directory must not exist yet, and the file is created exclusively. Anything already at
    /// either path, including a symbolic link, makes this throw and is never followed, so a link planted in
    /// the container state directory can't redirect the write to another file.
    ///
    /// The directory that holds the bundles is opened once by path and is the trust anchor. The bundle
    /// directory and the file are then created relative to descriptors, so there is no window in which a name
    /// is looked up again.
    public func writeRuntimeConfiguration() throws {
        let data = try JSONEncoder().encode(self)

        let bundle = FilePath(self.path.path)
        guard let name = bundle.lastComponent, name.kind == .regular, let fileName = FilePath.Component(Self.runtimeConfigurationFilename) else {
            throw ContainerizationError(.invalidArgument, message: "invalid bundle path \(self.path.path)")
        }

        let root = try FileDescriptor.open(bundle.removingLastComponent(), .readOnly, options: [.directory, .closeOnExec])
        defer { try? root.close() }

        do {
            // Private state: owner only, whatever the umask.
            try FileDescriptorOps.makeDirectory(root, name, permissions: .ownerReadWriteExecute)
        } catch FileDescriptorOps.Error.alreadyExists {
            throw ContainerizationError(.exists, message: "\(self.path.path) already exists; remove it if it is stale")
        }

        do {
            let directory = try FileDescriptorOps.openDirectory(root, name)
            defer { try? directory.close() }
            let file = try FileDescriptorOps.createFile(directory, fileName, permissions: .ownerReadWrite)
            defer { try? file.close() }
            try file.writeAll(data)
        } catch {
            // The directory is the one just created above, so remove it. Otherwise a retry would find it.
            try? FileDescriptorOps.unlinkRecursive(root, filename: name)
            throw error
        }
    }

    public static func readRuntimeConfiguration(from runtimeConfigurationPath: URL) throws -> RuntimeConfiguration {
        let configurationPath = runtimeConfigurationPath.appendingPathComponent(RuntimeConfiguration.runtimeConfigurationFilename)
        let data: Data
        do {
            data = try Data(contentsOf: configurationPath)
        } catch {
            throw ContainerizationError(
                .notFound,
                message: "runtime configuration file not found at path: \(configurationPath.path)"
            )
        }
        return try JSONDecoder().decode(RuntimeConfiguration.self, from: data)
    }
}
