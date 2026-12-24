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

/// Tests for DNS aliases on network attachments. The aliases are resolved by querying the container
/// DNS server directly, so they do not depend on any resolver file under /etc/resolver.
@Suite
struct TestCLINetworkAlias {
    private static let dnsPort = 2053

    private struct DigResult {
        let status: String
        let answers: [String]
        /// The header flags, such as `qr` and `aa`.
        var flags: [String] = []
        /// The TTL of each record in the answer section.
        var ttls: [String] = []
        /// The owner name, TTL, class, type and last field of each record in the authority
        /// section. The last field of an SOA record is its minimum.
        var authorities: [String] = []
    }

    /// Asks the container DNS server for a record, and returns the response code, the header flags,
    /// the answer data and the authority records.
    private func dig(_ name: String, type: String = "A") throws -> DigResult {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/dig")
        process.arguments = [
            "@127.0.0.1", "-p", "\(Self.dnsPort)", "+time=5", "+tries=1", "+noall", "+answer", "+authority", "+comments", name, type,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
        let status =
            lines.compactMap { line -> String? in
                guard let range = line.range(of: "status: ") else { return nil }
                return line[range.upperBound...].prefix { $0.isLetter }.description
            }.first ?? ""
        let flags =
            lines.compactMap { line -> [String]? in
                guard let range = line.range(of: "flags: ") else { return nil }
                return line[range.upperBound...].prefix { $0 != ";" }.split(separator: " ").map(String.init)
            }.first ?? []
        // Records follow the comment that names their section.
        var section = ""
        var answers = [String]()
        var ttls = [String]()
        var authorities = [String]()
        for line in lines where !line.isEmpty {
            if line.hasSuffix("SECTION:") {
                section = line
            } else if !line.hasPrefix(";") {
                let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
                if section.contains("AUTHORITY") {
                    authorities.append((fields.prefix(4) + fields.suffix(1)).joined(separator: " "))
                } else if fields.count > 1, let data = fields.last {
                    answers.append(data)
                    ttls.append(fields[1])
                }
            }
        }
        return DigResult(status: status, answers: answers, flags: flags, ttls: ttls, authorities: authorities)
    }

    /// Waits until the container DNS server answers a query with the expected address records.
    ///
    /// The DNS server shares a lock with network creation and deletion, and other suites create and
    /// delete networks while this one runs, so an answer can be late. A query that times out gives no
    /// answers, and it is asked again.
    private func expectAnswers(
        _ f: ContainerFixture, _ name: String, _ expected: [String], type: String = "A",
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var last = DigResult(status: "", answers: [])
        do {
            try await f.retry(attempts: 10) {
                last = (try? self.dig(name, type: type)) ?? last
                return last.answers == expected
            }
        } catch {}
        #expect(last.answers == expected, "answers for \(name) \(type)", sourceLocation: sourceLocation)
    }

    /// Waits until the container DNS server answers a query with the expected response code, and
    /// returns that answer.
    @discardableResult
    private func expectStatus(
        _ f: ContainerFixture, _ name: String, _ expected: String, type: String = "A",
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> DigResult {
        var last = DigResult(status: "", answers: [])
        do {
            try await f.retry(attempts: 10) {
                last = (try? self.dig(name, type: type)) ?? last
                return last.status == expected
            }
        } catch {}
        #expect(last.status == expected, "status for \(name) \(type)", sourceLocation: sourceLocation)
        return last
    }

    private func startContainer(_ f: ContainerFixture, name: String, aliases: [String]) async throws -> String {
        let spec = (["default"] + aliases.map { "alias=\($0)" }).joined(separator: ",")
        try await f.doLongRun(name: name, args: ["--network", spec], autoRemove: false, waitUntilRunning: true)
        f.addCleanup {
            try? f.doStop(name)
            try? f.doRemove(name)
        }
        let container = try f.inspectContainer(name)
        return "\(container.networks[0].ipv4Address.address)"
    }

    @Test func testAliasesResolveToTheContainer() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            let base = "\(f.testID).alias.test"
            let ip = try await startContainer(f, name: c, aliases: [base, ".\(base)"])

            // An exact alias resolves, and so does every name below a subtree alias.
            try await expectAnswers(f, base, [ip])
            try await expectAnswers(f, "web.\(base)", [ip])
            try await expectAnswers(f, "a.b.\(base)", [ip])

            // Names are case-insensitive.
            try await expectAnswers(f, "WEB.\(base.uppercased())", [ip])

            // Matching is by label: a name that only ends with the base string does not match.
            try await expectStatus(f, "evil\(base)", "NXDOMAIN")
            try await expectStatus(f, "\(f.testID).other.test", "NXDOMAIN")

            // A name that exists but has no IPv6 address is NODATA, and not NXDOMAIN.
            try await expectStatus(f, "web.\(base)", "NOERROR", type: "AAAA")
            try await expectStatus(f, base, "NOERROR", type: "AAAA")
        }
    }

    @Test func testAliasesStopResolvingWhenTheContainerStops() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            let base = "\(f.testID).alias.test"
            let ip = try await startContainer(f, name: c, aliases: [base, ".\(base)"])
            try await expectAnswers(f, base, [ip])

            try f.doStop(c)

            try await expectStatus(f, base, "NXDOMAIN")
            try await expectStatus(f, "web.\(base)", "NXDOMAIN")
        }
    }

    @Test func testNamesAboveAnAliasAreNotNXDOMAIN() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            let base = "\(f.testID).alias.test"
            _ = try await startContainer(f, name: c, aliases: ["web.\(base)"])

            // A name with an alias below it exists, so it is NODATA for every record type.
            for type in ["A", "AAAA", "TXT", "SOA", "MX"] {
                let nodata = try await expectStatus(f, base, "NOERROR", type: type)
                #expect(nodata.answers.isEmpty, "answers for \(type)")
            }
            try await expectStatus(f, "other.\(base)", "NXDOMAIN")

            // So is the alias, for a record type that it does not have.
            let other = try await expectStatus(f, "web.\(base)", "NOERROR", type: "TXT")
            #expect(other.answers.isEmpty)

            // With the container stopped, nothing is left below the name.
            try f.doStop(c)
            try await expectStatus(f, base, "NXDOMAIN")
        }
    }

    @Test func testOnlyAnswersForTheDefaultDomainAreAuthoritative() async throws {
        try await ContainerFixture.with { f in
            // A top-level domain made from the test ID is not the default domain.
            let outside = "alias.t\(f.testID)"
            let domain = try f.getSystemConfig().dns.domain
            let inside = domain.map { "\(f.testID).alias.\($0)" }
            let c = "\(f.testID)-c"
            let ip = try await startContainer(f, name: c, aliases: [outside, inside].compactMap { $0 }.map { "web.\($0)" })

            // A name outside the default domain is answered without the `aa` flag or an SOA record.
            let other = try await expectStatus(f, "web.\(outside)", "NOERROR")
            #expect(other.answers == [ip])
            for answer in [other, try await expectStatus(f, outside, "NOERROR"), try await expectStatus(f, "other.\(outside)", "NXDOMAIN")] {
                #expect(!answer.flags.contains("aa"))
                #expect(answer.authorities.isEmpty)
            }

            // With no default domain there is no zone to ask. AuthoritativeResolverTest covers
            // the answers below without one.
            guard let domain, let base = inside else {
                return
            }
            let positive = try await expectStatus(f, "web.\(base)", "NOERROR")
            #expect(positive.answers == [ip])
            #expect(positive.flags.contains("aa"))
            let ttl = try #require(positive.ttls.first)

            // The domain itself always exists. A negative answer is authoritative too, and has the
            // SOA record of the domain. The TTL and the minimum of that record are the TTL of an
            // address, so a resolver caches a negative answer for no longer.
            let apex = try await expectStatus(f, domain, "NOERROR", type: "SOA")
            let nodata = try await expectStatus(f, base, "NOERROR")
            let nxdomain = try await expectStatus(f, "other.\(base)", "NXDOMAIN")
            for negative in [apex, nodata, nxdomain] {
                #expect(negative.answers.isEmpty)
                #expect(negative.flags.contains("aa"))
                #expect(negative.authorities == ["\(domain). \(ttl) IN SOA \(ttl)"])
            }
        }
    }

    @Test func testAliasConflictsAreRejected() async throws {
        try await ContainerFixture.with { f in
            let first = "\(f.testID)-first"
            let alias = "\(f.testID).alias.test"
            _ = try await startContainer(f, name: first, aliases: [alias])

            // Another container cannot declare the same alias.
            let second = "\(f.testID)-second"
            f.addCleanup { try? f.doRemove(second) }
            let sameAlias = try f.run(["run", "-d", "--name", second, "--network", "default,alias=\(alias)", WarmupImage.alpine320.rawValue, "sleep", "infinity"])
            #expect(sameAlias.status != 0)
            #expect(sameAlias.error.contains("already exist"))

            // And it cannot take the alias as its own name.
            let sameName = try f.run(["run", "-d", "--name", alias, WarmupImage.alpine320.rawValue, "sleep", "infinity"])
            f.addCleanup { try? f.doRemove(alias) }
            #expect(sameName.status != 0)
            #expect(sameName.error.contains("already exist"))
        }
    }

    @Test func testInvalidAliasesAreRejected() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            f.addCleanup { try? f.doRemove(c) }

            // An asterisk is not accepted, and the error points to the leading-dot form.
            let asterisk = try f.run(["run", "-d", "--name", c, "--network", "default,alias=*.\(f.testID).alias.test", WarmupImage.alpine320.rawValue, "sleep", "infinity"])
            #expect(asterisk.status != 0)
            #expect(asterisk.error.contains("leading dot"))

            // A subtree must be rooted at a name that the same attachment owns.
            let notOwned = try f.run(["run", "-d", "--name", c, "--network", "default,alias=.\(f.testID).unowned.test", WarmupImage.alpine320.rawValue, "sleep", "infinity"])
            #expect(notOwned.status != 0)
            #expect(notOwned.error.contains("must be below"))

            // A subtree base needs at least two labels, once the default domain is added.
            let tooShort = try f.run(["run", "-d", "--name", c, "--network", "default,alias=.test", WarmupImage.alpine320.rawValue, "sleep", "infinity"])
            #expect(tooShort.status != 0)
            // With a default domain configured the name is qualified first, and it is then not owned.
            #expect(tooShort.error.contains("at least 2 labels") || tooShort.error.contains("must be below"))
        }
    }
}
