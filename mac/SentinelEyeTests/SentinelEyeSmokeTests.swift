import Foundation
import SentinelCore
import XCTest

final class SentinelEyeSmokeTests: XCTestCase {
    func testAppInfoPlistRequiredKeys() {
        guard let info = Bundle.main.infoDictionary else {
            XCTFail("Host app Bundle.main.infoDictionary is nil")
            return
        }

        XCTAssertEqual(
            info["LSMultipleInstancesProhibited"] as? Bool,
            true,
            "Info.plist must set LSMultipleInstancesProhibited to true (AC-107)"
        )

        XCTAssertEqual(
            info["LSMinimumSystemVersion"] as? String,
            "26.0",
            "Info.plist must set LSMinimumSystemVersion to 26.0 (AC-901)"
        )

        let localNetworkDescription = info["NSLocalNetworkUsageDescription"] as? String
        XCTAssertNotNil(
            localNetworkDescription,
            "Info.plist must contain NSLocalNetworkUsageDescription"
        )
        XCTAssertFalse(
            (localNetworkDescription ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "NSLocalNetworkUsageDescription must be non-empty"
        )
    }

    func testSentinelCorePlaybackFrameParserAccessible() {
        XCTAssertNil(
            PlaybackFrameParser.parse(Data()),
            "PlaybackFrameParser should be accessible from SentinelCore and reject empty input"
        )
    }
}
