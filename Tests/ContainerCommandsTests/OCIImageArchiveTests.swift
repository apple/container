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

import ContainerizationArchive
import ContainerizationError
import ContainerizationOCI
import Foundation
import Testing

@testable import ContainerCommands

struct OCIImageArchiveTests {
    private enum Member {
        case file(String, Data)
        case symlink(String, target: String)
    }

    private func indexData(name: String) throws -> Data {
        var descriptor = Descriptor(
            mediaType: MediaTypes.imageManifest,
            digest: "sha256:" + String(repeating: "a", count: 64),
            size: 1
        )
        descriptor.annotations = [AnnotationKeys.containerizationImageName: name]
        return try JSONEncoder().encode(Index(schemaVersion: 2, manifests: [descriptor]))
    }

    private func withArchive(_ members: [Member], _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("test-oci-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let archive = directory.appendingPathComponent("image.tar")
        let writer = try ArchiveWriter(format: .pax, filter: .none, file: archive)
        for member in members {
            let entry = WriteEntry()
            entry.permissions = 0o644
            switch member {
            case .file(let path, let data):
                entry.path = path
                entry.fileType = .regular
                entry.size = Int64(data.count)
                try writer.writeEntry(entry: entry, data: data)
            case .symlink(let path, let target):
                entry.path = path
                entry.fileType = .symbolicLink
                entry.symlinkTarget = target
                entry.size = 0
                try writer.writeEntry(entry: entry, data: Data())
            }
        }
        try writer.finishEncoding()
        try body(archive)
    }

    private func names(_ indexes: [ContainerizationOCI.Index]) -> [String] {
        indexes.flatMap { $0.manifests.compactMap { $0.annotations?[AnnotationKeys.containerizationImageName] } }
    }

    private struct SplitCase {
        let command: [String]
        let sourceEntrypoint: [String]?
        let entrypoint: [String]?
        let cmd: [String]?
    }

    @Test(arguments: [
        // The source image has no entrypoint.
        SplitCase(command: ["sleep", "300"], sourceEntrypoint: nil, entrypoint: nil, cmd: ["sleep", "300"]),
        SplitCase(command: ["/bin/sh"], sourceEntrypoint: [], entrypoint: nil, cmd: ["/bin/sh"]),
        SplitCase(command: ["/bin/sh"], sourceEntrypoint: [""], entrypoint: nil, cmd: ["/bin/sh"]),
        // The container uses the source image's entrypoint.
        SplitCase(command: ["/entry.sh", "curl"], sourceEntrypoint: ["/entry.sh"], entrypoint: ["/entry.sh"], cmd: ["curl"]),
        SplitCase(command: ["python", "app.py", "-v"], sourceEntrypoint: ["python", "app.py"], entrypoint: ["python", "app.py"], cmd: ["-v"]),
        SplitCase(command: ["/entry.sh"], sourceEntrypoint: ["/entry.sh"], entrypoint: ["/entry.sh"], cmd: nil),
        // The container overrides the source image's entrypoint.
        SplitCase(command: ["sleep", "300"], sourceEntrypoint: ["/entry.sh"], entrypoint: ["sleep"], cmd: ["300"]),
        SplitCase(command: ["python"], sourceEntrypoint: ["python", "app.py"], entrypoint: ["python"], cmd: nil),
    ])
    private func splitsCommand(testCase: SplitCase) {
        let (entrypoint, cmd) = OCIImageArchive.splitCommand(testCase.command, sourceEntrypoint: testCase.sourceEntrypoint)
        #expect(entrypoint == testCase.entrypoint)
        #expect(cmd == testCase.cmd)
    }

    @Test(arguments: ["index.json", "./index.json", "/index.json"])
    func readsTopLevelIndex(path: String) throws {
        try withArchive([.file("oci-layout", Data("{}".utf8)), .file(path, try indexData(name: "a:1"))]) { archive in
            let indexes = try OCIImageArchive.indexes(in: archive)
            #expect(names(indexes) == ["a:1"])
        }
    }

    @Test
    func returnsEveryDuplicateIndex() throws {
        try withArchive([
            .file("index.json", try indexData(name: "first:1")),
            .file("./index.json", try indexData(name: "last:1")),
        ]) { archive in
            let indexes = try OCIImageArchive.indexes(in: archive)
            #expect(names(indexes) == ["first:1", "last:1"])
        }
    }

    @Test
    func ignoresNestedIndexFiles() throws {
        try withArchive([.file("blobs/index.json", try indexData(name: "nested:1"))]) { archive in
            let indexes = try OCIImageArchive.indexes(in: archive)
            #expect(indexes.isEmpty)
        }
    }

    @Test(arguments: ["INDEX.JSON", "./Index.Json", "index.j\u{017F}on"])
    func rejectsCaseVariantOfIndex(name: String) throws {
        try withArchive([
            .file("index.json", try indexData(name: "visible:1")),
            .file(name, try indexData(name: "hidden:1")),
        ]) { archive in
            #expect(throws: ContainerizationError.self) {
                try OCIImageArchive.indexes(in: archive)
            }
        }
    }

    @Test
    func ignoresNestedCaseVariants() throws {
        try withArchive([
            .file("index.json", try indexData(name: "a:1")),
            .file("blobs/INDEX.JSON", Data("{}".utf8)),
        ]) { archive in
            let indexes = try OCIImageArchive.indexes(in: archive)
            #expect(names(indexes) == ["a:1"])
        }
    }

    @Test
    func rejectsSymlinkedIndex() throws {
        try withArchive([
            .file("blobs/sha256/x", try indexData(name: "hidden:1")),
            .symlink("index.json", target: "blobs/sha256/x"),
        ]) { archive in
            #expect(throws: ContainerizationError.self) {
                try OCIImageArchive.indexes(in: archive)
            }
        }
    }

    @Test
    func rejectsIndexLargerThanLoaderLimit() throws {
        let oversized = Data(repeating: UInt8(ascii: " "), count: LocalContent.maxDecodedSize + 1)
        try withArchive([.file("index.json", oversized)]) { archive in
            #expect(throws: ContainerizationError.self) {
                try OCIImageArchive.indexes(in: archive)
            }
        }
    }

    @Test
    func rejectsInvalidIndexJSON() throws {
        try withArchive([.file("index.json", Data("not json".utf8))]) { archive in
            #expect(throws: (any Error).self) {
                try OCIImageArchive.indexes(in: archive)
            }
        }
    }

    @Test
    func imageNamesReadsEveryNameKey() throws {
        var descriptor = Descriptor(
            mediaType: MediaTypes.imageManifest,
            digest: "sha256:" + String(repeating: "a", count: 64),
            size: 1
        )
        descriptor.annotations = [
            AnnotationKeys.openContainersImageName: "oci:1",
            AnnotationKeys.containerdImageName: "containerd:1",
            AnnotationKeys.containerizationImageName: "containerization:1",
            "org.opencontainers.image.created": "2026-01-01T00:00:00Z",
        ]
        let data = try JSONEncoder().encode(Index(schemaVersion: 2, manifests: [descriptor]))
        try withArchive([.file("index.json", data)]) { archive in
            let names = try OCIImageArchive.imageNames(in: archive)
            #expect(Set(names) == ["oci:1", "containerd:1", "containerization:1"])
        }
    }
}
