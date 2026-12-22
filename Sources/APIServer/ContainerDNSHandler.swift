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

import ContainerAPIService
import ContainerResource
import ContainerizationExtras
import DNSServer

/// Handler that uses table lookup to resolve hostnames.
struct ContainerDNSHandler: DNSHandler {
    private let networkService: NetworksService
    private let ttl: UInt32

    public init(networkService: NetworksService, ttl: UInt32) {
        self.networkService = networkService
        self.ttl = ttl
    }

    public func answer(query: Message) async throws -> Message? {
        guard let question = query.questions.first else {
            return nil
        }

        var answers = [ResourceRecord]()
        if let attachment = try await networkService.lookup(hostname: question.name) {
            switch question.type {
            case ResourceRecordType.host:
                answers.append(try answerHost(question: question, attachment: attachment))
            case ResourceRecordType.host6:
                if let record = try answerHost6(question: question, attachment: attachment) {
                    answers.append(record)
                }
            default:
                break
            }
        } else if await !networkService.hasNames(below: question.name) {
            return nil
        }

        // No answers is NODATA (noError with empty answers). A name that resolves needs it for
        // the record types it does not have, and a name that only has a hostname or an alias
        // below it needs it for every record type. NXDOMAIN would tell a resolver that nothing
        // exists at or below the name (RFC 8020), and musl libc fails the whole lookup when the
        // AAAA query gets NXDOMAIN.
        return Message(
            id: query.id,
            type: .response,
            returnCode: .noError,
            questions: query.questions,
            answers: answers
        )
    }

    private func answerHost(question: Question, attachment: Attachment) throws -> ResourceRecord {
        let ipv4 = attachment.ipv4Address.address.description
        guard let ip = try? IPv4Address(ipv4) else {
            throw DNSResolverError.serverError("failed to parse IP address: \(ipv4)")
        }

        return HostRecord<IPv4Address>(name: question.name, ttl: ttl, ip: ip)
    }

    private func answerHost6(question: Question, attachment: Attachment) throws -> ResourceRecord? {
        guard let ipv6Address = attachment.ipv6Address else {
            return nil
        }
        let ipv6 = ipv6Address.address.description
        guard let ip = try? IPv6Address(ipv6) else {
            throw DNSResolverError.serverError("failed to parse IPv6 address: \(ipv6)")
        }

        return HostRecord<IPv6Address>(name: question.name, ttl: ttl, ip: ip)
    }
}
