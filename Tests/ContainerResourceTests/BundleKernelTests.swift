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

import Containerization
import ContainerizationError
import Foundation
import Testing

@testable import ContainerResource

struct BundleKernelTests {
    private static let kernelContents = Data("kernel image".utf8)

    /// Creates a directory holding a kernel file and an initial filesystem, and removes it afterwards.
    private func withFixture(_ body: (_ directory: URL, _ kernel: URL, _ initfs: Filesystem) throws -> Void) throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("bundle-kernel-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }

        let kernel = directory.appendingPathComponent("linux-6.18.16")
        try Self.kernelContents.write(to: kernel)

        let initfsFile = directory.appendingPathComponent("init.ext4")
        try Data("initfs".utf8).write(to: initfsFile)
        let initfs = Filesystem.block(format: "ext4", source: initfsFile.path, destination: "/", options: [])

        try body(directory, kernel, initfs)
    }

    private func createBundle(in directory: URL, kernel: URL, initfs: Filesystem) throws -> ContainerResource.Bundle {
        try ContainerResource.Bundle.create(
            path: directory.appendingPathComponent("bundle", isDirectory: true),
            initialFilesystem: initfs,
            kernel: Kernel(path: kernel, platform: .linuxArm)
        )
    }

    private func expectPlainCopy(of bundle: ContainerResource.Bundle) throws {
        let copy = bundle.path.appendingPathComponent("kernel.bin")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: copy.path)) == nil, "the bundle's kernel must be a file, not a link")
        #expect(try Data(contentsOf: copy) == Self.kernelContents)
        #expect(try bundle.kernel.path.lastPathComponent == "kernel.bin")
    }

    @Test
    func copiesARegularKernelFile() throws {
        try withFixture { directory, kernel, initfs in
            try expectPlainCopy(of: createBundle(in: directory, kernel: kernel, initfs: initfs))
        }
    }

    /// `ln -s linux-6.18.16 linux`: a link whose target is relative to the link's own directory. Copied as a link,
    /// it would point at a file that is not in the bundle.
    @Test
    func copiesTheFileARelativeSymlinkPointsTo() throws {
        try withFixture { directory, kernel, initfs in
            let link = directory.appendingPathComponent("linux")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: kernel.lastPathComponent)

            try expectPlainCopy(of: createBundle(in: directory, kernel: link, initfs: initfs))
        }
    }

    @Test
    func copiesTheFileAnAbsoluteSymlinkPointsTo() throws {
        try withFixture { directory, kernel, initfs in
            let link = directory.appendingPathComponent("linux")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: kernel.path)

            try expectPlainCopy(of: createBundle(in: directory, kernel: link, initfs: initfs))
        }
    }

    @Test
    func copiesTheFileAChainOfSymlinksPointsTo() throws {
        try withFixture { directory, kernel, initfs in
            let inner = directory.appendingPathComponent("inner")
            try FileManager.default.createSymbolicLink(atPath: inner.path, withDestinationPath: kernel.lastPathComponent)
            let outer = directory.appendingPathComponent("outer")
            try FileManager.default.createSymbolicLink(atPath: outer.path, withDestinationPath: inner.lastPathComponent)

            try expectPlainCopy(of: createBundle(in: directory, kernel: outer, initfs: initfs))
        }
    }

    @Test
    func rejectsASymlinkWhoseTargetIsMissing() throws {
        try withFixture { directory, kernel, initfs in
            let link = directory.appendingPathComponent("linux")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "no-such-kernel")

            #expect {
                _ = try createBundle(in: directory, kernel: link, initfs: initfs)
            } throws: { error in
                (error as? ContainerizationError)?.code == .notFound
            }
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("bundle").path), "no bundle is left behind")
        }
    }

    @Test
    func rejectsADirectory() throws {
        try withFixture { directory, _, initfs in
            let notAKernel = directory.appendingPathComponent("kernels", isDirectory: true)
            try FileManager.default.createDirectory(at: notAKernel, withIntermediateDirectories: true)
            try Data("another file".utf8).write(to: notAKernel.appendingPathComponent("file"))

            #expect {
                _ = try createBundle(in: directory, kernel: notAKernel, initfs: initfs)
            } throws: { error in
                (error as? ContainerizationError)?.code == .invalidArgument
            }
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("bundle").path), "no bundle is left behind")
        }
    }
}
