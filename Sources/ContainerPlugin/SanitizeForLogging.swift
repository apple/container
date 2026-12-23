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

/// Escapes control characters in a string that comes from a plugin config, so that it can be
/// quoted in an error message or log line without forging extra lines or terminal escape sequences.
func sanitizeForLogging(_ rawValue: String) -> String {
    var sanitized = ""
    sanitized.reserveCapacity(rawValue.count)

    for scalar in rawValue.unicodeScalars {
        switch scalar.value {
        case 0x0A:  // \n
            sanitized.append("\\n")
        case 0x0D:  // \r
            sanitized.append("\\r")
        case 0x09:  // \t
            sanitized.append("\\t")
        case 0x00...0x1F, 0x7F:  // Other ASCII control characters (including ESC 0x1B)
            sanitized.append(String(format: "\\x%02x", scalar.value))
        case 0x80...0x9F:  // C1 Unicode control characters
            sanitized.append(String(format: "\\u{%04x}", scalar.value))
        default:
            sanitized.unicodeScalars.append(scalar)
        }
    }

    return sanitized
}
