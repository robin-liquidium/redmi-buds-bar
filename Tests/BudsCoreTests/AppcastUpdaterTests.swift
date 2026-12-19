import CryptoKit
import Foundation
import XCTest
@testable import BudsCore

final class AppcastUpdaterTests: XCTestCase {
    func testVerifiesRealProductionAppcastFeed() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let feedURL = root.appendingPathComponent("website/public/appcast.xml")
        let releasesURL = root.appendingPathComponent("website/public/releases.json")
        let data = try Data(contentsOf: feedURL)
        struct PublishedRelease: Decodable {
            let version: String
            let build: Int
        }
        let published = try JSONDecoder().decode([PublishedRelease].self, from: Data(contentsOf: releasesURL))
        let expected = try XCTUnwrap(published.first)
        let publicKey = "lqc2rvxIT5NqCBGRHfjswstRg3cepOzdWfnY40e6FyM="

        guard let verifiedXML = AppcastVerifier.verifiedFeedBytes(data, publicKeyBase64: publicKey) else {
            XCTFail("Production appcast.xml failed Ed25519 verification")
            return
        }
        let items = try AppcastParser.parse(verifiedXML)
        XCTAssertGreaterThanOrEqual(items.count, 3)
        let latest = AppcastParser.latestEligibleItem(
            in: items,
            currentBuild: expected.build - 1,
            osVersion: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        )
        XCTAssertEqual(latest?.build, expected.build)
        XCTAssertEqual(latest?.shortVersion, expected.version)
        XCTAssertEqual(latest?.downloadURL.pathExtension, "zip")
        XCTAssertFalse(latest?.releaseNotes.contains("<li>") ?? true)
        XCTAssertTrue(latest?.releaseNotes.contains("• ") ?? false)
    }

    func testRejectsTamperedFeedTrailingContentAndWrongLength() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>
            <item>
              <sparkle:version>9</sparkle:version>
              <sparkle:shortVersionString>0.6.0</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <enclosure url="https://example.com/RedmiBudsBar-0.6.0.zip" length="1024" sparkle:edSignature="AAAA"/>
            </item>
          </channel>
        </rss>
        """
        let xmlData = Data(xml.utf8)
        let sig = try privateKey.signature(for: xmlData).base64EncodedString()
        let signed = xmlData + Data("\n<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(xmlData.count)\n-->\n".utf8)
        // Note: signed has a leading newline before comment which changes signedBytes count.
        let exact = xmlData + Data("<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(xmlData.count)\n-->\n".utf8)

        XCTAssertNil(AppcastVerifier.verifiedFeedBytes(signed, publicKeyBase64: publicKey))
        XCTAssertNotNil(AppcastVerifier.verifiedFeedBytes(exact, publicKeyBase64: publicKey))

        let tampered = Data(xml.replacingOccurrences(of: "0.6.0", with: "0.6.1").utf8)
            + Data("<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(xmlData.count)\n-->\n".utf8)
        XCTAssertNil(AppcastVerifier.verifiedFeedBytes(tampered, publicKeyBase64: publicKey))

        let trailing = exact + Data("injected".utf8)
        XCTAssertNil(AppcastVerifier.verifiedFeedBytes(trailing, publicKeyBase64: publicKey))

        let wrongLength = xmlData + Data("<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(xmlData.count + 1)\n-->\n".utf8)
        XCTAssertNil(AppcastVerifier.verifiedFeedBytes(wrongLength, publicKeyBase64: publicKey))
    }

    func testArchiveSignatureAndMinimumSystemVersion() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("zip archive bytes".utf8)
        let sig = try privateKey.signature(for: payload).base64EncodedString()

        XCTAssertTrue(AppcastVerifier.verifyArchiveData(payload, signatureBase64: sig, publicKeyBase64: publicKey))
        XCTAssertFalse(AppcastVerifier.verifyArchiveData(Data("tampered".utf8), signatureBase64: sig, publicKeyBase64: publicKey))

        let sonoma = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        XCTAssertTrue(AppcastParser.isSystemVersionSupported("14.0", current: sonoma))
        XCTAssertFalse(AppcastParser.isSystemVersionSupported("15.0", current: sonoma))
    }
}
