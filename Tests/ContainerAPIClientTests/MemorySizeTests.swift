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

import ContainerPersistence
import Foundation
import Testing

struct MemorySizeTests {
    @Test(arguments: [
        ("1gb", "1gb"),
        ("2048MB", "2048mb"),
        ("512kb", "512kb"),
        ("1024b", "1024b"),
        ("4tb", "4tb"),
    ])
    func testFormattedOutput(input: String, expected: String) throws {
        let size = try MemorySize(input)
        #expect(size.formatted == expected)
    }

    @Test func testMeasurementValue() throws {
        let size = try MemorySize("2048mb")
        #expect(size.measurement.value == 2048)
        #expect(size.measurement.unit == .mebibytes)

        let sizeGB = try MemorySize("4gb")
        #expect(sizeGB.measurement.value == 4)
        #expect(sizeGB.measurement.unit == .gibibytes)
    }

    @Test func testDescription() throws {
        let size = try MemorySize("1gb")
        #expect(size.description == "1gb")
    }

    @Test func testEquality() throws {
        let a = try MemorySize("1gb")
        let b = try MemorySize("1gb")
        #expect(a == b)
    }

    @Test func testRoundTripEncoding() throws {
        let original = try MemorySize("2048mb")
        let encoder = JSONEncoder()
        let data = try encoder.encode(original)
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(MemorySize.self, from: data)
        #expect(original == decoded)
    }

    @Test(
        arguments: [
            ("1.5gb", "1536mb"),
            ("0.5tb", "512gb"),
            ("2.5kb", "2560b"),
        ] as [(String, String)])
    func testFractionalFormattedOutput(input: String, expected: String) throws {
        let size = try MemorySize(input)
        #expect(size.formatted == expected)
    }

    @Test(arguments: ["1gb", "2048mb", "1.5gb", "0.5tb"])
    func testRoundTripPreservesSize(input: String) throws {
        let original = try MemorySize(input)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MemorySize.self, from: data)
        #expect(decoded.toUInt64(unit: .bytes) == original.toUInt64(unit: .bytes))
    }

    @Test func testDecodingFromString() throws {
        let json = Data("\"512kb\"".utf8)
        let decoded = try JSONDecoder().decode(MemorySize.self, from: json)
        #expect(decoded.formatted == "512kb")
    }

    @Test func testInvalidInputThrows() throws {
        #expect(throws: (any Error).self) {
            _ = try MemorySize("notasize")
        }
    }

    @Test(
        arguments: [
            ("1gb", UInt64(1 * 1024 * 1024 * 1024)),
            ("2048mb", UInt64(2048 * 1024 * 1024)),
            ("512kb", UInt64(512 * 1024)),
            ("1024b", UInt64(1024)),
            ("4tb", UInt64(4) * 1024 * 1024 * 1024 * 1024),
        ] as [(String, UInt64)])
    func testToUInt64Bytes(input: String, expected: UInt64) throws {
        let size = try MemorySize(input)
        #expect(size.toUInt64(unit: .bytes) == expected)
    }

    @Test func testToUInt64SameUnit() throws {
        let size = try MemorySize("2048mb")
        #expect(size.toUInt64(unit: .mebibytes) == 2048)
    }

    // 8192p is 2^63 bytes, one more than an Int64 can hold.
    @Test(arguments: ["8192p", "16384p", "99999999999999999999999", "99999999999999999999999p"])
    func testOutOfRangeSizeThrows(input: String) {
        #expect {
            _ = try MemorySize(input)
        } throws: { error in
            String(describing: error).contains("out of range")
        }
    }

    // Byte counts above Int64.max but within UInt64.max: Int64.max + 1, UInt64.max, and 16383p.
    @Test(arguments: ["9223372036854775808", "18446744073709551615", "16383p"])
    func testSizeBetweenInt64MaxAndUInt64MaxThrows(input: String) {
        #expect {
            _ = try MemorySize(input)
        } throws: { error in
            String(describing: error).contains("out of range")
        }
    }

    @Test(arguments: ["-1", "-1g", "-0.5m", " -512kb", "-8192p"])
    func testNegativeSizeThrows(input: String) {
        #expect {
            _ = try MemorySize(input)
        } throws: { error in
            String(describing: error).contains("is negative")
        }
    }

    @Test(arguments: [("-0", "0b"), ("-0g", "0gb")])
    func testNegativeZeroIsZero(input: String, expected: String) throws {
        let size = try MemorySize(input)
        #expect(size.toUInt64(unit: .bytes) == 0)
        #expect(size.formatted == expected)
    }

    @Test func testLargestInRangeSize() throws {
        let size = try MemorySize("8191p")
        #expect(size.toUInt64(unit: .bytes) == UInt64(8191) << 50)
        #expect(size.formatted == "8191pb")
    }
}
