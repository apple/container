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
import ContainerizationError
import Foundation
import Logging
import SystemPackage
import Testing

@testable import MachineAPIService

struct MachinesServiceBundlePathTests {
    private let log = Logger(label: "test")

    private func makeService(appRoot: FilePath) throws -> MachinesService {
        try MachinesService(appRoot: appRoot, resourceRoot: appRoot.appending("resources"), log: log)
    }

    @Test(
        "bundlePath refuses an ID that is not an ordinary path component",
        arguments: ["..", ".", "", "a/b", "../x", "a\0b", "ab\0"]
    )
    func bundlePathRejectsUnsafeIdentifier(_ id: String) async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let service = try makeService(appRoot: appRoot)

            let error = #expect(throws: ContainerizationError.self) {
                _ = try service.bundlePath(id: id)
            }
            #expect(error?.code == .invalidArgument)
        }
    }

    @Test("bundlePath puts an ordinary ID directly under the machines directory")
    func bundlePathAcceptsOrdinaryIdentifier() async throws {
        try await TemporaryStorage.withTempDir { appRoot in
            let service = try makeService(appRoot: appRoot)

            #expect(try service.bundlePath(id: "web-1") == appRoot.appending("machines").appending("web-1"))
        }
    }
}
