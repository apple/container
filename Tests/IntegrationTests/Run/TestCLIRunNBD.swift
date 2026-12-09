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
import ContainerizationEXT4
import ContainerizationExtras
import ContainerizationTestSupport
import Foundation
import SystemPackage
import Testing

@Suite
struct TestCLIRunNBD {
    private let alpine = WarmupImage.alpine320
    private static let diskSize: UInt64 = 64.mib()
    private static let target = "/data"
    private static let fileName = "hello.txt"
    private static let content = "hello from nbd"
    private static let readOnlyError = "Read-only file system"

    private func startServer(_ f: ContainerFixture, name: String) throws -> (NBDServer, FilePath) {
        let disk = f.testDir.appending("\(name).ext4")
        let formatter = try EXT4.Formatter(disk, minDiskSize: Self.diskSize)
        try formatter.close()

        let socketPath = try f.makeShortSocketDir(name) + "/nbd.sock"
        let server = try NBDServer(filePath: disk.string, socketPath: socketPath)
        f.addCleanup { server.stop() }
        return (server, disk)
    }

    @Test func testRunNBDReadWrite() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            let (server, disk) = try startServer(f, name: "rw")

            try await f.doLongRun(
                name: c, image: alpine.rawValue,
                args: ["--mount", "type=nbd,source=\(server.url),target=\(Self.target),timeout=10"],
                autoRemove: false, waitUntilRunning: true)
            f.addCleanup {
                try? f.doStop(c)
                try? f.doRemove(c)
            }

            _ = try f.doExec(c, cmd: ["sh", "-c", "echo '\(Self.content)' > \(Self.target)/\(Self.fileName) && sync"])
            let inGuest = try f.doExec(c, cmd: ["cat", "\(Self.target)/\(Self.fileName)"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(inGuest == Self.content)

            try f.doStop(c)
            let reader = try EXT4.EXT4Reader(blockDevice: disk)
            let bytes = try reader.readFile(at: FilePath("/\(Self.fileName)"))
            let onHost = String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(onHost == Self.content)
        }
    }

    @Test func testRunNBDReadOnly() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            let (server, _) = try startServer(f, name: "ro")

            try await f.doLongRun(
                name: c, image: alpine.rawValue,
                args: ["--mount", "type=nbd,source=\(server.url),target=\(Self.target),ro"],
                autoRemove: false, waitUntilRunning: true)
            f.addCleanup {
                try? f.doStop(c)
                try? f.doRemove(c)
            }

            let result = try f.run(["exec", c, "touch", "\(Self.target)/\(Self.fileName)"])
            #expect(result.status != 0)
            #expect(result.error.contains(Self.readOnlyError))
        }
    }
}
