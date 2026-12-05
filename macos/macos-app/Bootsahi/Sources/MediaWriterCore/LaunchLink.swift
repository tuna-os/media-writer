// SPDX-License-Identifier: Apache-2.0
// Copyright TunaOS contributors.
//
// Copied from tuna-os/iso-builder desktop/macos/Sources/MediaWriterCore/LaunchLink.swift
// (b7774cf) under the Apache License, Version 2.0 (see LICENSE-APACHE-2.0 at
// the root of this Swift package). Modified in Bootsahi: the target id check
// needs no regular expression, and `parse` returns target, cell and digest.
// Distributed as part of Bootsahi (Escape Hatch for macOS, GPL-3.0).

import Foundation

/// Links from iso.tunaos.org that open the app on a catalog target
/// (helper/PROTOCOL.md, "Opening the app on a target"):
///
///     Bootsahi --target yellowfin:gnome:linux/amd64
///     tunaos-media-writer://build?target=yellowfin%3Agnome%3Alinux%2Famd64
///     tunaos-media-writer://build?target=…&cell=REF&digest=sha256:…
///
/// Only the form is checked here; whether the catalog offers the target is
/// `FlowAction.openTarget`'s decision.
public enum LaunchLink {
    public static let scheme = "tunaos-media-writer"
    public static let action = "build"

    public enum Failure: Error, Equatable {
        case notALink
        case unknownAction
        case missingTarget
        case invalidTargetID
        case invalidCell
        case invalidDigest
        case digestWithoutCell
    }

    /// A parsed build link. `cell` and `digest` are "" when absent.
    public struct Link: Equatable, Sendable {
        public var target: String
        public var cell: String
        public var digest: String

        public init(target: String, cell: String = "", digest: String = "") {
            self.target = target
            self.cell = cell
            self.digest = digest
        }
    }

    /// The whole link: target, and the optional cell and digest.
    public static func parse(_ url: URL) throws -> Link {
        let target = try targetID(from: url)
        let (cell, digest) = try cellAndDigest(from: url)
        return Link(target: target, cell: cell, digest: digest)
    }

    /// The `--target` value, checked for the shape of a catalog target id:
    /// `base:desktop:os/arch[/variant]`, lower-case `a-z 0-9 . _ -`.
    public static func targetID(_ value: String) throws -> String {
        guard isTargetID(value) else { throw Failure.invalidTargetID }
        return value
    }

    private static func isTargetID(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, isName(parts[0]), isName(parts[1]) else { return false }
        let platform = parts[2].split(separator: "/", omittingEmptySubsequences: false)
        guard platform.count >= 2,
              !platform[0].isEmpty,
              platform[0].unicodeScalars.allSatisfy(isLowerAlnum)
        else { return false }
        return platform.dropFirst().allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy(isNameScalar)
        }
    }

    /// `[a-z0-9][a-z0-9._-]*`
    private static func isName(_ part: Substring) -> Bool {
        guard let first = part.unicodeScalars.first, isLowerAlnum(first) else { return false }
        return part.unicodeScalars.allSatisfy(isNameScalar)
    }

    private static func isLowerAlnum(_ scalar: Unicode.Scalar) -> Bool {
        (0x61...0x7A).contains(scalar.value) || (0x30...0x39).contains(scalar.value) // a-z 0-9
    }

    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        isLowerAlnum(scalar) || scalar.value == 0x2E || scalar.value == 0x5F || scalar.value == 0x2D // . _ -
    }

    /// The target id of a `tunaos-media-writer://build?target=ID` link.
    public static func targetID(from url: URL) throws -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme
        else { throw Failure.notALink }
        guard parts.host?.lowercased() == action, parts.path.isEmpty || parts.path == "/" else {
            throw Failure.unknownAction
        }
        let values = (parts.queryItems ?? []).filter { $0.name == "target" }.compactMap(\.value)
        guard values.count == 1, !values[0].isEmpty else { throw Failure.missingTarget }
        return try targetID(values[0])
    }

    /// The optional `cell` and `digest` of a build link ("" when absent).
    ///
    /// A cell names the prepared installer image to fetch instead of
    /// building. A digest pins its manifest; the staged image is refused if
    /// its manifest differs. Mirrors the Linux app's `launch.cell_and_digest`.
    public static func cellAndDigest(from url: URL) throws -> (cell: String, digest: String) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme
        else { throw Failure.notALink }
        let cells = (parts.queryItems ?? []).filter { $0.name == "cell" }.compactMap(\.value)
        let digests = (parts.queryItems ?? []).filter { $0.name == "digest" }.compactMap(\.value)
        guard cells.count <= 1, digests.count <= 1 else { throw Failure.invalidCell }
        let cell = cells.first ?? "", digest = digests.first ?? ""
        if cell.contains(where: \.isWhitespace) || cell.contains("?") || cell.contains("#") || cell.count > 1024 {
            throw Failure.invalidCell
        }
        if !digest.isEmpty {
            guard digest.hasPrefix("sha256:"),
                  digest.count == 7 + 64,
                  digest.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit })
            else { throw Failure.invalidDigest }
            guard !cell.isEmpty else { throw Failure.digestWithoutCell }
        }
        return (cell, digest)
    }
}
