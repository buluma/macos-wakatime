import XCTest
@testable import WakaTime

// Helium's address comes from Apple Events first, falling back to Accessibility. Incognito windows send nothing,
// and a denied permission or a hung browser is left alone for a while instead of being asked on every tick
// (WAKA-117).
final class ChromiumTabReaderTests: XCTestCase {
    private var clock = Date(timeIntervalSinceReferenceDate: 0)
    private var permissionStatus: OSStatus = noErr
    private var permissionChecks: [Bool] = []
    private var consentRequests = 0
    private var replies: [ChromiumTabReader.Property: ChromiumTabReader.Reply] = [:]
    private var sent: [ChromiumTabReader.Property] = []

    private func makeReader() -> ChromiumTabReader {
        ChromiumTabReader(
            now: { [unowned self] in self.clock },
            permission: { [unowned self] _, ask in
                self.permissionChecks.append(ask)
                return self.permissionStatus
            },
            requestConsent: { [unowned self] ask in
                self.consentRequests += 1
                ask()
            },
            send: { [unowned self] _, property in
                self.sent.append(property)
                return self.replies[property] ?? .value(nil)
            }
        )
    }

    private func normalTab(_ url: String) {
        replies = [.frontWindowMode: .value("normal"), .activeTabURL: .value(url)]
    }

    // MARK: - Address

    func testAddressDropsTheSchemeLikeTheAddressBar() {
        XCTAssertEqual(ChromiumTabReader.address(fromTabURL: "https://github.com/buluma/wakapi/pull/47"), "github.com/buluma/wakapi/pull/47")
        XCTAssertEqual(ChromiumTabReader.address(fromTabURL: "http://localhost:3000/summary"), "localhost:3000/summary")
        XCTAssertEqual(ChromiumTabReader.address(fromTabURL: "HTTPS://Example.com"), "Example.com")
    }

    func testAddressIgnoresPagesThatAreNotWebSites() {
        for url in ["chrome://newtab/", "about:blank", "file:///Users/x/a.html", "", "https://", nil] {
            XCTAssertNil(ChromiumTabReader.address(fromTabURL: url), "\(url ?? "nil")")
        }
    }

    func testTabAddressGivesTheSameDomainProjectAndCategoryAsTheAddressBar() {
        let address = ChromiumTabReader.address(fromTabURL: "https://www.github.com/buluma/macos-wakatime/pull/18")
        let tab = MonitoringManager.browserCapture(
            tab: .url(address ?? ""),
            accessibilityUrl: { nil },
            isAllowed: { _ in true },
            domainPreference: .domain,
            language: { _ in nil }
        )
        let addressBar = MonitoringManager.browserCapture(
            url: "github.com/buluma/macos-wakatime/pull/18",
            isAllowed: { _ in true },
            domainPreference: .domain,
            language: { _ in nil }
        )

        XCTAssertEqual(tab, addressBar)
        XCTAssertEqual(tab, .captured(HeartbeatData(
            entity: "github.com",
            entityType: .domain,
            project: "macos-wakatime",
            language: "<<LAST_LANGUAGE>>",
            category: .codereviewing
        )))
    }

    // MARK: - Capture decision

    func testIncognitoSendsNothingAndDoesNotAskAccessibility() {
        var askedAccessibility = false
        let capture = MonitoringManager.browserCapture(
            tab: .incognito,
            accessibilityUrl: {
                askedAccessibility = true
                return "secret.example.com"
            },
            isAllowed: { _ in true },
            domainPreference: .domain,
            language: { _ in nil }
        )

        XCTAssertEqual(capture, .filtered)
        XCTAssertFalse(askedAccessibility)
    }

    func testTabAddressIsUsedWithoutAskingAccessibility() {
        var askedAccessibility = false
        let capture = MonitoringManager.browserCapture(
            tab: .url("docs.example.com/guide"),
            accessibilityUrl: {
                askedAccessibility = true
                return nil
            },
            isAllowed: { _ in true },
            domainPreference: .domain,
            language: { _ in nil }
        )

        guard case .captured(let heartbeat) = capture else { return XCTFail("expected a heartbeat, got \(capture)") }
        XCTAssertEqual(heartbeat.entity, "docs.example.com")
        XCTAssertFalse(askedAccessibility)
    }

    func testUnavailableTabFallsBackToAccessibility() {
        let capture = MonitoringManager.browserCapture(
            tab: .unavailable,
            accessibilityUrl: { "docs.example.com/guide" },
            isAllowed: { _ in true },
            domainPreference: .domain,
            language: { _ in nil }
        )

        guard case .captured(let heartbeat) = capture else { return XCTFail("expected a heartbeat, got \(capture)") }
        XCTAssertEqual(heartbeat.entity, "docs.example.com")
    }

    func testTabAddressStillGoesThroughTheSiteFilter() {
        let capture = MonitoringManager.browserCapture(
            tab: .url("bank.example.com/accounts"),
            accessibilityUrl: { nil },
            isAllowed: { !$0.hasPrefix("bank.example.com") },
            domainPreference: .domain,
            language: { _ in nil }
        )

        XCTAssertEqual(capture, .filtered)
    }

    // MARK: - Reader

    func testReadsTheActiveTabOfANormalWindow() {
        normalTab("https://github.com/buluma/wakapi")

        XCTAssertEqual(makeReader().read(.helium, pid: 1), .url("github.com/buluma/wakapi"))
        XCTAssertEqual(sent, [.frontWindowMode, .activeTabURL])
        XCTAssertEqual(permissionChecks, [false])
    }

    func testIncognitoWindowIsNotRead() {
        replies = [.frontWindowMode: .value("incognito"), .activeTabURL: .value("https://secret.example.com")]

        XCTAssertEqual(makeReader().read(.helium, pid: 1), .incognito)
        XCTAssertEqual(sent, [.frontWindowMode])
    }

    func testUnknownWindowModeFallsBack() {
        replies = [.frontWindowMode: .value(nil), .activeTabURL: .value("https://github.com")]

        XCTAssertEqual(makeReader().read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(sent, [.frontWindowMode])
    }

    func testOnlyHeliumIsRead() {
        normalTab("https://github.com")
        let reader = makeReader()

        for app in [MonitoredApp.chrome, .brave, .safari, .arcbrowser, .slack] {
            XCTAssertEqual(reader.read(app, pid: 1), .unavailable, "\(app)")
        }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(permissionChecks.isEmpty)
    }

    func testUndecidedPermissionIsAskedOnceAndFallsBackMeanwhile() {
        permissionStatus = OSStatus(errAEEventWouldRequireUserConsent)
        let reader = makeReader()

        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)

        XCTAssertEqual(consentRequests, 1)
        XCTAssertEqual(permissionChecks, [false, true, false])
        XCTAssertTrue(sent.isEmpty)
    }

    func testDeniedPermissionIsNotCheckedAgainUntilTheBackoffEnds() {
        permissionStatus = OSStatus(errAEEventNotPermitted)
        let reader = makeReader()

        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        clock += ChromiumTabReader.deniedBackoff - 1
        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(permissionChecks.count, 1)

        permissionStatus = noErr
        normalTab("https://github.com")
        clock += 1
        XCTAssertEqual(reader.read(.helium, pid: 1), .url("github.com"))
        XCTAssertEqual(consentRequests, 0)
    }

    func testDeniedEventIsTreatedLikeADeniedPermission() {
        replies = [.frontWindowMode: .error(OSStatus(errAEEventNotPermitted))]
        let reader = makeReader()

        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(sent, [.frontWindowMode])
    }

    func testTimeoutBacksOffThenTriesAgain() {
        replies = [.frontWindowMode: .value("normal"), .activeTabURL: .error(OSStatus(errAETimeout))]
        let reader = makeReader()

        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        clock += ChromiumTabReader.timeoutBackoff - 1
        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(sent, [.frontWindowMode, .activeTabURL])

        normalTab("https://github.com")
        clock += 1
        XCTAssertEqual(reader.read(.helium, pid: 1), .url("github.com"))
    }

    func testOtherEventErrorsFallBackWithoutBackoff() {
        // -1728: no such object, e.g. Helium has no window open.
        replies = [.frontWindowMode: .error(-1728)]
        let reader = makeReader()

        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(reader.read(.helium, pid: 1), .unavailable)
        XCTAssertEqual(sent, [.frontWindowMode, .frontWindowMode])
    }

    func testNonWebTabFallsBack() {
        normalTab("chrome://newtab/")

        XCTAssertEqual(makeReader().read(.helium, pid: 1), .unavailable)
    }
}
