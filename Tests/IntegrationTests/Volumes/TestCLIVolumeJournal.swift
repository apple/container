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

// Reads a named volume's ext4 superblock directly via dd/od, since the
// standard warmup images don't ship e2fsprogs (no dumpe2fs) and
// /proc/mounts doesn't expose the ext4 "data=" journal mode at all.
//
// Superblock layout (ext4(5)): the superblock starts at byte offset 1024 on
// the device. s_feature_compat is a little-endian u32 at superblock+92; bit
// 0x4 (EXT4_FEATURE_COMPAT_HAS_JOURNAL) indicates a journal exists. Only the
// journal bit's own byte (offset 92, the field's low byte) is read since the
// bit fits there. s_default_mount_opts is a little-endian u32 at
// superblock+256; bits 0x60 select data=journal/ordered/writeback, and again
// only the low byte (offset 256) is needed. Absolute device offsets are
// therefore 1024+92=1116 and 1024+256=1280.
@Suite
struct TestCLIVolumeJournal {
    private let alpine = WarmupImage.alpine320.rawValue

    private static let featureCompatOffset = 1116
    private static let defaultMountOptsOffset = 1280
    private static let hasJournalBit = 0x4
    private static let dataModeMask = 0x60
    private static let dataOrdered = 0x40
    private static let dataWriteback = 0x60
    private static let dataJournal = 0x20

    @Test func testVolumeHasOrderedJournalByDefault() async throws {
        try await withVolume(opts: []) { f, c in
            let superblock = try readSuperblock(f, c)
            #expect(
                superblock.featureCompat & Self.hasJournalBit != 0,
                "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL set on the volume superblock, got byte \(superblock.featureCompat)")
            #expect(
                superblock.defaultMountOpts & Self.dataModeMask == Self.dataOrdered,
                "expected data=ordered default mount option on the volume, got byte \(superblock.defaultMountOpts)")
        }
    }

    @Test func testVolumeWithJournalNoneHasNoJournal() async throws {
        try await withVolume(opts: ["journal=none"]) { f, c in
            let superblock = try readSuperblock(f, c)
            #expect(
                superblock.featureCompat & Self.hasJournalBit == 0,
                "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL to be clear on the volume superblock, got byte \(superblock.featureCompat)")
            #expect(
                superblock.defaultMountOpts & Self.dataModeMask == 0,
                "expected no data mode on the volume superblock, got byte \(superblock.defaultMountOpts)")
        }
    }

    @Test func testVolumeWithJournalWritebackUsesWritebackMode() async throws {
        try await withVolume(opts: ["journal=writeback"]) { f, c in
            let superblock = try readSuperblock(f, c)
            #expect(
                superblock.featureCompat & Self.hasJournalBit != 0,
                "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL set on the volume superblock, got byte \(superblock.featureCompat)")
            #expect(
                superblock.defaultMountOpts & Self.dataModeMask == Self.dataWriteback,
                "expected data=writeback default mount option on the volume, got byte \(superblock.defaultMountOpts)")
        }
    }

    @Test func testVolumeWithJournalDataUsesDataJournalingMode() async throws {
        try await withVolume(opts: ["journal=journal"]) { f, c in
            let superblock = try readSuperblock(f, c)
            #expect(
                superblock.featureCompat & Self.hasJournalBit != 0,
                "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL set on the volume superblock, got byte \(superblock.featureCompat)")
            #expect(
                superblock.defaultMountOpts & Self.dataModeMask == Self.dataJournal,
                "expected data=journal default mount option on the volume, got byte \(superblock.defaultMountOpts)")
        }
    }

    // MARK: - Helpers

    /// Creates a volume with the given driver options, runs a container that
    /// mounts it at /data, and hands the fixture and container name to `body`.
    private func withVolume(
        opts: [String],
        _ body: @escaping @Sendable (ContainerFixture, String) async throws -> Void
    ) async throws {
        try await ContainerFixture.with { f in
            let vol = "\(f.testID)-vol"
            let c = "\(f.testID)-c"
            f.addCleanup {
                try? f.doStop(c)
                try? f.doRemoveIfExists(c, force: true, ignoreFailure: true)
                f.doVolumeDeleteIfExists(vol)
            }

            try f.doVolumeCreate(vol, opts: opts)
            try await f.doLongRun(name: c, image: alpine, args: ["-v", "\(vol):/data"], autoRemove: false, waitUntilRunning: true)

            try await body(f, c)
        }
    }

    /// Reads the ext4 superblock of the volume mounted at /data.
    private func readSuperblock(_ f: ContainerFixture, _ container: String) throws -> (featureCompat: Int, defaultMountOpts: Int) {
        let device = try f.doExec(container, cmd: ["sh", "-c", "mount | awk '$3 == \"/data\" {print $1}'"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(!device.isEmpty, "could not determine the volume's backing device")

        let featureCompat = try readSuperblockByte(f, container, device, Self.featureCompatOffset)
        let defaultMountOpts = try readSuperblockByte(f, container, device, Self.defaultMountOptsOffset)
        return (featureCompat, defaultMountOpts)
    }

    private func readSuperblockByte(_ f: ContainerFixture, _ container: String, _ device: String, _ offset: Int) throws -> Int {
        let output = try f.doExec(container, cmd: ["sh", "-c", "dd if=\(device) bs=1 skip=\(offset) count=1 2>/dev/null | od -An -tu1"])
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return try #require(Int(trimmed), "unexpected od output reading offset \(offset) of \(device): \(output)")
    }
}
