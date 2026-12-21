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
import Testing

@testable import ContainerBuild

struct BuildExportTests {
    @Test
    func destContainingEqualsIsKept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("out=v1.tar").path

        let export = try Builder.BuildExport(from: "type=tar,dest=\(dest)")

        #expect(export.destination?.path == dest)
    }

    @Test
    func additionalFieldContainingEqualsIsKept() throws {
        let export = try Builder.BuildExport(from: "type=oci,name=example.com/app:tag=v1")

        #expect(export.additionalFields["name"] == "example.com/app:tag=v1")
    }
}
