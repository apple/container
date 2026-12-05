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

import Darwin
import Foundation

/// How full the host's system-wide file tables are.
///
/// Every open file holds a file table entry (`kern.maxfiles`) and a vnode
/// (`kern.maxvnodes`). Whichever limit is lower is the one that runs out first.
/// When vnodes run out, page-ins of memory-mapped files fail with `ENFILE` and the
/// kernel delivers `SIGBUS`; if that hits launchd, the host panics.
public struct OpenFilePressure: Sendable, Equatable {
    /// Open files on the host (`kern.num_files`).
    public var openFiles: Int64
    /// System-wide open file limit (`kern.maxfiles`).
    public var maxFiles: Int64
    /// Size of the vnode table (`kern.maxvnodes`).
    public var maxVnodes: Int64

    public init(openFiles: Int64, maxFiles: Int64, maxVnodes: Int64) {
        self.openFiles = openFiles
        self.maxFiles = maxFiles
        self.maxVnodes = maxVnodes
    }

    /// The lower of the two limits that every open file counts against.
    public var limit: Int64 {
        min(maxFiles, maxVnodes)
    }

    /// Reads the current values from the host kernel.
    public static func current() throws -> OpenFilePressure {
        OpenFilePressure(
            openFiles: try sysctlInteger("kern.num_files"),
            maxFiles: try sysctlInteger("kern.maxfiles"),
            maxVnodes: try sysctlInteger("kern.maxvnodes")
        )
    }

    /// Reads an integer sysctl that the kernel stores as either 32 or 64 bits.
    private static func sysctlInteger(_ name: String) throws -> Int64 {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
        }
        switch size {
        case MemoryLayout<Int32>.size:
            return Int64(Int32(truncatingIfNeeded: value))
        case MemoryLayout<Int64>.size:
            return value
        default:
            throw POSIXError(.EINVAL)
        }
    }
}

/// Decides when a VM's guest should drop its dentry and inode caches.
///
/// Virtualization.framework's virtiofs device keeps a host file descriptor open for
/// every inode the guest kernel has looked up, until the guest forgets that inode.
/// A guest with plenty of memory rarely evicts inodes, so walking a large shared
/// directory can fill the host's file tables (apple/container#1097).
public struct VirtiofsReclaimPolicy: Sendable, Equatable {
    /// Fraction of ``OpenFilePressure/limit`` at which to reclaim.
    public var threshold: Double
    /// Minimum time between two reclaims of the same guest.
    public var minimumInterval: Duration

    public init(threshold: Double, minimumInterval: Duration) {
        self.threshold = threshold
        self.minimumInterval = minimumInterval
    }

    /// Reclaim at half of the limit, at most every 30 seconds.
    public static let `default` = VirtiofsReclaimPolicy(threshold: 0.5, minimumInterval: .seconds(30))

    /// Decides whether to reclaim now.
    ///
    /// - Parameters:
    ///   - pressure: The current host values.
    ///   - sinceLastReclaim: Time since this guest last reclaimed, or `nil` if it never has.
    /// - Returns: `true` when open files are at or above the threshold and the last reclaim
    ///   is at least ``minimumInterval`` ago.
    public func shouldReclaim(_ pressure: OpenFilePressure, sinceLastReclaim: Duration?) -> Bool {
        guard pressure.limit > 0 else {
            return false
        }
        guard Double(pressure.openFiles) >= Double(pressure.limit) * threshold else {
            return false
        }
        if let sinceLastReclaim, sinceLastReclaim < minimumInterval {
            return false
        }
        return true
    }
}
