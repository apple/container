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

import Testing

/// These invocations validate argument dispatch without starting or mutating a daemon.
final class TestCLIArgumentDispatch: CLITest {
    @Test func versionFlagDoesNotFallBackToRootHelp() throws {
        let (_, output, error, status) = try run(arguments: ["--version"])
        #expect(status == 0, "version failed: \(error)")
        #expect(output.contains("container CLI version"))
        #expect(!output.contains("USAGE:"))
    }

    @Test func subcommandHelpRetainsArguments() throws {
        for arguments in [["prune", "--help"], ["network", "prune", "--help"]] {
            let (_, output, error, status) = try run(arguments: arguments)
            #expect(status == 0, "help failed: \(error)")
            #expect(output.contains("-f, --force"))
            #expect(!output.contains("CONTAINER SUBCOMMANDS:"))
        }
        let (_, output, _, status) = try run(arguments: ["ps", "--help"])
        #expect(status == 0)
        #expect(output.contains("List running containers"))
        #expect(!output.contains("CONTAINER SUBCOMMANDS:"))
    }

    @Test func invalidOptionFailsInsteadOfShowingSuccessfulHelp() throws {
        let (_, _, error, status) = try run(arguments: ["--definitely-invalid-argument"])
        #expect(status != 0)
        #expect(error.contains("unknown option"))
    }
}
