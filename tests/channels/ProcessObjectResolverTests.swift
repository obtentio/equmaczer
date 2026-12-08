// equmaczer — Copyright (C) 2026 obtentio. Licensed under the GNU GPL v3 (see LICENSE).
import CoreAudio
import XCTest
@testable import equmaczer

final class ProcessObjectResolverTests: XCTestCase {
    func testResponsibleAppIsolatesSharedWebKitHelpers() {
        let entries: [ProcessObjectResolver.ProcessEntry] = [
            .init(objectID: 10, bundleID: "com.apple.WebKit.GPU", responsibleBundleID: "com.apple.Safari"),
            .init(objectID: 11, bundleID: "com.apple.WebKit.GPU", responsibleBundleID: "com.apple.mail"),
            .init(objectID: 12, bundleID: "com.spotify.client", responsibleBundleID: nil)
        ]

        XCTAssertEqual(
            ProcessObjectResolver.matchingObjectIDs(forBundleIDs: ["com.apple.Safari"], in: entries),
            [10]
        )
        XCTAssertEqual(
            ProcessObjectResolver.matchingObjectIDs(forBundleIDs: ["com.apple.mail"], in: entries),
            [11]
        )
        XCTAssertEqual(
            ProcessObjectResolver.matchingObjectIDs(forBundleIDs: ["com.spotify.client"], in: entries),
            [12]
        )
        // Explicit helper bundle ID still matches all helpers (backwards compatible).
        XCTAssertEqual(
            ProcessObjectResolver.matchingObjectIDs(forBundleIDs: ["com.apple.WebKit.GPU"], in: entries),
            [10, 11]
        )
    }

    func testEmptyWantedReturnsEmpty() {
        let entries: [ProcessObjectResolver.ProcessEntry] = [
            .init(objectID: 10, bundleID: "com.apple.Safari", responsibleBundleID: nil)
        ]
        XCTAssertTrue(ProcessObjectResolver.matchingObjectIDs(forBundleIDs: [], in: entries).isEmpty)
    }
}
