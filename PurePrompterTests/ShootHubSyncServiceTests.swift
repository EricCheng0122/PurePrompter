import XCTest
@testable import PurePrompter

final class ShootHubSyncServiceTests: XCTestCase {
    func testNormalizeBaseURLFromBoardAndAPIEndpoints() throws {
        let expected = "https://shoot-hub-123.us-west1.run.app/s/abcToken99"

        XCTAssertEqual(
            try ShootHubSyncService.normalizeBaseURL("https://shoot-hub-123.us-west1.run.app/s/abcToken99"),
            expected
        )
        XCTAssertEqual(
            try ShootHubSyncService.normalizeBaseURL("https://shoot-hub-123.us-west1.run.app/s/abcToken99/"),
            expected
        )
        XCTAssertEqual(
            try ShootHubSyncService.normalizeBaseURL("https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days"),
            expected
        )
        XCTAssertEqual(
            try ShootHubSyncService.normalizeBaseURL("https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days/latest/prompter.json"),
            expected
        )
        XCTAssertEqual(
            try ShootHubSyncService.normalizeBaseURL("  https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days/1231/prompter.json  "),
            expected
        )
    }

    func testNormalizeBaseURLRejectsInvalidInputs() {
        XCTAssertThrowsError(try ShootHubSyncService.normalizeBaseURL(""))
        XCTAssertThrowsError(try ShootHubSyncService.normalizeBaseURL("not-a-url"))
        XCTAssertThrowsError(try ShootHubSyncService.normalizeBaseURL("https://shoot-hub-123.us-west1.run.app/"))
    }

    func testEndpointBuilders() throws {
        let base = "https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days/latest/prompter.json"
        let daysURL = try ShootHubSyncService.daysEndpointURL(baseURL: base)
        XCTAssertEqual(daysURL.absoluteString, "https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days")

        let latestURL = try ShootHubSyncService.prompterEndpointURL(baseURL: base, date: "latest")
        XCTAssertEqual(latestURL.absoluteString, "https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days/latest/prompter.json")

        let dayURL = try ShootHubSyncService.prompterEndpointURL(baseURL: base, date: "1231")
        XCTAssertEqual(dayURL.absoluteString, "https://shoot-hub-123.us-west1.run.app/s/abcToken99/api/days/1231/prompter.json")
    }

    func testDecodeDaysResponse() throws {
        let json = """
        {
          "days": [
            {
              "date": "1231",
              "fullDate": "20261231",
              "actors": "凯莉",
              "scriptCount": 13,
              "totalChars": 3681,
              "updatedAt": "2026-12-30T11:44:00.000Z"
            }
          ]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let decoded = try JSONDecoder().decode(ShootHubDaysResponse.self, from: data)
        XCTAssertEqual(decoded.days.count, 1)
        XCTAssertEqual(decoded.days[0].date, "1231")
        XCTAssertEqual(decoded.days[0].actors, "凯莉")
        XCTAssertEqual(decoded.days[0].scriptCount, 13)
    }
}
