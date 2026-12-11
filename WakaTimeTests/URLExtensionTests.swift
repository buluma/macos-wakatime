import XCTest
@testable import WakaTime

final class URLExtensionTests: XCTestCase {
    func testAddsHTTPSWhenSchemeIsMissing() {
        let url = URL(stringWithoutScheme: "github.com/buluma/macos-wakatime")

        XCTAssertEqual(url?.absoluteString, "https://github.com/buluma/macos-wakatime")
        XCTAssertEqual(url?.host, "github.com")
    }

    func testKeepsExistingHTTPSScheme() {
        let url = URL(stringWithoutScheme: "https://github.com/buluma")

        XCTAssertEqual(url?.absoluteString, "https://github.com/buluma")
        XCTAssertEqual(url?.host, "github.com")
    }

    func testKeepsExistingHTTPScheme() {
        let url = URL(stringWithoutScheme: "http://localhost:8080/path")

        XCTAssertEqual(url?.absoluteString, "http://localhost:8080/path")
        XCTAssertEqual(url?.host, "localhost")
        XCTAssertEqual(url?.port, 8080)
    }

    func testMatchesSchemeCaseInsensitively() {
        for string in ["HTTPS://github.com/x", "Http://github.com/x", "hTtPs://github.com/x"] {
            let url = URL(stringWithoutScheme: string)

            XCTAssertEqual(url?.host, "github.com", string)
            XCTAssertFalse(url?.absoluteString.hasPrefix("https://http") ?? true, string)
        }
    }

    func testOnlyMatchesSchemeAtStart() {
        let url = URL(stringWithoutScheme: "example.com/?next=https://github.com")

        XCTAssertEqual(url?.host, "example.com")
    }

    func testDomainFromUrlHandlesAddressWithScheme() {
        XCTAssertEqual(MonitoringManager.domainFromUrl("https://www.github.com/buluma"), "github.com")
        XCTAssertEqual(MonitoringManager.domainFromUrl("http://localhost:3000/"), "localhost:3000")
    }

    func testDomainFromUrlStripsOnlyLiteralWWWDotPrefix() {
        XCTAssertEqual(MonitoringManager.domainFromUrl("www.github.com/buluma"), "github.com")
        XCTAssertEqual(MonitoringManager.domainFromUrl("www2.example.gov/page"), "www2.example.gov")
        XCTAssertEqual(MonitoringManager.domainFromUrl("www-01.ibm.com/support"), "www-01.ibm.com")
        XCTAssertEqual(MonitoringManager.domainFromUrl("wwwhatsnew.com"), "wwwhatsnew.com")
    }
}
