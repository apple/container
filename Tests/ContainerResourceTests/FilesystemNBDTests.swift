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

import ContainerResource
import Foundation
import Testing

struct FilesystemNBDTests {
    private static let url = "nbd://127.0.0.1:10809"

    @Test
    func keepsURLVerbatim() {
        let fs = Filesystem.nbd(url: Self.url, destination: "/data", format: "ext4", timeout: 5, options: ["ro"])

        #expect(fs.source == Self.url)
        #expect(fs.destination == "/data")
        #expect(fs.type == .nbd(format: "ext4", timeout: 5))
        #expect(fs.options == ["ro"])
    }

    @Test
    func isBlockAndNBD() {
        let fs = Filesystem.nbd(url: Self.url, destination: "/data", format: "ext4", timeout: nil, options: [])

        #expect(fs.isBlock)
        #expect(fs.isNBD)
        #expect(!fs.isVolume)
        #expect(!Filesystem.tmpfs(destination: "/t", options: []).isNBD)
    }

    @Test
    func codableRoundTrip() throws {
        let fs = Filesystem.nbd(url: Self.url, destination: "/data", format: "xfs", timeout: 2.5, options: [])

        let decoded = try JSONDecoder().decode(Filesystem.self, from: JSONEncoder().encode(fs))

        #expect(decoded.type == fs.type)
        #expect(decoded.source == fs.source)
    }
}
