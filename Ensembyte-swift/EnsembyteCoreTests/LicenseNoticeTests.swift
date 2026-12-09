/**
 * [INPUT]: Uses AppContact, LicenseContactAction, LicenseContactRouter, TrademarkNoticeParser, and LicenseNoticeStore.
 * [OUTPUT]: Verifies trademark contact extraction, strict URL/email validation, hardened markdown parsing, bundle integration, and high-concurrency safety.
 * [POS]: Covers unit, integration, security hardening, and load-simulation invariants for Settings -> About -> Licenses contact buttons.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class LicenseNoticeTests: XCTestCase {
    // MARK: - Unit Tests (Constants, Parsing, Validation, Button Labels)

    func testAppContactExposesExpectedAuthoritativeEmailAndWebsite() {
        XCTAssertEqual(AppContact.trademarkEmail, "contact@soumyachakraborty.dev")
        XCTAssertEqual(AppContact.websiteURL.absoluteString, "https://ensembyte.vercel.app")
        XCTAssertTrue(AppContact.allowedWebsiteHosts.contains("ensembyte.vercel.app"))
    }

    func testParserExtractsEmailAndWebsiteButtonsAndStripsRawContactBullets() {
        let sample = """
        # Ensembyte Trademark Policy

        ## Contact

        For trademark licensing inquiries or permissions, contact:

        - Email: contact@soumyachakraborty.dev
        - Website: https://ensembyte.vercel.app
        """

        let doc = TrademarkNoticeParser.parse(sample)
        XCTAssertTrue(doc.markdownBody.contains("## Contact"))
        XCTAssertTrue(doc.markdownBody.contains("For trademark licensing inquiries or permissions, contact:"))
        XCTAssertFalse(doc.markdownBody.contains("contact@soumyachakraborty.dev"))
        XCTAssertFalse(doc.markdownBody.contains("https://ensembyte.vercel.app"))
        XCTAssertFalse(doc.markdownBody.contains("Email:"))
        XCTAssertFalse(doc.markdownBody.contains("Website:"))

        XCTAssertEqual(doc.contactActions.count, 2)
        XCTAssertEqual(doc.contactActions[0].kind, .email)
        XCTAssertEqual(doc.contactActions[0].title, "Email")
        XCTAssertEqual(doc.contactActions[0].systemImage, "envelope")
        XCTAssertEqual(doc.contactActions[0].url.absoluteString, "mailto:contact@soumyachakraborty.dev")

        XCTAssertEqual(doc.contactActions[1].kind, .website)
        XCTAssertEqual(doc.contactActions[1].title, "Website")
        XCTAssertEqual(doc.contactActions[1].systemImage, "globe")
        XCTAssertEqual(doc.contactActions[1].url.absoluteString, "https://ensembyte.vercel.app")
    }

    func testParserHandlesMarkdownLinksAnnotatedTextStarBulletsAndCRLF() {
        let sample = "# Policy\r\n\r\n## Contact ##\r\n\r\nFor questions:\r\n* **Email**: [Write](mailto:contact@soumyachakraborty.dev)\r\n* **Website**: [ensembyte.vercel.app](https://ensembyte.vercel.app) (official site)  \r\n"

        let doc = TrademarkNoticeParser.parse(sample)
        XCTAssertFalse(doc.markdownBody.contains("contact@soumyachakraborty.dev"))
        XCTAssertFalse(doc.markdownBody.contains("https://ensembyte.vercel.app"))
        XCTAssertEqual(doc.contactActions.map(\.kind), [.email, .website])
        XCTAssertEqual(doc.contactActions[0].url.absoluteString, "mailto:contact@soumyachakraborty.dev")
        XCTAssertEqual(doc.contactActions[1].url.absoluteString, "https://ensembyte.vercel.app")
    }

    func testParserIgnoresHeadingsAndBulletsInsideFencedCodeBlocks() {
        let sample = """
        # Policy

        ```markdown
        ## Contact
        - Email: fake@evil.com
        - Website: https://ensembyte.vercel.app
        ```

        ## Contact

        For permissions:

        - Email: contact@soumyachakraborty.dev
        - Website: https://ensembyte.vercel.app
        """

        let doc = TrademarkNoticeParser.parse(sample)
        XCTAssertTrue(doc.markdownBody.contains("- Email: fake@evil.com"))
        XCTAssertEqual(doc.contactActions.map(\.url.absoluteString), [
            "mailto:contact@soumyachakraborty.dev",
            "https://ensembyte.vercel.app",
        ])
    }

    func testParserPreservesSameNamedListItemsOutsideContactSection() {
        let sample = """
        # Policy

        ## Attribution

        - Email: mentions@example.com
        - Website: https://example.com

        ## Contact

        For permissions:

        - Email: contact@soumyachakraborty.dev
        - Website: https://ensembyte.vercel.app
        """

        let doc = TrademarkNoticeParser.parse(sample)
        XCTAssertTrue(doc.markdownBody.contains("- Email: mentions@example.com"))
        XCTAssertTrue(doc.markdownBody.contains("- Website: https://example.com"))
        XCTAssertFalse(doc.markdownBody.contains("contact@soumyachakraborty.dev"))
        XCTAssertFalse(doc.markdownBody.contains("https://ensembyte.vercel.app"))
        XCTAssertEqual(doc.contactActions.map(\.url.absoluteString), [
            "mailto:contact@soumyachakraborty.dev",
            "https://ensembyte.vercel.app",
        ])
    }

    func testParserRejectsUnsafeSchemesPortsNumericTLDsUnlistedHostsAndInjection() {
        let adversarial = """
        # Policy

        ## Contact

        - Email: attacker@example.com?bcc=leak@evil.com
        - Email: invalid-email-without-at
        - Website: javascript:alert(1)
        - Website: file:///etc/passwd
        - Website: http://ensembyte.vercel.app
        - Website: https://user:secret@ensembyte.vercel.app/phish
        - Website: https://ensembyte.vercel.app:8443
        - Website: https://ensembyte.vercel.app?next=https://evil.example
        - Website: https://phishing-ensembyte.example
        - Website: https://127.0.0.01
        """

        let doc = TrademarkNoticeParser.parse(adversarial)
        XCTAssertTrue(doc.contactActions.isEmpty, "Unsafe schemes, ports, query overrides, unlisted hosts, and numeric TLDs must be rejected")
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "javascript:alert(1)")!))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "file:///etc/passwd")!))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "http://ensembyte.vercel.app")!))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "https://admin@ensembyte.vercel.app")!))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "https://127.0.0.01")!, allowedHosts: nil))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "https://ensembyte.vercel.app:8443")!))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "https://evil.example")!))
        XCTAssertNil(LicenseContactRouter.validatedOpenURL(URL(string: "mailto:contact@soumyachakraborty.dev?bcc=x@y.com")!))

        let canonicalHTTPS = LicenseContactRouter.validatedOpenURL(URL(string: "HTTPS://ENSEMBYTE.VERCEL.APP")!)
        XCTAssertEqual(canonicalHTTPS?.absoluteString, "https://ensembyte.vercel.app")
    }

    func testParserDeduplicatesDuplicateContactEntries() {
        let sample = """
        ## Contact

        - Email: contact@soumyachakraborty.dev
        - Email: duplicate@soumyachakraborty.dev
        - Website: https://ensembyte.vercel.app
        - Website: https://ensembyte.vercel.app/other
        """

        let doc = TrademarkNoticeParser.parse(sample)
        XCTAssertEqual(doc.contactActions.count, 2)
        XCTAssertEqual(doc.contactActions[0].url.absoluteString, "mailto:contact@soumyachakraborty.dev")
        XCTAssertEqual(doc.contactActions[1].url.absoluteString, "https://ensembyte.vercel.app")
    }

    func testButtonTitlesNeverRevealRawEmailOrURL() {
        let doc = TrademarkNoticeParser.parse("""
        ## Contact

        - Email: contact@soumyachakraborty.dev
        - Website: https://ensembyte.vercel.app
        """)

        for action in doc.contactActions {
            XCTAssertFalse(action.title.contains("@"))
            XCTAssertFalse(action.title.contains("://"))
            XCTAssertFalse(action.title.lowercased().contains("mailto:"))
            XCTAssertFalse(action.accessibilityLabel.isEmpty)
            XCTAssertFalse(action.kind.copyMenuTitle.isEmpty)
            XCTAssertFalse(action.tooltip.isEmpty)
            XCTAssertNotNil(LicenseContactRouter.validatedOpenURL(action.url))
        }
    }

    func testParserReturnsEmptyActionsWhenTextEmptyOrWithoutContactHeading() {
        XCTAssertTrue(TrademarkNoticeParser.parse("").contactActions.isEmpty)
        XCTAssertTrue(TrademarkNoticeParser.parse("   \n\t").contactActions.isEmpty)
        let plain = "## What This Means\nMIT License."
        let doc = TrademarkNoticeParser.parse(plain)
        XCTAssertEqual(doc.markdownBody, plain)
        XCTAssertTrue(doc.contactActions.isEmpty)
    }

    // MARK: - Integration Tests (Bundle Resources & About -> Licenses Store)

    func testBundledTrademarkFileUpdatedAndParsedForAboutLicensesPopover() throws {
        let trademarkURL = try XCTUnwrap(
            Bundle.main.url(forResource: "TRADEMARK", withExtension: "md"),
            "TRADEMARK.md must be bundled in Ensembyte.app resources"
        )
        let rawTrademark = try String(contentsOf: trademarkURL, encoding: .utf8)

        XCTAssertTrue(rawTrademark.contains("contact@soumyachakraborty.dev"))
        XCTAssertTrue(rawTrademark.contains("https://ensembyte.vercel.app"))
        XCTAssertFalse(rawTrademark.contains("hi@ensembyte.app"))
        XCTAssertFalse(rawTrademark.contains("https://ensembyte.app"))

        let doc = LicenseNoticeStore.document(for: "TRADEMARK")
        XCTAssertFalse(doc.markdownBody.contains("contact@soumyachakraborty.dev"))
        XCTAssertFalse(doc.markdownBody.contains("https://ensembyte.vercel.app"))
        XCTAssertFalse(doc.markdownBody.contains("hi@ensembyte.app"))
        XCTAssertFalse(doc.markdownBody.contains("ensembyte.app"))
        XCTAssertTrue(doc.markdownBody.contains("## Contact"))

        XCTAssertEqual(doc.contactActions.count, 2)
        XCTAssertEqual(doc.contactActions[0].url.absoluteString, "mailto:contact@soumyachakraborty.dev")
        XCTAssertEqual(doc.contactActions[1].url.absoluteString, "https://ensembyte.vercel.app")
    }

    func testOtherLicenseDocumentsDoNotEmitContactButtons() {
        let licenseDoc = LicenseNoticeStore.document(for: "LICENSE")
        XCTAssertFalse(licenseDoc.markdownBody.isEmpty)
        XCTAssertTrue(licenseDoc.contactActions.isEmpty)

        let noticesDoc = LicenseNoticeStore.document(for: "THIRD_PARTY_NOTICES")
        XCTAssertFalse(noticesDoc.markdownBody.isEmpty)
        XCTAssertTrue(noticesDoc.contactActions.isEmpty)

        let missingDoc = LicenseNoticeStore.document(for: "NONEXISTENT_RESOURCE")
        XCTAssertTrue(missingDoc.markdownBody.contains("missing"))
        XCTAssertTrue(missingDoc.contactActions.isEmpty)
    }

    // MARK: - Step 5: High-Concurrency Load Simulation

    func testHighConcurrency2000TasksParsingAndStoreLookup() async {
        let validInput = """
        # Policy
        ## Contact
        For inquiries:
        - Email: contact@soumyachakraborty.dev
        - Website: [Ensembyte](https://ensembyte.vercel.app) (official)
        """
        let adversarialFlood = String(repeating: "\n", count: 8_192) + "## Contact\n- Website: https://evil.example\n"
        let startedAt = ContinuousClock.now

        let results = await withTaskGroup(of: (Int, Bool).self, returning: [(Int, Bool)].self) { group in
            for i in 0..<2_000 {
                group.addTask {
                    if i % 3 == 0 {
                        let doc = LicenseNoticeStore.document(for: "TRADEMARK")
                        let ok = doc.contactActions.count == 2
                            && doc.contactActions[0].url.absoluteString == "mailto:contact@soumyachakraborty.dev"
                            && doc.contactActions[1].url.absoluteString == "https://ensembyte.vercel.app"
                            && !doc.markdownBody.contains("contact@soumyachakraborty.dev")
                        return (i, ok)
                    } else if i % 3 == 1 {
                        let doc = TrademarkNoticeParser.parse(validInput)
                        let ok = doc.contactActions.count == 2
                            && doc.contactActions[1].url.absoluteString == "https://ensembyte.vercel.app"
                        return (i, ok)
                    } else {
                        let doc = TrademarkNoticeParser.parse(adversarialFlood)
                        return (i, doc.contactActions.isEmpty)
                    }
                }
            }
            var collected: [(Int, Bool)] = []
            collected.reserveCapacity(2_000)
            for await item in group {
                collected.append(item)
            }
            return collected
        }

        let elapsed = startedAt.duration(to: .now)
        XCTAssertEqual(results.count, 2_000)
        XCTAssertTrue(results.allSatisfy(\.1), "Every concurrent task must produce exact validated results")
        XCTAssertLessThan(elapsed, .seconds(10), "2,000 concurrent license parses and store lookups should stay fast")
    }
}
