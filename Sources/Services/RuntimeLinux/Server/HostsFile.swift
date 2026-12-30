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
import ContainerizationExtras
import Foundation
import SystemPackage

/// Reads the entries of the host's `/etc/hosts` that are also meaningful inside a container.
///
/// By default a container uses the vmnet gateway as its nameserver. The DNS proxy that macOS runs at that address
/// replies SERVFAIL to queries for names in the host's `/etc/hosts`, instead of using the entry or asking an upstream
/// server. Repeating those entries in the container's own `/etc/hosts` lets the names resolve without the proxy.
enum HostsFile {
    static let hostPath = FilePath("/etc/hosts")

    /// The most that the entries may add to a container's `/etc/hosts`, in bytes.
    ///
    /// The entries travel to the guest in a single gRPC message, which is limited to 4 MiB. Exceeding that would keep
    /// the container from starting, so stay well below it.
    static let maximumSize = 1 << 20

    /// Reads the entries of a hosts file that a container can use.
    ///
    /// - Parameters:
    ///   - path: The hosts file to read.
    ///   - excludedNames: Names to leave out, because the container defines them itself.
    /// - Returns: The usable entries, in file order.
    /// - Throws: An error if the file can't be read, or if its usable entries exceed ``maximumSize``.
    static func containerEntries(from path: FilePath = hostPath, excluding excludedNames: Set<String>) throws -> [Hosts.Entry] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path.string))
        let entries = containerEntries(in: String(decoding: data, as: UTF8.self), excluding: excludedNames)

        let size = entries.reduce(0) { $0 + $1.rendered.utf8.count + 1 }
        guard size <= maximumSize else {
            throw ContainerizationError(
                .invalidArgument,
                message: "entries of \(path) take \(size) bytes, more than the limit of \(maximumSize)"
            )
        }
        return entries
    }

    /// Parses the contents of a hosts file, and keeps the entries that a container can use.
    ///
    /// Malformed lines are skipped.
    static func containerEntries(in contents: String, excluding excludedNames: Set<String>) -> [Hosts.Entry] {
        let excludedNames = Set(excludedNames.map { $0.lowercased() })
        return contents.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let field = fields.first, let address = try? IPAddress(field), isUsableInContainer(address) else {
                return nil
            }
            let hostnames = fields.dropFirst().filter { !excludedNames.contains($0.lowercased()) }
            guard !hostnames.isEmpty else {
                return nil
            }
            return Hosts.Entry(ipAddress: address.description, hostnames: hostnames)
        }
    }

    /// Whether an address refers to the same machine in a container as it does on the host.
    ///
    /// Loopback, unspecified and link-local addresses, and addresses with a zone, depend on the machine that uses them.
    /// Broadcast and multicast addresses don't identify a machine.
    private static func isUsableInContainer(_ address: IPAddress) -> Bool {
        guard !address.isLoopback, !address.isUnspecified, !address.isMulticast else {
            return false
        }
        switch address {
        case .v4(let address):
            return !address.isLinkLocal && !address.isBroadcast
        case .v6(let address):
            return !address.isLinkLocal && address.zone == nil
        }
    }
}
