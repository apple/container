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

import ContainerizationEXT4
import Foundation
import SystemPackage
import Testing

@testable import ContainerAPIService

/// Verifies that the journal configuration a volume is created with produces
/// the expected on-disk ext4 filesystem.
///
/// The containerization formatter distinguishes a filesystem with no journal
/// from a journaled filesystem with an unspecified mode by the optionality of
/// the journal configuration, so these tests pin down the difference that the
/// `journal=none` driver option depends on.
struct VolumeJournalFormatTests {
    // EXT4_FEATURE_COMPAT_HAS_JOURNAL, and the s_default_mount_opts bits that
    // select data=journal/ordered/writeback.
    private static let hasJournal: UInt32 = 0x4
    private static let dataModeMask: UInt32 = 0x60
    private static let dataOrdered: UInt32 = 0x40

    @Test("The default journal configuration formats an ordered journal")
    func defaultConfigurationFormatsOrderedJournal() throws {
        let superBlock = try formatAndReadSuperBlock(journal: VolumesService.defaultJournalConfig)

        #expect(
            superBlock.featureCompat & Self.hasJournal != 0,
            "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL to be set, got 0x\(String(superBlock.featureCompat, radix: 16))")
        #expect(
            superBlock.defaultMountOpts & Self.dataModeMask == Self.dataOrdered,
            "expected data=ordered, got 0x\(String(superBlock.defaultMountOpts, radix: 16))")
    }

    @Test("Journal mode 'none' formats a filesystem without a journal")
    func noneModeFormatsFilesystemWithoutJournal() throws {
        let journal = try VolumesService.parseJournalConfig("none")
        #expect(journal == nil)

        let superBlock = try formatAndReadSuperBlock(journal: journal)

        #expect(
            superBlock.featureCompat & Self.hasJournal == 0,
            "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL to be clear, got 0x\(String(superBlock.featureCompat, radix: 16))")
        #expect(
            superBlock.defaultMountOpts & Self.dataModeMask == 0,
            "expected no data mode, got 0x\(String(superBlock.defaultMountOpts, radix: 16))")
    }

    @Test("A journal configuration without a mode still creates a journal")
    func journalConfigurationWithoutModeStillCreatesJournal() throws {
        // This is why `journal=none` maps to the absence of a configuration
        // rather than to a configuration with a nil mode: a configuration
        // without a mode still gets a journal, and the kernel then applies
        // its own default (ordered) data mode.
        let superBlock = try formatAndReadSuperBlock(journal: EXT4.JournalConfig(defaultMode: nil))

        #expect(
            superBlock.featureCompat & Self.hasJournal != 0,
            "expected EXT4_FEATURE_COMPAT_HAS_JOURNAL to be set, got 0x\(String(superBlock.featureCompat, radix: 16))")
    }

    // MARK: - Helpers

    /// Formats an ext4 image with the given journal configuration and reads
    /// its superblock back.
    private func formatAndReadSuperBlock(journal: EXT4.JournalConfig?) throws -> EXT4.SuperBlock {
        let path = FilePath(
            FileManager.default.temporaryDirectory
                .appendingPathComponent("volume-journal-\(UUID().uuidString).img", isDirectory: false)
                .path)
        defer { try? FileManager.default.removeItem(atPath: path.string) }

        let formatter = try EXT4.Formatter(path, blockSize: 4096, minDiskSize: 64.mib(), journal: journal)
        try formatter.close()

        return try EXT4.EXT4Reader(blockDevice: path).superBlock
    }
}
