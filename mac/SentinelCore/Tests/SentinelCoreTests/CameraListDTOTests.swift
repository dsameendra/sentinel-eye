import Foundation
import Testing
@testable import SentinelCore

@Suite struct CameraListDTOTests {
    /// The stub's redacted body is what the UI tests sign in against; its camera list has to be readable.
    @Test func theStubsRedactedSettingsNameTheirCameras() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("../../../../tools/stub_routes/core.json").standardized
        let routes = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        let route = try #require(routes.first {
            $0["path"] as? String == "/api/settings" && $0["when"] as? [String] == ["settings:redacted"]
        })
        let body = try JSONSerialization.data(withJSONObject: try #require(route["body"]))

        let list = try JSONDecoder().decode(CameraListDTO.self, from: body)
        #expect(list.channels.map(\.channel) == [1, 2, 3, 4])
        #expect(list.channels.allSatisfy { $0.enabled && $0.subPath.isEmpty && $0.playbackPath.isEmpty })
    }
}
