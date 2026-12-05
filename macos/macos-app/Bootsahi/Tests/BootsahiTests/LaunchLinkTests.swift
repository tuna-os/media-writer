// SPDX-License-Identifier: Apache-2.0
// Copyright TunaOS contributors.
//
// Copied from tuna-os/iso-builder desktop/macos/Tests/MediaWriterCoreTests/LaunchLinkTests.swift
// (b7774cf) under the Apache License, Version 2.0 (see LICENSE-APACHE-2.0 at
// the root of this Swift package). Modified in Bootsahi: cell and digest links.
// Distributed as part of Bootsahi (Escape Hatch for macOS, GPL-3.0).

import Foundation
@testable import MediaWriterCore
import XCTest

final class LaunchLinkTests: XCTestCase {
    private func url(_ string: String) -> URL { URL(string: string)! }

    func testValidTargetIDs() throws {
        for id in ["yellowfin:gnome:linux/amd64", "albacore:gnome-hwe:linux/amd64/v2", "flounder-sid:xfce:linux/arm64"] {
            XCTAssertEqual(try LaunchLink.targetID(id), id)
        }
    }

    func testInvalidTargetIDs() {
        for id in ["", "yellowfin", "yellowfin:gnome", "yellowfin:gnome:linux", "Yellowfin:gnome:linux/amd64",
                   "yellowfin:gnome:linux/amd64 ", "yellowfin:gnome:linux/amd64\n", "--fake-helper",
                   "../../etc:passwd:linux/amd64", "a:b:c/d:e"] {
            XCTAssertThrowsError(try LaunchLink.targetID(id), id) {
                XCTAssertEqual($0 as? LaunchLink.Failure, .invalidTargetID, id)
            }
        }
    }

    func testURLEncodedLink() throws {
        XCTAssertEqual(
            try LaunchLink.targetID(from: url("tunaos-media-writer://build?target=yellowfin%3Agnome%3Alinux%2Famd64")),
            "yellowfin:gnome:linux/amd64")
        XCTAssertEqual(
            try LaunchLink.targetID(from: url("tunaos-media-writer://build?target=albacore%3Agnome-hwe%3Alinux%2Famd64%2Fv2")),
            "albacore:gnome-hwe:linux/amd64/v2")
    }

    func testUnencodedTrailingSlashAndCase() throws {
        for link in ["tunaos-media-writer://build?target=yellowfin:gnome:linux/amd64",
                     "tunaos-media-writer://build/?target=yellowfin%3Agnome%3Alinux%2Famd64",
                     "TUNAOS-MEDIA-WRITER://BUILD?target=yellowfin%3Agnome%3Alinux%2Famd64"] {
            XCTAssertEqual(try LaunchLink.targetID(from: url(link)), "yellowfin:gnome:linux/amd64", link)
        }
    }

    func testRefusedLinks() {
        let cases: [(String, LaunchLink.Failure)] = [
            ("https://iso.tunaos.org/?target=yellowfin%3Agnome%3Alinux%2Famd64", .notALink),
            ("file:///Users/u/build-request.json", .notALink),
            ("tunaos-media-writer://write?target=yellowfin%3Agnome%3Alinux%2Famd64", .unknownAction),
            ("tunaos-media-writer://build/extra?target=yellowfin%3Agnome%3Alinux%2Famd64", .unknownAction),
            ("tunaos-media-writer://build", .missingTarget),
            ("tunaos-media-writer://build?target=", .missingTarget),
            ("tunaos-media-writer://build?target=a%3Ab%3Alinux%2Famd64&target=c%3Ad%3Alinux%2Famd64", .missingTarget),
            ("tunaos-media-writer://build?target=not-a-target", .invalidTargetID),
            ("tunaos-media-writer://build?target=yellowfin%3Agnome%3Alinux%2Famd64%0A", .invalidTargetID),
        ]
        for (link, expected) in cases {
            XCTAssertThrowsError(try LaunchLink.targetID(from: url(link)), link) {
                XCTAssertEqual($0 as? LaunchLink.Failure, expected, link)
            }
        }
    }

    // MARK: Cell links (…&cell=REF&digest=sha256:…)

    private let digest = "sha256:" + String(repeating: "0123456789abcdef", count: 4)

    func testCellAndDigestAreParsed() throws {
        let link = try LaunchLink.parse(url(
            "tunaos-media-writer://build?target=bonito%3Agnome%3Alinux%2Famd64"
                + "&cell=ghcr.io%2Ftuna-os%2Finstaller-medium%3Abonito-gnome&digest=\(digest)"))
        XCTAssertEqual(link, LaunchLink.Link(
            target: "bonito:gnome:linux/amd64", cell: "ghcr.io/tuna-os/installer-medium:bonito-gnome", digest: digest))
    }

    func testCellWithoutDigestAndPlainLink() throws {
        XCTAssertEqual(
            try LaunchLink.parse(url("tunaos-media-writer://build?target=bonito%3Agnome%3Alinux%2Famd64&cell=ghcr.io%2Fx%3Ay")),
            LaunchLink.Link(target: "bonito:gnome:linux/amd64", cell: "ghcr.io/x:y"))
        XCTAssertEqual(
            try LaunchLink.parse(url("tunaos-media-writer://build?target=bonito%3Agnome%3Alinux%2Famd64")),
            LaunchLink.Link(target: "bonito:gnome:linux/amd64"))
    }

    /// PROTOCOL.md's three extra refusals for cell links, plus a cell that is
    /// not a single reference. A refused link selects nothing.
    func testRefusedCellLinks() {
        let base = "tunaos-media-writer://build?target=bonito%3Agnome%3Alinux%2Famd64"
        let cases: [(String, LaunchLink.Failure)] = [
            (base + "&cell=a&cell=b", .invalidCell),
            (base + "&cell=a&digest=\(digest)&digest=\(digest)", .invalidCell),
            (base + "&digest=\(digest)", .digestWithoutCell),
            (base + "&cell=a&digest=sha256:abc", .invalidDigest),
            (base + "&cell=a&digest=md5:" + String(repeating: "0", count: 64), .invalidDigest),
            (base + "&cell=a&digest=sha256:" + String(repeating: "g", count: 64), .invalidDigest),
            (base + "&cell=a%20b", .invalidCell),
            (base + "&cell=a%3Fb", .invalidCell),
            ("tunaos-media-writer://build?cell=a", .missingTarget),
        ]
        for (link, expected) in cases {
            XCTAssertThrowsError(try LaunchLink.parse(url(link)), link) {
                XCTAssertEqual($0 as? LaunchLink.Failure, expected, link)
            }
        }
    }
}
