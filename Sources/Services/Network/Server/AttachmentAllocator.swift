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
import ContainerizationError
import ContainerizationExtras
import DNSServer
import Foundation
import Logging

actor AttachmentAllocator {
    /// The kind of name that matched a query.
    enum MatchKind: Sendable, Equatable {
        /// The hostname of an attachment.
        case hostname
        /// An exact alias of an attachment.
        case alias
        /// A subtree alias of an attachment, with the number of labels in its base.
        case subtree(baseLabelCount: Int)
    }

    /// The attachment that a name resolves to.
    struct Match: Sendable, Equatable {
        /// The allocator index of the attachment.
        let index: UInt32
        /// The canonical hostname of the attachment, which is not necessarily the name that matched.
        let hostname: String
        let kind: MatchKind
    }

    private let allocator: any AddressAllocator<UInt32>
    private var hostnames: [String: UInt32] = [:]
    // Exact aliases, as the canonical alias mapped to the canonical hostname that owns it.
    private var exactAliases: [String: String] = [:]
    // Subtree aliases, as the base name mapped to the canonical hostname that owns it.
    private var subtreeAliases: [DNSName: String] = [:]
    // The aliases registered for each canonical hostname, so that they can be removed with it.
    private var aliasesByHostname: [String: [DNSMatchRule]] = [:]
    // The MAC address of each registered hostname that was allocated with one.
    private var macByHostname: [String: MACAddress] = [:]
    // The latest owner to allocate each hostname; only that owner can deallocate it.
    private var owners: [String: ObjectIdentifier] = [:]
    // Preferred address per MAC, kept reserved while the attachment is down.
    private var preferred: [MACAddress: UInt32] = [:]
    private let stateURL: URL?

    /// Create an allocator for `size` addresses from `lower`, persisting MAC to IPv4 assignments in `stateURL`.
    /// Stored addresses outside the range are dropped.
    init(lower: UInt32, size: Int, stateURL: URL? = nil, log: Logger? = nil) throws {
        allocator = try UInt32.rotatingAllocator(
            lower: lower,
            size: UInt32(size)
        )
        self.stateURL = stateURL
        guard let stateURL, FileManager.default.fileExists(atPath: stateURL.path) else {
            return
        }
        do {
            let addresses = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: stateURL))
            for (mac, address) in addresses {
                do {
                    let macAddress = try MACAddress(mac)
                    let index = try IPv4Address(address).value
                    try allocator.reserve(index)
                    preferred[macAddress] = index
                } catch {
                    log?.warning("dropping preferred address", metadata: ["mac": "\(mac)", "address": "\(address)", "error": "\(error)"])
                }
            }
        } catch {
            log?.error("cannot load preferred addresses, starting empty", metadata: ["path": "\(stateURL.path)", "error": "\(error)"])
        }
    }

    /// Allocate a network address for a host, and register aliases that resolve to it.
    ///
    /// The allocation fails without changing any state if an alias is already in use by another host
    /// on this network, either as a hostname or as an alias.
    ///
    /// A known `macAddress` gets its preferred address back; a hostname held with another MAC address is replaced.
    ///
    /// - Throws: `ContainerizationError` with code `.exists` if a name or the MAC address is already
    ///   in use; `AllocatorError.allocatorFull` if no address is free.
    @discardableResult
    func allocate(hostname: String, aliases: [DNSMatchRule] = [], macAddress: MACAddress? = nil, owner: ObjectIdentifier? = nil) async throws -> UInt32 {
        let hostname = AttachmentOptions.canonicalHostname(hostname)

        if let macAddress, macByHostname[hostname] != macAddress,
            let holder = macByHostname.first(where: { $0.value == macAddress })?.key
        {
            throw ContainerizationError(.exists, message: "MAC address \(macAddress) is already in use by \(holder)")
        }
        // The API server keeps hostnames unique among live containers, so a held one belongs to a dead incarnation.
        let takeover = hostnames[hostname] != nil && macByHostname[hostname] != macAddress

        if hostnames[hostname] == nil, let owner = exactAliases[hostname], owner != hostname {
            throw ContainerizationError(.exists, message: "hostname \(hostname) is already an alias of \(owner)")
        }

        var newAliases = [DNSMatchRule]()
        for rule in aliases where !newAliases.contains(rule) {
            switch rule {
            case .exact:
                let name = rule.description
                if hostnames[name] != nil || name == hostname {
                    throw ContainerizationError(.exists, message: "alias \(name) is already a hostname")
                }
                if let owner = exactAliases[name] {
                    if owner != hostname {
                        throw ContainerizationError(.exists, message: "alias \(name) is already an alias of \(owner)")
                    }
                    if !takeover {
                        continue
                    }
                }
            case .subtree(let base):
                if let owner = subtreeAliases[base] {
                    if owner != hostname {
                        throw ContainerizationError(.exists, message: "alias \(rule) is already an alias of \(owner)")
                    }
                    if !takeover {
                        continue
                    }
                }
            }
            newAliases.append(rule)
        }

        if takeover {
            _ = try remove(hostname: hostname)
        }
        let index: UInt32
        if let existing = hostnames[hostname] {
            index = existing
        } else {
            index = try acquireIndex(macAddress: macAddress)
            hostnames[hostname] = index
            macByHostname[hostname] = macAddress
        }

        for rule in newAliases {
            switch rule {
            case .exact:
                exactAliases[rule.description] = hostname
            case .subtree(let base):
                subtreeAliases[base] = hostname
            }
        }
        aliasesByHostname[hostname, default: []].append(contentsOf: newAliases)
        owners[hostname] = owner

        return index
    }

    private func acquireIndex(macAddress: MACAddress?) throws -> UInt32 {
        guard let macAddress else {
            return try allocator.allocate()
        }
        if let index = preferred[macAddress] {
            return index
        }
        let index = try allocator.allocate()
        var updated = preferred
        updated[macAddress] = index
        do {
            // Unsaved, the address would not survive a restart, so the preference is kept only once written.
            try save(updated)
        } catch {
            try? allocator.release(index)
            throw error
        }
        return index
    }

    /// Forget the preferred address of every MAC address neither in `macAddresses` nor attached.
    func retain(macAddresses: Set<MACAddress>) throws {
        let live = Set(macByHostname.values)
        try save(preferred.filter { macAddresses.contains($0.key) || live.contains($0.key) })
    }

    /// Forget the preferred addresses of `macAddresses`; an attached one is freed when its hostname is.
    func forget(macAddresses: Set<MACAddress>) throws {
        try save(preferred.filter { !macAddresses.contains($0.key) })
    }

    // Writes `kept` before adopting it, and frees the dropped addresses that no hostname holds.
    private func save(_ kept: [MACAddress: UInt32]) throws {
        guard kept != preferred else {
            return
        }
        if let stateURL {
            try Self.write(kept, to: stateURL)
        }
        let live = Set(macByHostname.values)
        for (macAddress, index) in preferred where kept[macAddress] == nil && !live.contains(macAddress) {
            try? allocator.release(index)
        }
        preferred = kept
    }

    private static func write(_ preferred: [MACAddress: UInt32], to stateURL: URL) throws {
        let addresses = Dictionary(uniqueKeysWithValues: preferred.map { ($0.key.description, IPv4Address($0.value).description) })
        try JSONEncoder().encode(addresses).write(to: stateURL, options: .atomic)
    }

    /// Free an allocated network address by hostname, along with the aliases registered for it.
    ///
    /// The address stays reserved if it is the preferred address of the hostname's MAC address.
    /// Returns nil and changes nothing if the hostname is not allocated or a later `owner` holds it.
    @discardableResult
    func deallocate(hostname: String, owner: ObjectIdentifier? = nil) async throws -> UInt32? {
        let hostname = AttachmentOptions.canonicalHostname(hostname)
        guard owners[hostname] == owner else {
            return nil
        }
        return try remove(hostname: hostname)
    }

    /// Drop a hostname and its aliases, freeing its address unless it is its MAC's preferred address.
    @discardableResult
    private func remove(hostname: String) throws -> UInt32? {
        guard let index = hostnames.removeValue(forKey: hostname) else {
            return nil
        }
        owners.removeValue(forKey: hostname)
        let macAddress = macByHostname.removeValue(forKey: hostname)

        for rule in aliasesByHostname.removeValue(forKey: hostname) ?? [] {
            switch rule {
            case .exact:
                exactAliases.removeValue(forKey: rule.description)
            case .subtree(let base):
                subtreeAliases.removeValue(forKey: base)
            }
        }

        if let macAddress, preferred[macAddress] == index {
            return index
        }
        try allocator.release(index)
        return index
    }

    /// Retrieve the allocator index for a hostname. Aliases are not considered.
    func lookup(hostname: String) async throws -> UInt32? {
        hostnames[AttachmentOptions.canonicalHostname(hostname)]
    }

    /// Find the attachment that a name resolves to.
    ///
    /// A hostname wins over an exact alias, and an exact alias wins over a subtree alias. Among subtree
    /// aliases the one with the longest base wins.
    func match(name: String) async throws -> Match? {
        let name = AttachmentOptions.canonicalHostname(name)
        if let index = hostnames[name] {
            return Match(index: index, hostname: name, kind: .hostname)
        }
        if let owner = exactAliases[name], let index = hostnames[owner] {
            return Match(index: index, hostname: owner, kind: .alias)
        }
        guard let dnsName = try? DNSName(name) else {
            return nil
        }
        for base in DNSMatchRule.subtreeBases(of: dnsName) {
            if let owner = subtreeAliases[base], let index = hostnames[owner] {
                return Match(index: index, hostname: owner, kind: .subtree(baseLabelCount: base.labels.count))
            }
        }
        return nil
    }
}
