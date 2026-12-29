import dnssd
import XCTest
@testable import AirtapCore

final class SpeakerDiscoveryTests: XCTestCase {
    func testABlockedSearchPointsToTheLocalNetworkSetting() {
        let message = SpeakerDiscovery.failureMessage("browse for speakers", DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        XCTAssertTrue(message.contains("Local Network"), message)
        XCTAssertTrue(message.contains("-65570"), message)
    }

    func testOtherFailuresCarryTheirCode() {
        let message = SpeakerDiscovery.failureMessage("browse for speakers", DNSServiceErrorType(kDNSServiceErr_Timeout))
        XCTAssertEqual(message, "could not browse for speakers (DNS-SD error -65568)")
    }
}
