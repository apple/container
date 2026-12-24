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

/// Answers as the authoritative server of one zone.
///
/// The delegate handler resolves the names. A query for a name outside the zone goes to the
/// delegate, and its response is returned as is. Inside the zone:
///
/// - A NOERROR or NXDOMAIN response sets the `aa` flag.
/// - A name that the delegate does not answer is NXDOMAIN. The apex of the zone always exists,
///   so it is NODATA instead.
/// - A negative answer carries the SOA record of the zone, which tells a resolver how long it
///   may cache the answer (RFC 2308).
///
/// The name of the zone has at most 64 characters, so that a negative answer always fits in a
/// UDP message.
public struct AuthoritativeResolver: DNSHandler {
    /// The largest message that every client accepts over UDP (RFC 1035).
    private static let maxMessageSize = 512
    /// The longest name in a message.
    private static let maxNameSize = 255

    private let handler: DNSHandler
    private let soa: SOARecord

    /// Create the handler.
    /// - Parameter handler: the handler that resolves the names of the zone
    /// - Parameter zone: the name of the zone
    /// - Parameter ttl: how long a resolver may cache a negative answer, in seconds
    /// - Throws: `DNSBindError.invalidName` if the zone is the root, or if its name is too long
    ///   for a negative answer to fit in a UDP message.
    public init(handler: DNSHandler, zone: DNSName, ttl: UInt32) throws {
        // Every name is below the root, and this server does not answer for all of them.
        guard !zone.labels.isEmpty else {
            throw DNSBindError.invalidName("the root cannot be the zone")
        }
        let soa = try SOARecord(zone: zone, ttl: ttl)
        // Names are not compressed, so the record must fit after the longest question.
        // header + question (name, type, class) + record (name, type, class, ttl, rdlen, rdata)
        let largestAnswer = Message.headerSize + Self.maxNameSize + 4 + zone.size + 10 + soa.rdataSize
        guard largestAnswer <= Self.maxMessageSize else {
            throw DNSBindError.invalidName("the zone is too long for a negative answer of \(Self.maxMessageSize) bytes")
        }
        self.handler = handler
        self.soa = soa
    }

    public func answer(query: Message) async throws -> Message? {
        guard let name = query.questions.first?.name, name == soa.name || name.hasSuffix("." + soa.name) else {
            return try await handler.answer(query: query)
        }

        var response =
            try await handler.answer(query: query)
            ?? Message(
                id: query.id,
                type: .response,
                returnCode: name == soa.name ? .noError : .nonExistentDomain,
                questions: query.questions,
                answers: []
            )
        guard response.returnCode == .noError || response.returnCode == .nonExistentDomain else {
            return response
        }

        response.authoritativeAnswer = true
        if response.answers.isEmpty {
            response.authorities = [soa]
        }
        return response
    }
}
