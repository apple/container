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

import ContainerizationError
import ContainerizationExtras

/// The network protocols available for port forwarding.
public enum PublishProtocol: String, Sendable, Codable {
    case tcp = "tcp"
    case udp = "udp"

    /// Initialize a protocol with to default value, `.tcp`.
    public init() {
        self = .tcp
    }

    /// Initialize a protocol value from the provided string.
    public init?(_ value: String) {
        switch value.lowercased() {
        case "tcp": self = .tcp
        case "udp": self = .udp
        default: return nil
        }
    }
}

/// Specifies internet port forwarding from host to container.
public struct PublishPort: Sendable, Codable {
    /// The IP address of the proxy listener on the host
    public let hostAddress: IPAddress

    /// The port number of the proxy listener on the host
    public let hostPort: UInt16

    /// The port number of the container listener
    public let containerPort: UInt16

    /// The network protocol for the proxy
    public let proto: PublishProtocol

    /// The number of ports to publish
    public let count: UInt16

    /// Creates a new port forwarding specification.
    public init(
        hostAddress: IPAddress,
        hostPort: UInt16,
        containerPort: UInt16,
        proto: PublishProtocol,
        count: UInt16
    ) throws {
        self.hostAddress = hostAddress
        self.hostPort = hostPort
        self.containerPort = containerPort
        self.proto = proto
        self.count = count
        try validatePortRange(port: hostPort, count: count)
        try validatePortRange(port: containerPort, count: count)
    }

    /// Create a configuration from the supplied Decoder, initializing missing
    /// values where possible to reasonable defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        hostAddress = try container.decode(IPAddress.self, forKey: .hostAddress)
        hostPort = try container.decode(UInt16.self, forKey: .hostPort)
        containerPort = try container.decode(UInt16.self, forKey: .containerPort)
        proto = try container.decode(PublishProtocol.self, forKey: .proto)
        count = try container.decodeIfPresent(UInt16.self, forKey: .count) ?? 1
        try validatePortRange(port: hostPort, count: count)
        try validatePortRange(port: containerPort, count: count)
    }

    private func validatePortRange(port: UInt16, count: UInt16) throws {
        guard count > 0, UInt16.max - port >= count - 1 else {
            throw ContainerizationError(.invalidArgument, message: "invalid port and count: \(port), \(count)")
        }
    }
}

extension [PublishPort] {
    public func hasOverlaps() -> Bool {
        var hostAddresses = [String: [IPAddress]]()
        for publishPort in self {
            for offset in 0..<publishPort.count {
                let hostPortKey = "\(publishPort.hostPort + offset)/\(publishPort.proto.rawValue)"
                let usedAddresses = hostAddresses[hostPortKey, default: []]
                guard !usedAddresses.contains(where: { $0.overlaps(publishPort.hostAddress) }) else {
                    return true
                }
                hostAddresses[hostPortKey] = usedAddresses + [publishPort.hostAddress]
            }
        }
        return false
    }
}

extension IPAddress {
    /// Returns `true` if listeners on both addresses would contend for the same port.
    fileprivate func overlaps(_ other: IPAddress) -> Bool {
        self == other || self.includes(other) || other.includes(self)
    }

    /// Returns `true` if this is a wildcard address that also accepts traffic for the other
    /// address. The IPv6 wildcard listener is dual-stack, so it includes all IPv4 addresses.
    private func includes(_ other: IPAddress) -> Bool {
        isUnspecified && (isV6 || other.isV4)
    }
}
