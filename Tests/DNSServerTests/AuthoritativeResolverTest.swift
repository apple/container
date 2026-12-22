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

import ContainerizationExtras
import Testing

@testable import DNSServer

struct AuthoritativeResolverTest {
    /// The largest message that every client accepts over UDP (RFC 1035).
    private static let maxMessageSize = 512
    private static let ttl: UInt32 = 7

    /// Answers every query with a return code and no records.
    private struct EmptyHandler: DNSHandler {
        let returnCode: ReturnCode

        func answer(query: Message) async throws -> Message? {
            Message(id: query.id, type: .response, returnCode: returnCode, questions: query.questions, answers: [])
        }
    }

    /// Asks a resolver for the zone, which delegates to a handler that only knows the name `foo.`.
    private func answer(_ name: String, type: ResourceRecordType = .host, zone: String, handler: DNSHandler = FooHandler()) async throws -> Message? {
        let resolver = try AuthoritativeResolver(handler: handler, zone: DNSName(zone), ttl: Self.ttl)
        return try await resolver.answer(query: Message(id: 1, type: .query, questions: [Question(name: name, type: type)]))
    }

    private func label(_ character: Character, _ count: Int) -> String {
        String(repeating: character, count: count)
    }

    @Test func testAnswerInTheZoneIsAuthoritative() async throws {
        let response = try #require(try await answer("foo.", zone: "foo"))

        #expect(response.authoritativeAnswer)
        #expect(.noError == response.returnCode)
        #expect(1 == response.answers.count)
        #expect(response.authorities.isEmpty)
    }

    @Test func testUnknownNameIsNXDOMAINWithTheSOAOfTheZone() async throws {
        let response = try #require(try await answer("a.b.test.", zone: "test"))

        #expect(response.authoritativeAnswer)
        #expect(.nonExistentDomain == response.returnCode)
        #expect(1 == response.authorities.count)
        #expect("test." == response.authorities.first?.name)
        #expect(.startOfAuthority == response.authorities.first?.type)
        #expect(Self.ttl == response.authorities.first?.ttl)
    }

    @Test func testApexOfTheZoneIsNODATAForEveryRecordType() async throws {
        for type in [ResourceRecordType.host, .host6, .startOfAuthority, .text, .httpsBinding] {
            let response = try #require(try await answer("dev.example.com.", type: type, zone: "dev.example.com"))

            #expect(response.authoritativeAnswer, "aa for \(type)")
            #expect(.noError == response.returnCode, "return code for \(type)")
            #expect(response.answers.isEmpty, "answers for \(type)")
            #expect("dev.example.com." == response.authorities.first?.name, "SOA for \(type)")
        }
    }

    @Test func testNODATAOfTheDelegateCarriesTheSOA() async throws {
        let response = try #require(try await answer("svc.test.", zone: "test", handler: EmptyHandler(returnCode: .noError)))

        #expect(response.authoritativeAnswer)
        #expect(.noError == response.returnCode)
        #expect("test." == response.authorities.first?.name)
    }

    @Test func testNameOutsideTheZoneIsLeftToTheDelegate() async throws {
        // The delegate answers.
        let positive = try #require(try await answer("foo.", zone: "test"))
        #expect(!positive.authoritativeAnswer)
        #expect(1 == positive.answers.count)

        // The delegate does not answer. A name is in the zone by label, not by its last characters.
        for name in ["bar.", "nottest.", "web.nottest.", "example.com."] {
            #expect(try await answer(name, zone: "test") == nil)
        }

        // The apex of a longer zone is below its parent domain, which is not in the zone.
        #expect(try await answer("example.com.", zone: "dev.example.com") == nil)

        let negative = try #require(try await answer("bar.", zone: "test", handler: EmptyHandler(returnCode: .nonExistentDomain)))
        #expect(!negative.authoritativeAnswer)
        #expect(negative.authorities.isEmpty)
    }

    @Test func testOtherReturnCodesAreLeftAlone() async throws {
        for returnCode in [ReturnCode.notImplemented, .serverFailure] {
            let response = try #require(try await answer("web.test.", zone: "test", handler: EmptyHandler(returnCode: returnCode)))

            #expect(!response.authoritativeAnswer)
            #expect(returnCode == response.returnCode)
            #expect(response.authorities.isEmpty)
        }
    }

    @Test func testRootCannotBeTheZone() throws {
        #expect(throws: DNSBindError.self) {
            try AuthoritativeResolver(handler: FooHandler(), zone: DNSName(), ttl: Self.ttl)
        }
    }

    @Test func testLongestNameFitsWithTheSOAOfTheLongestZone() async throws {
        let zone = "\(label("y", 31)).\(label("z", 32))"
        // 255 bytes in a message, which is the longest name there is.
        let name = "\(label("a", 63)).\(label("b", 63)).\(label("c", 60)).\(zone)."

        let response = try #require(try await answer(name, zone: zone))

        #expect(.nonExistentDomain == response.returnCode)
        #expect(1 == response.authorities.count)
        #expect(try response.serialize().count <= Self.maxMessageSize)
    }

    @Test func testZoneTooLongForANegativeAnswerIsRejected() throws {
        // With one more character in the zone, the answer for the longest name does not fit.
        let zone = "\(label("y", 32)).\(label("z", 32))"

        #expect(throws: DNSBindError.self) {
            try AuthoritativeResolver(handler: FooHandler(), zone: DNSName(zone), ttl: Self.ttl)
        }
    }

    /// Sends a query through the handlers as the API server composes them, and decodes the
    /// response as a client does. Returns its header, and the bytes of the message.
    private func serve(_ name: String, type: ResourceRecordType = .host) async throws -> (header: Message, bytes: [UInt8]) {
        let hosts = try HostTableResolver(hosts4: ["web.test.": IPv4Address("1.2.3.4")])
        let zone = try AuthoritativeResolver(handler: hosts, zone: DNSName("test"), ttl: Self.ttl)
        let server = StandardQueryValidator(handler: CompositeResolver(handlers: [zone, NxDomainResolver()]))
        let query = Message(id: 1, type: .query, questions: [Question(name: name, type: type)])

        let data = try #require(try await server.answer(query: query)).serialize()

        return (try Message(deserialize: data), Array(data))
    }

    @Test func testServerAnswersForTheZoneAsItsAuthority() async throws {
        // NSCOUNT, the number of authority records, is bytes 8 and 9 of a message.
        let positive = try await serve("web.test.")
        #expect(positive.header.authoritativeAnswer)
        #expect(.noError == positive.header.returnCode)
        #expect([0, 0] == Array(positive.bytes[8..<10]))

        // A name with no IPv6 address, an unknown name and the zone itself.
        let negatives: [(String, ResourceRecordType, ReturnCode)] = [
            ("web.test.", .host6, .noError),
            ("other.test.", .host, .nonExistentDomain),
            ("test.", .host, .noError),
        ]
        for (name, type, returnCode) in negatives {
            let negative = try await serve(name, type: type)
            #expect(negative.header.authoritativeAnswer, "aa for \(name)")
            #expect(returnCode == negative.header.returnCode, "return code for \(name)")
            #expect([0, 1] == Array(negative.bytes[8..<10]), "SOA for \(name)")
            // The SOA record ends the message, and its minimum is its last field.
            #expect([0, 0, 0, UInt8(Self.ttl)] == Array(negative.bytes.suffix(4)), "SOA minimum for \(name)")
        }

        // A name outside the zone is left to the next handler.
        let outside = try await serve("other.example.")
        #expect(!outside.header.authoritativeAnswer)
        #expect(.nonExistentDomain == outside.header.returnCode)
        #expect([0, 0] == Array(outside.bytes[8..<10]))
    }
}
