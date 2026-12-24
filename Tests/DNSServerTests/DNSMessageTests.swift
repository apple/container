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
import Foundation
import Testing

@testable import DNSServer

@Suite("DNS Message Serialization")
struct DNSMessageTests {
    @Test("Serializing non-empty authorities succeeds and sets NSCOUNT")
    func serializeWithAuthorities() throws {
        let authority = HostRecord(
            name: "ns1.example.test.",
            ttl: 60,
            ip: try IPv4Address("127.0.0.1")
        )
        let message = Message(
            id: 1,
            type: .response,
            authorities: [authority]
        )

        let wire = try message.serialize()
        let decoded = try Message(deserialize: wire)
        #expect(decoded.id == 1)
        #expect(decoded.type == .response)
        #expect(decoded.returnCode == .noError)
        // NSCOUNT is bytes 8..<10 (big-endian)
        let nsCount = UInt16(wire[8]) << 8 | UInt16(wire[9])
        #expect(nsCount == 1)
        #expect(wire.count == Message.headerSize + (try authority.serializedSize()))
    }

    @Test("Serializing non-empty additional records succeeds and sets ARCOUNT")
    func serializeWithAdditional() throws {
        let additional = HostRecord(
            name: "ns1.example.test.",
            ttl: 60,
            ip: try IPv6Address("::1")
        )
        let message = Message(
            id: 2,
            type: .response,
            additional: [additional]
        )

        let wire = try message.serialize()
        let decoded = try Message(deserialize: wire)
        #expect(decoded.id == 2)
        // ARCOUNT is bytes 10..<12 (big-endian)
        let arCount = UInt16(wire[10]) << 8 | UInt16(wire[11])
        #expect(arCount == 1)
        #expect(wire.count == Message.headerSize + (try additional.serializedSize()))
    }

    @Test("Serializing answers, authorities, and additional together succeeds")
    func serializeAllSections() throws {
        let question = Question(name: "app.example.test.", type: .host)
        let answer = HostRecord(name: "app.example.test.", ttl: 300, ip: try IPv4Address("192.0.2.1"))
        let authority = HostRecord(name: "ns1.example.test.", ttl: 300, ip: try IPv4Address("192.0.2.2"))
        let additional = HostRecord(name: "ns1.example.test.", ttl: 300, ip: try IPv6Address("2001:db8::2"))

        let message = Message(
            id: 3,
            type: .response,
            questions: [question],
            answers: [answer],
            authorities: [authority],
            additional: [additional]
        )

        let wire = try message.serialize()
        let decoded = try Message(deserialize: wire)
        #expect(decoded.id == 3)
        #expect(decoded.questions.count == 1)
        #expect(decoded.questions[0].name == "app.example.test.")
        #expect((UInt16(wire[6]) << 8 | UInt16(wire[7])) == 1)  // ANCOUNT
        #expect((UInt16(wire[8]) << 8 | UInt16(wire[9])) == 1)  // NSCOUNT
        #expect((UInt16(wire[10]) << 8 | UInt16(wire[11])) == 1)  // ARCOUNT
    }

    @Test("Standard 4-bit return codes round-trip without corrupting header flags")
    func standardReturnCodesRoundTrip() throws {
        let codes: [ReturnCode] = [
            .noError, .formatError, .serverFailure, .nonExistentDomain,
            .notImplemented, .refused, .yxDomain, .yxRRSet,
            .nxRRSet, .notAuthoritative, .notZone, .dsoTypeNotImplemented,
        ]
        for code in codes {
            let message = Message(id: 42, type: .response, returnCode: code)
            let wire = try message.serialize()
            let flags = UInt16(wire[2]) << 8 | UInt16(wire[3])
            #expect((flags & 0x0070) == 0)
            let decoded = try Message(deserialize: wire)
            #expect(decoded.returnCode == code)
        }
    }

    @Test("Extended return codes (16-23) throw unsupportedValue instead of corrupting header flags")
    func extendedReturnCodesRejected() {
        let extendedCodes: [ReturnCode] = [
            .badSignature, .badKey, .badTime, .badMode,
            .badName, .badAlgorithm, .badTruncation, .badCookie,
        ]
        for code in extendedCodes {
            let message = Message(id: 42, type: .response, returnCode: code)
            #expect(throws: DNSBindError.self) {
                _ = try message.serialize()
            }
        }
    }
}
