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
import ContainerizationArchive
import ContainerizationError
import ContainerizationOCI
import Foundation
import SystemPackage

enum OCIImageArchive {
    /// The annotations that name an image in an archive's top-level index.
    static let nameAnnotationKeys = [
        AnnotationKeys.openContainersImageName,
        AnnotationKeys.containerdImageName,
        AnnotationKeys.containerizationImageName,
    ]

    static func create(
        from rootfsArchive: URL,
        in temporaryDirectory: URL,
        reference: String,
        container: ContainerSnapshot,
        sourceImage: Image
    ) throws -> URL {
        let platform = container.configuration.platform
        let process = container.configuration.initProcess
        var labels = sourceImage.config?.labels ?? [:]
        labels.merge(container.configuration.labels) { _, containerValue in containerValue }
        let (entrypoint, cmd) = splitCommand([process.executable] + process.arguments, sourceEntrypoint: sourceImage.config?.entrypoint)
        let imageConfig = ImageConfig(
            user: process.user.description,
            env: process.environment,
            entrypoint: entrypoint,
            cmd: cmd,
            workingDir: process.workingDirectory,
            labels: labels,
            stopSignal: container.configuration.stopSignal
        )

        let layoutDirectory = temporaryDirectory.appendingPathComponent("oci-layout")
        let blobsDirectory = layoutDirectory.appendingPathComponent("blobs/sha256")
        try FileManager.default.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
        let contentWriter = try ContentWriter(for: blobsDirectory)

        var result = try contentWriter.create(from: rootfsArchive)
        let layerDescriptor = Descriptor(mediaType: MediaTypes.imageLayer, digest: result.digest.digestString, size: result.size)
        let created = ISO8601DateFormatter().string(from: Date())
        let config = Image(
            created: created,
            author: sourceImage.author,
            architecture: platform.architecture,
            os: platform.os,
            osVersion: sourceImage.osVersion,
            osFeatures: sourceImage.osFeatures,
            variant: platform.variant,
            config: imageConfig,
            rootfs: Rootfs(type: "layers", diffIDs: [layerDescriptor.digest]),
            history: [History(created: created, createdBy: "container commit")]
        )
        result = try contentWriter.create(from: config)
        let configDescriptor = Descriptor(mediaType: MediaTypes.imageConfig, digest: result.digest.digestString, size: result.size)

        let manifest = Manifest(config: configDescriptor, layers: [layerDescriptor])
        result = try contentWriter.create(from: manifest)
        var manifestDescriptor = Descriptor(mediaType: MediaTypes.imageManifest, digest: result.digest.digestString, size: result.size)
        manifestDescriptor.annotations = Dictionary(uniqueKeysWithValues: nameAnnotationKeys.map { ($0, reference) })
        manifestDescriptor.platform = platform

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        try encoder.encode(["imageLayoutVersion": "1.0.0"])
            .write(to: layoutDirectory.appendingPathComponent("oci-layout"), options: .atomic)
        try encoder.encode(Index(schemaVersion: 2, manifests: [manifestDescriptor]))
            .write(to: layoutDirectory.appendingPathComponent("index.json"), options: .atomic)

        let imageArchive = temporaryDirectory.appendingPathComponent("image.tar")
        let archiveWriter = try ArchiveWriter(format: .pax, filter: .none, file: imageArchive)
        try archiveWriter.archiveDirectory(layoutDirectory)
        try archiveWriter.finishEncoding()
        return imageArchive
    }

    /// Splits a container's command into the `Entrypoint` and `Cmd` of its committed image.
    ///
    /// The container configuration only has the merged command, so the split comes from the
    /// source image's entrypoint. An `--entrypoint` override is only detected when the source
    /// image has an entrypoint. Otherwise the override becomes the first word of `Cmd`.
    static func splitCommand(_ command: [String], sourceEntrypoint: [String]?) -> (entrypoint: [String]?, cmd: [String]?) {
        // A single empty string clears the image entrypoint.
        guard let sourceEntrypoint, !sourceEntrypoint.isEmpty, sourceEntrypoint != [""] else {
            return (nil, command)
        }
        // An `--entrypoint` override is always one word.
        let entrypoint = command.starts(with: sourceEntrypoint) ? sourceEntrypoint : Array(command.prefix(1))
        let cmd = Array(command.dropFirst(entrypoint.count))
        return (entrypoint, cmd.isEmpty ? nil : cmd)
    }
}

extension OCIImageArchive {
    /// Returns every image name declared in the archive's top-level index.
    static func imageNames(in archive: URL) throws -> [String] {
        try indexes(in: archive)
            .flatMap { $0.manifests }
            .flatMap { descriptor in nameAnnotationKeys.compactMap { descriptor.annotations?[$0] } }
    }

    /// Returns every top-level `index.json` in the archive, without extracting it.
    ///
    /// Extraction keeps the last entry for a duplicated path, so a caller that only
    /// looked at the first `index.json` could see a different index than the one that
    /// gets loaded. This returns all of them. Linked entries are rejected; the loader
    /// doesn't read a linked `index.json` either.
    static func indexes(in archive: URL) throws -> [ContainerizationOCI.Index] {
        let reader = try ArchiveReader(file: archive)
        var indexes: [ContainerizationOCI.Index] = []
        for (entry, dataReader) in reader.makeStreamingIterator() {
            guard let path = entry.path, let name = topLevelName(path) else {
                continue
            }
            guard name == "index.json" else {
                if name.compare("index.json", options: .caseInsensitive) == .orderedSame {
                    throw ContainerizationError(.invalidArgument, message: "archive contains \(name), a case variant of index.json")
                }
                continue
            }
            guard entry.fileType == .regular, entry.hardlink == nil, entry.symlinkTarget == nil else {
                throw ContainerizationError(.invalidArgument, message: "archive index.json must be a regular file")
            }
            let data = try readAll(dataReader)
            indexes.append(try JSONDecoder().decode(ContainerizationOCI.Index.self, from: data))
        }
        try reader.throwIfStreamFailed()
        return indexes
    }

    /// Returns the entry's name if it sits at the top level of the archive.
    private static func topLevelName(_ path: String) -> String? {
        let components = FilePath(path).components.filter { $0.kind != .currentDirectory }
        guard components.count == 1 else {
            return nil
        }
        return components.first?.string
    }

    private static func readAll(_ reader: ArchiveEntryReader) throws -> Data {
        // The loader refuses a larger index.json (LocalOCILayoutClient.readControlFile).
        let limit = LocalContent.maxDecodedSize
        var data = Data()
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while true {
            let count = reader.read(buffer, maxLength: bufferSize)
            if count == 0 {
                return data
            }
            guard count > 0 else {
                throw ContainerizationError(.invalidArgument, message: "failed to read archive index.json")
            }
            data.append(buffer, count: count)
            guard data.count <= limit else {
                throw ContainerizationError(.invalidArgument, message: "archive index.json exceeds \(limit) bytes")
            }
        }
    }
}
