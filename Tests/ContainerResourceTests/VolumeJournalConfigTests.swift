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

import Foundation
import Testing

@testable import ContainerAPIService

struct VolumeJournalConfigTests {

    // MARK: - Valid mode-only inputs

    @Test("Parse ordered mode without size")
    func parseOrderedModeOnly() throws {
        let config = try VolumesService.parseJournalConfig("ordered")
        #expect(config?.defaultMode == .ordered)
        #expect(config?.size == nil)
    }

    @Test("Parse writeback mode without size")
    func parseWritebackModeOnly() throws {
        let config = try VolumesService.parseJournalConfig("writeback")
        #expect(config?.defaultMode == .writeback)
        #expect(config?.size == nil)
    }

    @Test("Parse journal mode without size")
    func parseJournalModeOnly() throws {
        let config = try VolumesService.parseJournalConfig("journal")
        #expect(config?.defaultMode == .journal)
        #expect(config?.size == nil)
    }

    // MARK: - Valid mode:size inputs

    @Test("Parse ordered mode with mebibyte size")
    func parseOrderedWithMebibyteSize() throws {
        let config = try VolumesService.parseJournalConfig("ordered:128m")
        #expect(config?.defaultMode == .ordered)
        #expect(config?.size == 128 * 1024 * 1024)
    }

    @Test("Parse writeback mode with gibibyte size")
    func parseWritebackWithGibibyteSize() throws {
        let config = try VolumesService.parseJournalConfig("writeback:1g")
        #expect(config?.defaultMode == .writeback)
        #expect(config?.size == 1024 * 1024 * 1024)
    }

    @Test("Parse journal mode with kibibyte size")
    func parseJournalWithKibibyteSize() throws {
        let config = try VolumesService.parseJournalConfig("journal:64m")
        #expect(config?.defaultMode == .journal)
        #expect(config?.size == 64 * 1024 * 1024)
    }

    // MARK: - Disabled journaling

    @Test("Parse 'none' disables journaling")
    func parseNoneModeDisablesJournal() throws {
        let config = try VolumesService.parseJournalConfig("none")
        #expect(config == nil)
    }

    @Test("Parse 'none' with a size throws")
    func parseNoneModeWithSizeThrows() {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.parseJournalConfig("none:64m")
        }
    }

    // MARK: - Default

    @Test("Default journal configuration is ordered")
    func defaultJournalConfigurationIsOrdered() {
        #expect(VolumesService.defaultJournalConfig.defaultMode == .ordered)
        #expect(VolumesService.defaultJournalConfig.size == nil)
    }

    // MARK: - Invalid mode

    @Test("Unrecognised mode throws")
    func parseUnrecognisedModeThrows() {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.parseJournalConfig("badmode")
        }
    }

    @Test("Empty string throws")
    func parseEmptyStringThrows() {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.parseJournalConfig("")
        }
    }

    // MARK: - Invalid size

    @Test("Non-numeric size throws")
    func parseInvalidSizeThrows() {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.parseJournalConfig("ordered:abc")
        }
    }

    @Test("Unknown size unit throws")
    func parseUnknownSizeUnitThrows() {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.parseJournalConfig("ordered:128x")
        }
    }

    @Test("Empty size throws")
    func parseEmptySizeThrows() {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.parseJournalConfig("ordered:")
        }
    }

    @Test("Oversized journal size throws instead of trapping")
    func parseOversizedJournalSizeThrows() {
        #expect {
            _ = try VolumesService.parseJournalConfig("ordered:99999999999999999999999")
        } throws: { error in
            String(describing: error).contains("invalid journal size")
        }
    }

    // MARK: - Byte counts (shared by the `size` and `journal` options)

    @Test(
        "Byte count converts units",
        arguments: [
            ("512", UInt64(512)),
            ("1k", UInt64(1024)),
            ("128m", UInt64(128 * 1024 * 1024)),
            ("1g", UInt64(1024 * 1024 * 1024)),
            ("16383p", UInt64(16383) << 50),
        ])
    func byteCountConvertsUnits(text: String, expected: UInt64) throws {
        #expect(try VolumesService.byteCount(text) == expected)
    }

    @Test(
        "Byte count rounds fractions down",
        arguments: [
            ("1.5", UInt64(1)),
            ("1.5k", UInt64(1536)),
            ("0.1g", UInt64(107_374_182)),
        ])
    func byteCountRoundsFractionsDown(text: String, expected: UInt64) throws {
        #expect(try VolumesService.byteCount(text) == expected)
    }

    // 16384p is exactly 2^64 bytes, one more than a UInt64 can hold.
    @Test(
        "Byte count rejects values a UInt64 can't hold",
        arguments: [
            "16384p",
            "99999999999999999999999",
            "99999999999999999999999p",
        ])
    func byteCountRejectsOversizedValues(text: String) {
        #expect {
            _ = try VolumesService.byteCount(text)
        } throws: { error in
            String(describing: error).contains("too large")
        }
    }

    @Test("Byte count rejects malformed sizes", arguments: ["", "abc", "-5m", "1e30", "64x"])
    func byteCountRejectsMalformedSizes(text: String) {
        #expect(throws: (any Error).self) {
            _ = try VolumesService.byteCount(text)
        }
    }
}
