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

/// Gives each network attachment a stable MAC address, which the network keys its preferred IP address by.
enum AttachmentMACAssigner {
    /// Rejects a new container that attaches to a network twice.
    static func validate(networks: [AttachmentConfiguration]) throws {
        var attached = Set<String>()
        for attachment in networks where !attached.insert(attachment.network).inserted {
            throw ContainerizationError(.invalidArgument, message: "network \(attachment.network) is attached more than once")
        }
    }

    /// Returns `networks` with a random MAC address on each attachment lacking one.
    static func assign(networks: [AttachmentConfiguration]) -> [AttachmentConfiguration] {
        networks.map { attachment in
            let options = attachment.options
            guard options.macAddress == nil else {
                return attachment
            }
            return AttachmentConfiguration(
                network: attachment.network,
                options: AttachmentOptions(hostname: options.hostname, macAddress: .generate(), mtu: options.mtu, aliases: options.aliases)
            )
        }
    }
}
