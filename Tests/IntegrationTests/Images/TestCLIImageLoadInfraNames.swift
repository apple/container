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
import ContainerizationArchive
import ContainerizationOCI
import Foundation
import SystemPackage
import Testing

/// `image load` refuses archives that would replace the configured init or builder image by
/// reading the name annotations in `OCIImageArchive.nameAnnotationKeys` itself. These tests
/// fail if the image store stops naming a loaded image from one of those keys, for example
/// after a containerization update.
@Suite
struct TestCLIImageLoadInfraNames {
    private var hostArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "amd64"
        #endif
    }

    /// Makes an archive of a warmup image whose top-level index names it `reference` under the
    /// given annotation keys only.
    private func makeArchive(_ f: ContainerFixture, reference: String, keys: [String]) throws -> FilePath {
        let source = try f.copyWarmupImage(.alpine320)
        let base = f.testDir.appending("base-\(UUID().uuidString).tar")
        try f.run(["image", "save", "--platform", "linux/\(hostArchitecture)", "--output", base.string, source]).check()

        let layout = f.testDir.appending("layout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: layout.string, withIntermediateDirectories: true)
        let rejected = try ArchiveReader(file: URL(filePath: base.string)).extractContents(to: URL(filePath: layout.string))
        #expect(rejected.isEmpty, "unexpected rejected members \(rejected)")

        let indexFile = URL(filePath: layout.appending("index.json").string)
        var index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexFile))
        let saved = try #require(index.manifests.first, "the saved archive has no image")
        var annotations = saved.annotations ?? [:]
        for key in [AnnotationKeys.containerizationImageName, AnnotationKeys.containerdImageName, AnnotationKeys.openContainersImageName] {
            annotations[key] = keys.contains(key) ? reference : nil
        }
        index.manifests = [Descriptor(mediaType: saved.mediaType, digest: saved.digest, size: saved.size, annotations: annotations)]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        try encoder.encode(index).write(to: indexFile)

        let archive = f.testDir.appending("named-\(UUID().uuidString).tar")
        let writer = try ArchiveWriter(format: .pax, filter: .none, file: URL(filePath: archive.string))
        try writer.archiveDirectory(URL(filePath: layout.string))
        try writer.finishEncoding()
        return archive
    }

    @Test(arguments: [
        [AnnotationKeys.containerizationImageName],
        [AnnotationKeys.containerdImageName],
        [AnnotationKeys.openContainersImageName],
    ])
    func testStoreNamesImageFromKey(keys: [String]) async throws {
        try await ContainerFixture.with { f in
            let reference = "registry.local/\(f.testID)/infra-name:latest"
            let archive = try makeArchive(f, reference: reference, keys: keys)
            f.addCleanup { try? f.doRemoveImages([reference]) }

            try f.run(["image", "load", "--input", archive.string]).check("loading the archive failed")
            #expect(try f.isImagePresent(reference), "the store did not name the image from \(keys)")
        }
    }
}
