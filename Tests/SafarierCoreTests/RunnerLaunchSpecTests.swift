import XCTest
@testable import SafarierCore

final class RunnerLaunchSpecTests: XCTestCase {
    private let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    func testRoundTripThroughArgumentsAndEnvironment() throws {
        let spec = RunnerLaunchSpec(
            profileID: id,
            startURL: URL(string: "https://example.com/a?b=1"),
            languages: ["en-US", "en"],
            timeZoneIdentifier: "America/Los_Angeles",
            probe: true
        )
        let env = spec.environment(inheriting: ["PATH": "/usr/bin", "TZ": "Asia/Shanghai"])
        XCTAssertEqual(env["TZ"], "America/Los_Angeles")
        XCTAssertEqual(env["PATH"], "/usr/bin")

        let parsed = try roundTrip(spec)
        XCTAssertEqual(parsed, spec)
    }

    /// 父进程残留的跟随代理结果（SAFARIER_GEO_*）不带进新的 Runner，其它变量照常继承。
    func testEnvironmentDropsStaleGeoVariables() {
        let env = RunnerLaunchSpec(profileID: id).environment(inheriting: [
            "PATH": "/usr/bin", "SAFARIER_HOME": "/tmp/h",
            "SAFARIER_GEO_RELAUNCHED": "1", "SAFARIER_GEO_COUNTRY": "JP", "SAFARIER_GEO_LANGUAGES": "ja-JP", "SAFARIER_GEO_TIMEZONE": "Asia/Tokyo",
        ])
        XCTAssertEqual(env, ["PATH": "/usr/bin", "SAFARIER_HOME": "/tmp/h"])
    }

    private func roundTrip(_ spec: RunnerLaunchSpec) throws -> RunnerLaunchSpec {
        try RunnerLaunchSpec.fromEnvironment(["SAFARIER_RUNNER": try JSONEncoder().encode(spec).base64EncodedString()])
    }

    func testPrivateLaunchData() throws {
        for spi: SPIFeatures? in [nil, [], .all] {
            let spec = RunnerLaunchSpec(profileID: id, spiOverride: spi)
            XCTAssertEqual(spec.arguments(), [])
            XCTAssertNil(spec.environment(inheriting: ["TZ": "UTC"])["TZ"])
            XCTAssertEqual(try roundTrip(spec), spec)
        }
        XCTAssertThrowsError(try RunnerLaunchSpec.fromEnvironment([:]))
        XCTAssertThrowsError(try RunnerLaunchSpec.fromEnvironment(["SAFARIER_RUNNER": "broken!"]))
    }

    func testOnlySystemDefaultsPassAsArguments() {
        let spec = RunnerLaunchSpec(profileID: id, languages: ["de-DE", "de"], probe: true)
        XCTAssertEqual(spec.arguments(), ["-AppleLanguages", "(\"de-DE\", \"de\")"])
        XCTAssertEqual(RunnerLaunchSpec.replacingAppleLanguages(["th-TH"], in: spec.arguments()),
                       ["-AppleLanguages", "(\"th-TH\")"])
    }
}
