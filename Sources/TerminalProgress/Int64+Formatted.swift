//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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

extension Int64 {
    func formattedSize() -> String {
        let formattedSize = ByteCountFormatter.string(fromByteCount: self, countStyle: .binary)
        return formattedSize
    }

    func formattedSizeSpeed(from startTime: DispatchTime) -> String {
        let elapsedNanoseconds = DispatchTime.now().elapsedNanoseconds(since: startTime)
        let byteCount: Int64
        if elapsedNanoseconds == 0 || self <= 0 {
            byteCount = 0
        } else {
            let elapsedTimeSeconds = Double(elapsedNanoseconds) / 1_000_000_000
            let speed = Double(self) / elapsedTimeSeconds
            if speed >= Double(Int64.max) {
                byteCount = Int64.max
            } else {
                byteCount = Int64(speed)
            }
        }
        let formattedSpeed = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .binary)
        return "\(formattedSpeed)/s"
    }
}
