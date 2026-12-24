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

/// Protocol for DNS resource records.
public protocol ResourceRecord: Sendable {
    /// The domain name this record applies to.
    var name: String { get }

    /// The record type.
    var type: ResourceRecordType { get }

    /// The record class.
    var recordClass: ResourceRecordClass { get }

    /// Time to live in seconds.
    var ttl: UInt32 { get }

    /// The size of the record data in bytes.
    var rdataSize: Int { get }

    /// Serialize this record into the buffer.
    func appendBuffer(_ buffer: inout [UInt8], offset: Int) throws -> Int
}

/// A host record (A or AAAA) containing an IP address.
public struct HostRecord<T: IPAddressProtocol>: ResourceRecord {
    public let name: String
    public let type: ResourceRecordType
    public let recordClass: ResourceRecordClass
    public let ttl: UInt32
    public let ip: T

    public init(
        name: String,
        ttl: UInt32 = 300,
        ip: T,
        recordClass: ResourceRecordClass = .internet
    ) {
        self.name = name
        self.type = T.recordType
        self.recordClass = recordClass
        self.ttl = ttl
        self.ip = ip
    }

    public var rdataSize: Int { T.size }

    public func appendBuffer(_ buffer: inout [UInt8], offset: Int) throws -> Int {
        let startOffset = offset
        var offset = offset

        // Write name
        let normalized = name.hasSuffix(".") ? String(name.dropLast()) : name
        let dnsName = try DNSName(labels: normalized.isEmpty ? [] : normalized.split(separator: ".", omittingEmptySubsequences: false).map(String.init))
        offset = try dnsName.appendBuffer(&buffer, offset: offset)

        // Write type (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt16.self, value: type.rawValue.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "HostRecord", field: "type")
        }
        offset = newOffset

        // Write class (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt16.self, value: recordClass.rawValue.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "HostRecord", field: "class")
        }
        offset = newOffset

        // Write TTL (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt32.self, value: ttl.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "HostRecord", field: "ttl")
        }
        offset = newOffset

        // Write rdlength (big-endian)
        let rdlength = UInt16(T.size)
        guard let newOffset = buffer.copyIn(as: UInt16.self, value: rdlength.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "HostRecord", field: "rdlength")
        }
        offset = newOffset

        // Write IP address bytes
        guard let newOffset = buffer.copyIn(buffer: ip.bytes, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "HostRecord", field: "rdata")
        }

        let expectedOffset = startOffset + dnsName.size + 10 + T.size
        guard newOffset == expectedOffset else {
            throw DNSBindError.unexpectedOffset(type: "HostRecord", expected: expectedOffset, actual: newOffset)
        }
        return newOffset
    }
}

/// A start of authority (SOA) record for a zone.
///
/// A negative answer carries this record so that a resolver knows how long it may cache the
/// answer (RFC 2308).
public struct SOARecord: ResourceRecord {
    // Only a secondary server reads the serial and the timers below, to decide when to copy the
    // zone. This zone has no secondary server, so they are fixed, commonly used values.
    private static let serial: UInt32 = 1
    private static let refresh: UInt32 = 7200
    private static let retry: UInt32 = 1800
    private static let expire: UInt32 = 86400

    public let name: String
    public let type: ResourceRecordType
    public let recordClass: ResourceRecordClass
    public let ttl: UInt32

    private let zone: DNSName
    private let mailbox: DNSName

    /// Creates the record for a zone.
    ///
    /// - Parameter zone: The name of the zone, which is also given as its primary name server.
    /// - Parameter ttl: The TTL of the record, and the value of its minimum field. A resolver
    ///   caches a negative answer for the lower of the two.
    /// - Throws: `DNSBindError.invalidName` if the mailbox name of the zone is too long.
    public init(zone: DNSName, ttl: UInt32) throws {
        self.name = zone.description
        self.type = .startOfAuthority
        self.recordClass = .internet
        self.ttl = ttl
        self.zone = zone
        self.mailbox = try DNSName(labels: ["hostmaster"] + zone.labels)
    }

    public var rdataSize: Int { zone.size + mailbox.size + 20 }

    public func appendBuffer(_ buffer: inout [UInt8], offset: Int) throws -> Int {
        let startOffset = offset

        // Write name
        var offset = try zone.appendBuffer(&buffer, offset: offset)

        // Write type (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt16.self, value: type.rawValue.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "SOARecord", field: "type")
        }
        offset = newOffset

        // Write class (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt16.self, value: recordClass.rawValue.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "SOARecord", field: "class")
        }
        offset = newOffset

        // Write TTL (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt32.self, value: ttl.bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "SOARecord", field: "ttl")
        }
        offset = newOffset

        // Write rdlength (big-endian)
        guard let newOffset = buffer.copyIn(as: UInt16.self, value: UInt16(rdataSize).bigEndian, offset: offset) else {
            throw DNSBindError.marshalFailure(type: "SOARecord", field: "rdlength")
        }
        offset = newOffset

        // Write the primary name server and the mailbox
        offset = try zone.appendBuffer(&buffer, offset: offset)
        offset = try mailbox.appendBuffer(&buffer, offset: offset)

        // Write serial, refresh, retry, expire and minimum (big-endian)
        for value in [Self.serial, Self.refresh, Self.retry, Self.expire, ttl] {
            guard let newOffset = buffer.copyIn(as: UInt32.self, value: value.bigEndian, offset: offset) else {
                throw DNSBindError.marshalFailure(type: "SOARecord", field: "rdata")
            }
            offset = newOffset
        }

        let expectedOffset = startOffset + zone.size + 10 + rdataSize
        guard offset == expectedOffset else {
            throw DNSBindError.unexpectedOffset(type: "SOARecord", expected: expectedOffset, actual: offset)
        }
        return offset
    }
}
