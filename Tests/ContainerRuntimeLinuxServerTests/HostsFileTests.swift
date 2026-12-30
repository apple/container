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

import Containerization
import ContainerizationError
import Foundation
import SystemPackage
import Testing

@testable import ContainerRuntimeLinuxServer

struct HostsFileTests {
    /// Parses `contents` and renders the result the way it is written to the container's `/etc/hosts`.
    private func rendered(_ contents: String, excluding excludedNames: Set<String> = []) -> [String] {
        HostsFile.containerEntries(in: contents, excluding: excludedNames).map(\.rendered)
    }

    private func withHostsFile<T>(_ contents: String, _ body: (FilePath) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hosts-\(UUID().uuidString)")
        try Data(contents.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try body(FilePath(url.path))
    }

    @Test func keepsEntriesInFileOrder() {
        let contents = """
            192.0.2.10 host.example.test
            2001:db8::10 host.example.test
            198.51.100.7 other.example.test other
            """
        #expect(
            rendered(contents) == [
                "192.0.2.10 host.example.test",
                "2001:db8::10 host.example.test",
                "198.51.100.7 other.example.test other",
            ])
    }

    @Test func ignoresCommentsBlankLinesAndExtraWhitespace() {
        let contents = "# comment\n\n  \t\n\t192.0.2.10\t \thost.example.test  alias # note\n192.0.2.11 a#b\n#192.0.2.12 disabled\n"
        #expect(rendered(contents) == ["192.0.2.10 host.example.test alias", "192.0.2.11 a"])
    }

    @Test func acceptsWindowsLineEndings() {
        #expect(rendered("192.0.2.10 a\r\n192.0.2.11 b\r\n") == ["192.0.2.10 a", "192.0.2.11 b"])
    }

    @Test(arguments: [
        "",
        "192.0.2.10",
        "192.0.2.10 # only a comment",
        "host.example.test 192.0.2.10",
        "192.0.2.256 host.example.test",
        "192.0.2 host.example.test",
    ])
    func skipsMalformedLines(line: String) {
        #expect(rendered("\(line)\n192.0.2.11 valid") == ["192.0.2.11 valid"])
    }

    @Test(arguments: [
        "127.0.0.1",
        "127.0.1.1",
        "0.0.0.0",
        "255.255.255.255",
        "169.254.10.1",
        "224.0.0.1",
        "::1",
        "::",
        "fe80::1",
        "fe80::1%lo0",
        "fd00::1%en0",
        "ff02::1",
    ])
    func skipsAddressesThatMeanSomethingElseInAContainer(address: String) {
        #expect(rendered("\(address) host.example.test").isEmpty)
    }

    @Test(arguments: ["10.0.0.5", "172.16.0.5", "192.168.1.5", "203.0.113.5", "fd00::5", "2001:db8::5"])
    func keepsPrivateAndPublicAddresses(address: String) {
        #expect(rendered("\(address) host.example.test") == ["\(address) host.example.test"])
    }

    @Test func skipsTheDefaultMacOSEntries() {
        let contents = """
            ##
            # Host Database
            ##
            127.0.0.1\tlocalhost
            255.255.255.255\tbroadcasthost
            ::1             localhost
            """
        #expect(rendered(contents).isEmpty)
    }

    @Test func leavesOutExcludedNames() {
        let contents = """
            192.0.2.10 Web web.example.test
            192.0.2.11 LOCALHOST
            192.0.2.12 website
            """
        #expect(
            rendered(contents, excluding: ["localhost", "web"]) == [
                "192.0.2.10 web.example.test",
                "192.0.2.12 website",
            ])
    }

    @Test func readsAFile() throws {
        let entries = try withHostsFile("127.0.0.1 localhost\n192.0.2.10 host.example.test\n") {
            try HostsFile.containerEntries(from: $0, excluding: [])
        }
        #expect(entries.map(\.rendered) == ["192.0.2.10 host.example.test"])
    }

    @Test func throwsWhenTheFileIsMissing() {
        #expect(throws: (any Error).self) {
            try HostsFile.containerEntries(from: FilePath("/nonexistent/\(UUID().uuidString)"), excluding: [])
        }
    }

    @Test func countsOnlyUsableEntriesTowardsTheSizeLimit() throws {
        let line = "blocked.example.test\n"
        let count = HostsFile.maximumSize / line.utf8.count + 1

        // Blocklists that point at the unspecified address are common, and don't reach the container.
        let blocklist = String(repeating: "0.0.0.0 \(line)", count: count)
        let entries = try withHostsFile(blocklist + "192.0.2.10 host.example.test\n") {
            try HostsFile.containerEntries(from: $0, excluding: [])
        }
        #expect(entries.map(\.rendered) == ["192.0.2.10 host.example.test"])

        #expect(throws: ContainerizationError.self) {
            try withHostsFile(String(repeating: "192.0.2.10 \(line)", count: count)) {
                try HostsFile.containerEntries(from: $0, excluding: [])
            }
        }
    }
}
