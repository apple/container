//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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

struct DNSServerResponseTest {
    @Test func testReturnCodesArePreserved() async throws {
        let table = try HostTableResolver(hosts4: ["foo.": IPv4Address("1.2.3.4")])
        let resolver = CompositeResolver(handlers: [table, NxDomainResolver()])
        let server = DNSServer(handler: StandardQueryValidator(handler: resolver))

        let cases: [(Message, ReturnCode)] = [
            (Message(questions: [Question(name: "foo.", type: .host)]), .noError),
            (Message(questions: [Question(name: "foo.", type: .text)]), .noError),
            (Message(questions: [Question(name: "bar.", type: .host6)]), .nonExistentDomain),
            (Message(questions: []), .formatError),
            (Message(operationCode: .status, questions: [Question(name: "foo.", type: .host)]), .notImplemented),
        ]
        for (query, expected) in cases {
            let response = try await server.response(to: query)
            #expect(expected == response.returnCode)
        }
    }
}
