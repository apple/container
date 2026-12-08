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

/// How `ClusterService` provisions the nodes of a new cluster. The cluster's shape (names, roles, CNI, FQDN)
/// is in its `ClusterConfiguration`; these are the creation-time settings that are not stored with it.
public struct ClusterCreateOptions: Codable, Sendable, Equatable {
    public struct NodeResources: Codable, Sendable, Equatable {
        public var cpus: Int64?
        public var memory: String?

        public init(cpus: Int64? = nil, memory: String? = nil) {
            self.cpus = cpus
            self.memory = memory
        }
    }

    public var nodeImage: String
    public var controlPlane: NodeResources
    /// One entry per worker, in node order.
    public var workers: [NodeResources]
    public var registryScheme: String
    public var maxConcurrentDownloads: Int
    /// The CLI's proxy variables. The service runs under launchd, so it cannot read them from its own environment.
    public var environment: [String: String]

    public init(
        nodeImage: String,
        controlPlane: NodeResources = .init(),
        workers: [NodeResources] = [],
        registryScheme: String = "https",
        maxConcurrentDownloads: Int = 3,
        environment: [String: String] = [:]
    ) {
        self.nodeImage = nodeImage
        self.controlPlane = controlPlane
        self.workers = workers
        self.registryScheme = registryScheme
        self.maxConcurrentDownloads = maxConcurrentDownloads
        self.environment = environment
    }
}
