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

import ContainerizationOS
import Foundation
import SystemPackage
import Testing

@testable import ContainerBuild

// Tests for BuildFSSync — the handler that serves build-context files to the
// builder over the FSSync protocol.  The suite creates real files on disk and
// calls the actor methods directly, bypassing the Walk/cache layer in the shim
// so that the macOS-side boundary enforcement is exercised in isolation.
@Suite class BuildFSSyncTests {
    let fm = FileManager.default
    let base: URL
    let contextDir: URL
    let outsideDir: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        contextDir = base.appendingPathComponent("context")
        outsideDir = base.appendingPathComponent("outside")
        try fm.createDirectory(at: URL(fileURLWithPath: contextDir.path(percentEncoded: false)), withIntermediateDirectories: true)
        try fm.createDirectory(at: URL(fileURLWithPath: outsideDir.path(percentEncoded: false)), withIntermediateDirectories: true)
    }

    deinit {
        try? fm.removeItem(at: base)
    }

    // MARK: - Helpers

    private func write(_ content: String, to url: URL) throws {
        try content.data(using: .utf8)!.write(to: url)
    }

    /// Returns a minimal BuildTransfer packet for the given context-relative source path.
    private func readPacket(source: String) -> BuildTransfer {
        var p = BuildTransfer()
        p.id = UUID().uuidString
        p.source = source
        return p
    }

    // MARK: - read(): symlink boundary enforcement
    //
    // The tests below call read() directly and expect it to throw when the
    // requested path resolves outside the context directory.
    //
    // Final-component symlink tests (testReadRejectsAbsoluteSymlinkOutsideContext,
    // testReadRejectsRelativeSymlinkOutsideContext): the source path is itself a
    // symlink that resolves outside the context.
    //
    // Intermediate-component symlink test (testReadRejectsIntermediateDirectorySymlinkOutsideContext):
    // the source path looks like a normal relative path ("subdir/secret.txt"), but
    // an intermediate directory component is a symlink that escapes the context.
    // read() unconditionally resolves the full path and checks parentOf, so this
    // case is caught as well.

    @Test func testReadRejectsAbsoluteSymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        // Symlink inside context → absolute path outside context.
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("leak").path(percentEncoded: false),
            withDestinationPath: secretFile.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.read(continuation, readPacket(source: "leak"), "build-0")
            Issue.record("read() should throw BuildFSSync.Error for a symlink that resolves outside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    @Test func testReadRejectsRelativeSymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        // Symlink inside context → relative path that traverses above the context root.
        // contextDir = base/context, outsideDir = base/outside, so the relative
        // path from base/context/leak to base/outside/secret.txt is ../outside/secret.txt.
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("leak").path(percentEncoded: false),
            withDestinationPath: "../outside/secret.txt"
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.read(continuation, readPacket(source: "leak"), "build-0")
            Issue.record("read() should throw BuildFSSync.Error for a relative symlink that resolves outside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    @Test func testReadRejectsIntermediateDirectorySymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        // Directory symlink inside context → directory outside context.
        // The requested source "subdir/secret.txt" has a plain file as its final
        // component, but read() resolves the full path unconditionally, so the
        // intermediate symlink escape is caught by the parentOf check.
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("subdir").path(percentEncoded: false),
            withDestinationPath: outsideDir.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.read(continuation, readPacket(source: "subdir/secret.txt"), "build-0")
            Issue.record("read() should throw BuildFSSync.Error when an intermediate path component is a symlink outside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    // Symlink following is limited to relative targets beneath the context
    // root. A link with an absolute target is rejected even when that target is
    // inside the context, because the descriptor walk cannot follow an absolute
    // path without leaving the pinned directory.

    @Test func testReadRejectsAbsoluteSymlinkInsideContext() async throws {
        let realFile = contextDir.appendingPathComponent("real.txt")
        try write("hello", to: realFile)
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("alias").path(percentEncoded: false),
            withDestinationPath: realFile.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.read(continuation, readPacket(source: "alias"), "build-0")
            Issue.record("read() should throw BuildFSSync.Error for a symlink with an absolute target, even inside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    @Test func testInfoRejectsAbsoluteSymlinkInsideContext() async throws {
        let realFile = contextDir.appendingPathComponent("real.txt")
        try write("hello", to: realFile)
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("alias").path(percentEncoded: false),
            withDestinationPath: realFile.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.info(continuation, readPacket(source: "alias"), "build-0")
            Issue.record("info() should throw BuildFSSync.Error for a symlink with an absolute target, even inside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    // MARK: - read(): served content

    private func readResponse(_ fssync: BuildFSSync, source: String) async throws -> BuildTransfer {
        var continuation: AsyncStream<ClientStream>.Continuation!
        let stream = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }
        try await fssync.read(continuation, readPacket(source: source), "build-0")
        continuation.finish()
        for await packet in stream { return packet.buildTransfer }
        throw BuildFSSync.Error.buildTransferMissing
    }

    @Test func testReadServesRegularFileAndRelativeInContextSymlink() async throws {
        try write("hello", to: contextDir.appendingPathComponent("plain.txt"))
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("alias").path(percentEncoded: false),
            withDestinationPath: "plain.txt")

        let fssync = try BuildFSSync(contextDir)
        for source in ["plain.txt", "alias", "./plain.txt", contextDir.appendingPathComponent("plain.txt").path(percentEncoded: false)] {
            let transfer = try await readResponse(fssync, source: source)
            #expect(String(data: transfer.data, encoding: .utf8) == "hello", "source: \(source)")
        }
    }

    @Test func testReadOfDirectoryReturnsNoData() async throws {
        try fm.createDirectory(at: contextDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let transfer = try await readResponse(try BuildFSSync(contextDir), source: "sub")
        #expect(transfer.data.isEmpty)
        #expect(transfer.isDirectory)
    }

    /// The scenario from GHSA-fqxg-rrf3-358v: a link is swapped between an
    /// in-context and an out-of-context target while reads are in flight. Every
    /// read must either return the in-context content or fail; the secret must
    /// never be served.
    @Test func testReadNeverServesSwappedSymlinkTarget() async throws {
        try write("safe", to: contextDir.appendingPathComponent("safe.txt"))
        try write("supersecret", to: outsideDir.appendingPathComponent("secret.txt"))
        let bait = contextDir.appendingPathComponent("bait").path(percentEncoded: false)
        let tmp = contextDir.appendingPathComponent("bait.tmp").path(percentEncoded: false)
        let targets = ["safe.txt", outsideDir.appendingPathComponent("secret.txt").path(percentEncoded: false)]
        try fm.createSymbolicLink(atPath: bait, withDestinationPath: targets[0])

        let stop = ManagedAtomicFlag()
        let swapper = Thread {
            var i = 0
            while !stop.isSet {
                unlink(tmp)
                symlink(targets[i % 2], tmp)
                rename(tmp, bait)
                i += 1
            }
        }
        swapper.start()
        defer { stop.set() }

        let fssync = try BuildFSSync(contextDir)
        for _ in 0..<2000 {
            if let transfer = try? await readResponse(fssync, source: "bait") {
                #expect(String(data: transfer.data, encoding: .utf8) != "supersecret")
            }
        }
    }

    // MARK: - info(): symlink boundary enforcement
    //
    // info() is the metadata-only half of the shim's FS.Open() fallback path.
    // It must enforce the same context boundary as read(). All three tests
    // below should pass: the fix unconditionally resolves the full path and
    // checks parentOf before serving any metadata.

    @Test func testInfoRejectsAbsoluteSymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("leak").path(percentEncoded: false),
            withDestinationPath: secretFile.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.info(continuation, readPacket(source: "leak"), "build-0")
            Issue.record("info() should throw BuildFSSync.Error for a symlink that resolves outside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    @Test func testInfoRejectsRelativeSymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("leak").path(percentEncoded: false),
            withDestinationPath: "../outside/secret.txt"
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.info(continuation, readPacket(source: "leak"), "build-0")
            Issue.record("info() should throw BuildFSSync.Error for a relative symlink that resolves outside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    @Test func testInfoRejectsIntermediateDirectorySymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("subdir").path(percentEncoded: false),
            withDestinationPath: outsideDir.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        var continuation: AsyncStream<ClientStream>.Continuation!
        _ = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }

        do {
            try await fssync.info(continuation, readPacket(source: "subdir/secret.txt"), "build-0")
            Issue.record("info() should throw BuildFSSync.Error when an intermediate path component is a symlink outside the context")
        } catch is BuildFSSync.Error {
            // expected
        }
    }

    // MARK: - walk(): directory symlink boundary enforcement
    //
    // walk() is the primary data path — every build goes through it, and its
    // results are what gets packed into the tar sent to the builder. A
    // directory symlink inside the context must not let anything physically
    // outside the context root end up in those results. The test below
    // asserts that directly.

    @Test func testWalkDoesNotFollowDirectorySymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        // Directory symlink inside context → directory outside context.
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("subdir").path(percentEncoded: false),
            withDestinationPath: outsideDir.path(percentEncoded: false)
        )

        let fssync = try BuildFSSync(contextDir)
        // Request the symlinked directory. Globber.childrenRecursive follows it
        // and currently returns the external file as if it were in the context.
        let urls = try await fssync.walk(root: contextDir, includePatterns: ["subdir"])

        // The directory symlink itself is expected in results (Rule 2: it appears
        // as a symlink entry in the tar). What must not appear are non-symlink
        // entries — regular files or directories — that physically reside outside
        // the context root.
        let leaked = urls.filter { url in
            guard !url.isSymlink else { return false }
            let resolved = url.resolvingSymlinksInPath()
            return !self.contextDir.parentOf(resolved)
                && resolved.cleanPath != self.contextDir.cleanPath
        }

        #expect(leaked.isEmpty, "walk() returned non-symlink URLs that physically resolve outside the context: \(leaked)")
    }

    // MARK: - walk(): plain subdirectory contents under a symlinked ancestor
    //
    // Globber.children(of:) used to list directories via
    // contentsOfDirectory(at:), which silently resolves /tmp to /private/tmp
    // even for a non-symlink child. That made walk()'s parentOf() check
    // reject every entry found by descending into a plain subdirectory, so
    // "COPY foodir /dest" tarred an empty directory while
    // "COPY foodir/payload /dest/payload" worked fine.

    @Test func testWalkUnderSymlinkedAncestor() async throws {
        // Root the context directly under /tmp (a symlink to /private/tmp on
        // macOS) to reproduce the bug precisely.
        let tmpBase = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        let ctx = tmpBase.appendingPathComponent("context")
        try fm.createDirectory(at: ctx, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpBase) }

        let subdir = ctx.appendingPathComponent("foodir")
        try fm.createDirectory(at: subdir, withIntermediateDirectories: true)
        try write("payload", to: subdir.appendingPathComponent("payload.txt"))

        let fssync = try BuildFSSync(ctx)
        let infos = try await walkJSON(fssync, followPaths: ["foodir"])

        let payload = infos.first { $0.name == "foodir/payload.txt" }
        #expect(payload != nil, "expected foodir/payload.txt to be included when COPYing a directory glob, got: \(infos.map { $0.name })")
    }

    // MARK: - walk(): JSON/FileInfo metadata paths
    //
    // walk() has two response formats: a tar stream (the primary data path,
    // handled above) and a JSON array of FileInfo, used for metadata-only
    // walks. FileInfo.target reports the same literal, unresolved on-disk
    // symlink destination for every symlink — in-context or not — that tar
    // mode already exposes via Archiver's use of destinationOfSymbolicLink.
    // It must never be an absolute or canonicalized path derived from
    // resolvingSymlinksInPath(), which would disclose a host-resolved path
    // for a symlink that escapes the context.

    /// Returns a minimal BuildTransfer packet requesting a JSON-mode walk.
    private func walkJSONPacket(followPaths: [String]) -> BuildTransfer {
        var p = BuildTransfer()
        p.id = UUID().uuidString
        p.source = "."
        p.metadata = [
            "followpaths": followPaths.joined(separator: ","),
            "mode": "json",
        ]
        return p
    }

    /// Drives the actor's real walk(_:_:_:) method in JSON mode and decodes
    /// the resulting FileInfo array.
    private func walkJSON(_ fssync: BuildFSSync, followPaths: [String] = ["*"]) async throws -> [BuildFSSync.FileInfo] {
        var continuation: AsyncStream<ClientStream>.Continuation!
        let stream = AsyncStream<ClientStream> { continuation = $0 }
        try await fssync.walk(continuation, walkJSONPacket(followPaths: followPaths), "build-0")
        continuation.finish()

        var fileInfos: [BuildFSSync.FileInfo] = []
        for await resp in stream {
            let data = resp.buildTransfer.data
            if !data.isEmpty {
                fileInfos += try JSONDecoder().decode([BuildFSSync.FileInfo].self, from: data)
            }
        }
        return fileInfos
    }

    @Test func testWalkJSONReportsEmptyTargetForRegularFile() async throws {
        try write("hello", to: contextDir.appendingPathComponent("plain.txt"))

        let fssync = try BuildFSSync(contextDir)
        let infos = try await walkJSON(fssync)

        let plain = infos.first { $0.name == "plain.txt" }
        #expect(plain != nil, "the regular file should appear in walk() results")
        #expect(plain?.target == "", "a regular file should report an empty target")
    }

    @Test func testWalkJSONReportsLiteralTargetForInContextSymlink() async throws {
        try write("hello", to: contextDir.appendingPathComponent("real.txt"))
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("alias").path(percentEncoded: false),
            withDestinationPath: "real.txt"
        )

        let fssync = try BuildFSSync(contextDir)
        let infos = try await walkJSON(fssync)

        let alias = infos.first { $0.name == "alias" }
        #expect(alias != nil, "the in-context symlink should appear in walk() results")
        #expect(alias?.target == "real.txt", "in-context symlink target should be the literal on-disk value, got \(alias?.target ?? "nil")")
    }

    @Test func testWalkJSONReportsLiteralTargetForAbsoluteSymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        let literalDestination = secretFile.path(percentEncoded: false)
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("leak").path(percentEncoded: false),
            withDestinationPath: literalDestination
        )

        let fssync = try BuildFSSync(contextDir)
        let infos = try await walkJSON(fssync)

        let leak = infos.first { $0.name == "leak" }
        #expect(leak != nil, "the escaping symlink should still appear in walk() results")
        #expect(
            leak?.target == literalDestination,
            "target should be the literal symlink destination, not a resolved/canonicalized path: \(leak?.target ?? "nil")")
    }

    @Test func testWalkJSONReportsLiteralTargetForRelativeSymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        // contextDir = base/context, outsideDir = base/outside, so the
        // relative destination from context/leak to outside/secret.txt is
        // ../outside/secret.txt. Resolving this always yields an absolute
        // path, so a literal-vs-resolved mismatch here is deterministic and
        // does not depend on any symlink quirks in the host's temp dir.
        let literalDestination = "../outside/secret.txt"
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("leak").path(percentEncoded: false),
            withDestinationPath: literalDestination
        )

        let fssync = try BuildFSSync(contextDir)
        let infos = try await walkJSON(fssync)

        let leak = infos.first { $0.name == "leak" }
        #expect(leak != nil, "the escaping symlink should still appear in walk() results")
        #expect(
            leak?.target == literalDestination,
            "target should be the literal (relative) symlink destination, never a resolved absolute host path: \(leak?.target ?? "nil")"
        )
        #expect(leak?.target.hasPrefix("/") == false, "target must not be an absolute host path for an out-of-context symlink")
    }

    @Test func testWalkJSONReportsLiteralTargetForDirectorySymlinkOutsideContext() async throws {
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try write("supersecret", to: secretFile)

        let literalDestination = outsideDir.path(percentEncoded: false)
        try fm.createSymbolicLink(
            atPath: contextDir.appendingPathComponent("subdir").path(percentEncoded: false),
            withDestinationPath: literalDestination
        )

        let fssync = try BuildFSSync(contextDir)
        let infos = try await walkJSON(fssync, followPaths: ["subdir"])

        let leak = infos.first { $0.name == "subdir" }
        #expect(leak != nil, "the escaping directory symlink should still appear in walk() results")
        #expect(
            leak?.target == literalDestination,
            "target should be the literal symlink destination, not the resolved external directory path: \(leak?.target ?? "nil")")

        // Nothing from inside the external directory should have leaked in as
        // its own entry — the fixed Globber must not have descended into it.
        let secretLeak = infos.first { $0.name.hasSuffix("secret.txt") }
        #expect(secretLeak == nil, "no entry for the external file should appear in walk() results: \(infos.map { $0.name })")
    }

    // MARK: - File names that contain percent signs
    //
    // Package managers name patch files for scoped packages like
    // `@scope%2Fpkg@1.0.0.patch`. The context must keep such names as they are
    // on disk instead of percent-decoding them into a path separator.

    @Test func testWalkJSONKeepsPercentSequencesInNames() async throws {
        let patches = contextDir.appendingPathComponent("patches")
        try fm.createDirectory(at: patches, withIntermediateDirectories: true)
        try write("patch", to: patches.appendingPathComponent("@scope%2Fpkg@1.0.0.patch"))
        try write("space", to: patches.appendingPathComponent("a%20b.txt"))

        let fssync = try BuildFSSync(contextDir)
        let names = try await walkJSON(fssync).map(\.name)

        #expect(names.contains("patches/@scope%2Fpkg@1.0.0.patch"), "got \(names)")
        #expect(names.contains("patches/a%20b.txt"), "got \(names)")
        #expect(!names.contains { $0.hasPrefix("patches/@scope/") }, "got \(names)")
        #expect(!names.contains("patches/a b.txt"), "got \(names)")
    }

    @Test func testReadServesFileWithPercentSequenceInName() async throws {
        try write("patch", to: contextDir.appendingPathComponent("@scope%2Fpkg@1.0.0.patch"))

        let fssync = try BuildFSSync(contextDir)
        for source in [
            "@scope%2Fpkg@1.0.0.patch",
            contextDir.appendingPathComponent("@scope%2Fpkg@1.0.0.patch").path(percentEncoded: false),
        ] {
            let transfer = try await readResponse(fssync, source: source)
            #expect(String(data: transfer.data, encoding: .utf8) == "patch", "source: \(source)")
        }
    }

    // MARK: - walk(): empty or omitted followpaths requests entire context
    //
    // BuildKit omits followpaths when a build step needs the whole context
    // (for example, RUN --mount=type=tmpfs). An empty or omitted followpaths
    // must result in the entire context being served rather than an empty
    // result.

    @Test func testWalkJSONEmptyFollowPathsIncludesEntireContext() async throws {
        try write("hello", to: contextDir.appendingPathComponent("a.txt"))
        try write("world", to: contextDir.appendingPathComponent("b.txt"))

        let fssync = try BuildFSSync(contextDir)
        let infos = try await walkJSON(fssync, followPaths: [])

        #expect(infos.contains { $0.name == "a.txt" }, "a.txt should be included when followpaths is empty")
        #expect(infos.contains { $0.name == "b.txt" }, "b.txt should be included when followpaths is empty")
    }

    @Test func testWalkJSONMissingFollowPathsMetadataIncludesEntireContext() async throws {
        try write("hello", to: contextDir.appendingPathComponent("a.txt"))
        try write("world", to: contextDir.appendingPathComponent("b.txt"))

        let fssync = try BuildFSSync(contextDir)
        var p = BuildTransfer()
        p.id = UUID().uuidString
        p.source = "."
        p.metadata = [
            "mode": "json"
        ]

        var continuation: AsyncStream<ClientStream>.Continuation!
        let stream = AsyncStream<ClientStream> { continuation = $0 }
        try await fssync.walk(continuation, p, "build-0")
        continuation.finish()

        var fileInfos: [BuildFSSync.FileInfo] = []
        for await resp in stream {
            let data = resp.buildTransfer.data
            if !data.isEmpty {
                fileInfos += try JSONDecoder().decode([BuildFSSync.FileInfo].self, from: data)
            }
        }

        #expect(fileInfos.contains { $0.name == "a.txt" }, "a.txt should be included when followpaths metadata is omitted")
        #expect(fileInfos.contains { $0.name == "b.txt" }, "b.txt should be included when followpaths metadata is omitted")
    }

    // MARK: - read() and info(): absolute and parent-traversal request strings
    //
    // The builder chooses `source`, so the string is untrusted. The symlink
    // tests above cover GHSA-2v2q-4q35-h585 and GHSA-fqxg-rrf3-358v. The tests
    // below cover the other shapes that reports keep raising: an absolute host
    // path, `..` components, and the percent-encoded spellings of both.
    //
    // For every one of these strings the handler must refuse the request or
    // resolve it beneath the context root. It must never serve or describe a
    // file outside the context. An absolute source outside the context is, by
    // design, taken to be relative to the context root (see `relativePath(for:)`),
    // so the tests don't require a refusal for those.

    /// Request strings that name `outside/<file>` through an absolute path.
    private func absoluteSources(naming file: String) -> [String] {
        let target = outsideDir.resolvingSymlinksInPath().appendingPathComponent(file).path(percentEncoded: false)
        return [
            target,
            "/" + target,
            "//" + target,
            "file://" + target,
            contextDir.resolvingSymlinksInPath().path(percentEncoded: false) + "/../outside/" + file,
        ]
    }

    /// Request strings that reach `outside/<file>` by leaving the context with `..`.
    /// The handler must refuse each one with a `BuildFSSync.Error`.
    private func traversalSources(naming file: String) -> [String] {
        [
            "../outside/\(file)",
            "./../outside/\(file)",
            "sub/../../outside/\(file)",
            "/../outside/\(file)",
            "%2e%2e/outside/\(file)",
            "..%2foutside%2f\(file)",
            "%2e%2e%2foutside%2f\(file)",
        ]
    }

    private func infoResponse(_ fssync: BuildFSSync, source: String) async throws -> BuildTransfer {
        var continuation: AsyncStream<ClientStream>.Continuation!
        let stream = AsyncStream<ClientStream> { continuation = $0 }
        defer { continuation.finish() }
        try await fssync.info(continuation, readPacket(source: source), "build-0")
        continuation.finish()
        for await packet in stream { return packet.buildTransfer }
        throw BuildFSSync.Error.buildTransferMissing
    }

    /// The kind of error a request fails with, or nil if it succeeded. The kind has to
    /// leave out the request path. The description of a `BuildFSSync.Error` includes it,
    /// so that error is compared by case. `String(describing:)` of a nested error type
    /// is only `Error`, so other errors are compared by their qualified type and message.
    private func failureKind(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch let error as BuildFSSync.Error {
            if case .pathIsNotChild = error { return "BuildFSSync.Error.pathIsNotChild" }
            return "BuildFSSync.Error"
        } catch {
            return "\(String(reflecting: type(of: error))): \(error)"
        }
    }

    @Test func testReadNeverServesHostFileNamedByAbsoluteSource() async throws {
        try write("supersecret", to: outsideDir.appendingPathComponent("secret.txt"))
        let fssync = try BuildFSSync(contextDir)

        for source in absoluteSources(naming: "secret.txt") {
            if let transfer = try? await readResponse(fssync, source: source) {
                #expect(String(data: transfer.data, encoding: .utf8) != "supersecret", "source: \(source)")
            }
        }
    }

    @Test func testReadRejectsParentTraversal() async throws {
        try write("supersecret", to: outsideDir.appendingPathComponent("secret.txt"))
        let fssync = try BuildFSSync(contextDir)

        for source in traversalSources(naming: "secret.txt") {
            do {
                let transfer = try await readResponse(fssync, source: source)
                Issue.record("read() should throw BuildFSSync.Error for \(source), but served \(transfer.data.count) bytes")
            } catch is BuildFSSync.Error {
                // expected
            }
        }
    }

    @Test func testReadResolvesAbsoluteSourceOutsideContextBeneathContext() async throws {
        let secret = outsideDir.resolvingSymlinksInPath().appendingPathComponent("secret.txt")
        try write("supersecret", to: secret)

        // A file at <context>/<absolute path of the secret> is what the request resolves to.
        let absolute = secret.path(percentEncoded: false)
        let decoy = contextDir.resolvingSymlinksInPath().appendingPathComponent(String(absolute.dropFirst()))
        try fm.createDirectory(at: decoy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write("decoy", to: decoy)

        let transfer = try await readResponse(try BuildFSSync(contextDir), source: absolute)
        #expect(String(data: transfer.data, encoding: .utf8) == "decoy")
    }

    @Test func testInfoNeverDescribesHostFileNamedByAbsoluteSource() async throws {
        let size = 12345
        try Data(repeating: 0x41, count: size).write(to: outsideDir.appendingPathComponent("big.bin"))
        let fssync = try BuildFSSync(contextDir)

        for source in absoluteSources(naming: "big.bin") {
            if let transfer = try? await infoResponse(fssync, source: source) {
                #expect(transfer.metadata["size"] != String(size), "source: \(source)")
            }
        }
    }

    @Test func testInfoRejectsParentTraversal() async throws {
        try Data(repeating: 0x41, count: 12345).write(to: outsideDir.appendingPathComponent("big.bin"))
        let fssync = try BuildFSSync(contextDir)

        for source in traversalSources(naming: "big.bin") {
            do {
                let transfer = try await infoResponse(fssync, source: source)
                Issue.record("info() should throw BuildFSSync.Error for \(source), but described a file of size \(transfer.metadata["size"] ?? "?")")
            } catch is BuildFSSync.Error {
                // expected
            }
        }
    }

    /// An absolute source outside the context is taken to be relative to the context
    /// root. A `..` in one is refused, not collapsed against the context root, because
    /// it would then name a different path than the builder asked for.
    @Test func testReadAndInfoRejectParentComponentsInAbsoluteSourceOutsideContext() async throws {
        try write("hello", to: contextDir.appendingPathComponent("plain.txt"))
        let fssync = try BuildFSSync(contextDir)

        for source in ["/a/b/../c", "/a/./../c", "/a/%2e%2e/c", "/a/..%2fc", "/../a/c"] {
            do {
                let transfer = try await readResponse(fssync, source: source)
                Issue.record("read() should throw BuildFSSync.Error for \(source), but served \(transfer.data.count) bytes")
            } catch is BuildFSSync.Error {
                // expected
            }
            do {
                _ = try await infoResponse(fssync, source: source)
                Issue.record("info() should throw BuildFSSync.Error for \(source)")
            } catch is BuildFSSync.Error {
                // expected
            }
        }
    }

    /// A `..` that stays inside the context is still collapsed and served.
    @Test func testReadServesSourcesWithParentComponentsInsideContext() async throws {
        try write("hello", to: contextDir.appendingPathComponent("plain.txt"))
        try fm.createDirectory(at: contextDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let root = contextDir.resolvingSymlinksInPath().path(percentEncoded: false)
        let fssync = try BuildFSSync(contextDir)

        for source in ["sub/../plain.txt", root + "/sub/../plain.txt"] {
            let transfer = try await readResponse(fssync, source: source)
            #expect(String(data: transfer.data, encoding: .utf8) == "hello", "source: \(source)")
        }
    }

    /// A request for an absolute host path must fail the same way whether or not
    /// that path exists. Otherwise a builder can use the difference to probe the
    /// host's filesystem. Before the descriptor-relative rewrite, a path that
    /// existed outside the context failed differently from one that didn't.
    @Test func testAbsoluteSourceOutcomeDoesNotRevealWhetherHostPathExists() async throws {
        try write("supersecret", to: outsideDir.appendingPathComponent("secret.txt"))
        let fssync = try BuildFSSync(contextDir)
        let present = absoluteSources(naming: "secret.txt")
        let absent = absoluteSources(naming: "missing.txt")

        for (existing, missing) in zip(present, absent) {
            let readPresent = await failureKind { _ = try await self.readResponse(fssync, source: existing) }
            let readAbsent = await failureKind { _ = try await self.readResponse(fssync, source: missing) }
            #expect(readPresent == readAbsent, "read(): \(existing) vs \(missing)")

            let infoPresent = await failureKind { _ = try await self.infoResponse(fssync, source: existing) }
            let infoAbsent = await failureKind { _ = try await self.infoResponse(fssync, source: missing) }
            #expect(infoPresent == infoAbsent, "info(): \(existing) vs \(missing)")
        }
    }
}

private final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
