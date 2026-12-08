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

@testable import ContainerCluster

@Suite("ClusterHelper.nodeProxyEnv")
struct ClusterProxyEnvTests {
    private var cidrs: String { "192.168.0.0/16,\(ClusterHelper.podSubnet),\(ClusterHelper.serviceSubnet)" }

    @Test func emptyHostNoProxyYieldsCIDRsThenHost() {
        let env = ClusterHelper.nodeProxyEnv(hostEnvironment: [:], controlPlaneHost: "dev")

        #expect(env.contains("NO_PROXY=\(cidrs),dev"))
    }

    @Test func existingNoProxyComesFirst() {
        let env = ClusterHelper.nodeProxyEnv(hostEnvironment: ["NO_PROXY": "corp.example"], controlPlaneHost: "dev")

        #expect(env.contains("NO_PROXY=corp.example,\(cidrs),dev"))
    }

    @Test func lowercaseHostNoProxyIsHonoured() {
        let env = ClusterHelper.nodeProxyEnv(hostEnvironment: ["no_proxy": "corp.example"], controlPlaneHost: "dev")

        #expect(env.contains("NO_PROXY=corp.example,\(cidrs),dev"))
    }

    @Test func proxyValuesComeFromHostEnvironment() {
        let env = ClusterHelper.nodeProxyEnv(hostEnvironment: ["HTTPS_PROXY": "http://proxy:3128"], controlPlaneHost: "dev")
        #expect(env.contains("HTTPS_PROXY=http://proxy:3128"))
        #expect(!env.contains { $0.hasPrefix("HTTP_PROXY") || $0.hasPrefix("https_proxy") })
    }

    @Test func endpointHostIsInBothNoProxyEntries() {
        let env = ClusterHelper.nodeProxyEnv(hostEnvironment: [:], controlPlaneHost: "dev.test")

        #expect(env.contains("NO_PROXY=\(cidrs),dev.test"))
        #expect(env.contains("no_proxy=\(cidrs),dev.test"))
    }
}
