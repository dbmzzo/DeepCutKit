// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A transcript that can't be had says why, opened or refreshed: a missing file and a file
/// with no words were both "Something went wrong."
final class TranscriptFailureWordsTests: XCTestCase {
    func testAMissingOrEmptyFileSaysSo() {
        let generic = ErrorAlert.message(for: CocoaError(.featureUnsupported))
        let missing = ErrorAlert.message(for: TranscriptLoading.Failure.unavailable)
        let empty = ErrorAlert.message(for: TranscriptLoading.Failure.unreadable)
        XCTAssertNotEqual(missing, generic)
        XCTAssertNotEqual(empty, generic)
        XCTAssertTrue(missing.contains("isn’t there"))
    }
}
