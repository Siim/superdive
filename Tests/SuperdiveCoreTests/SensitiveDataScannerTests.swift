import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct SensitiveDataScannerTests {
    // MARK: - Payment cards (Luhn + BIN)

    @Test(arguments: [
        ("email the card number 4111 1111 1111 1111", "•••• 1111", "[redacted card ••••1111]"),
        ("Visa 4242-4242-4242-4242", "•••• 4242", "[redacted card ••••4242]"),
        ("Card: 4111111111111111.", "•••• 1111", "[redacted card ••••1111]"),
        ("13-digit Visa 4111 1111 1111 9", "•••• 1119", "[redacted card ••••1119]"),
        ("Mastercard 5555 5555 5555 4444", "•••• 4444", "[redacted card ••••4444]"),
        ("MC 2-series 2223 0031 2200 3123", "•••• 3123", "[redacted card ••••3123]"),
        ("Amex 3782 822463 10005", "•••• 0005", "[redacted card ••••0005]"),
        ("Discover 6011 1111 1111 1117", "•••• 1117", "[redacted card ••••1117]"),
        ("JCB 3530 1113 3330 0000", "•••• 0000", "[redacted card ••••0000]"),
        // Card number next to a date or trailing digits separated by spaces.
        ("2026-01-15 4111 1111 1111 1111", "•••• 1111", "[redacted card ••••1111]"),
        ("4111 1111 1111 1111 842", "•••• 1111", "[redacted card ••••1111]"),
    ])
    func detectsLuhnValidPaymentCards(input: String, expectedSnippet: String, expectedTag: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.count == 1, "\(input) -> \(matches)")
        #expect(matches.first?.category == .cardNumber)
        #expect(matches.first?.maskedSnippet == expectedSnippet)
        #expect(matches.first?.label == "Card number (\(expectedSnippet))")
        let redacted = SensitiveDataScanner.redact(in: input)
        #expect(redacted.contains(expectedTag), "\(redacted)")
        #expect(!redacted.contains("4111 1111 1111 1111"))
        #expect(SensitiveDataScanner.scan(redacted).isEmpty, "redaction must be idempotent: \(redacted)")
    }

    @Test(arguments: [
        // Luhn-invalid numbers
        "4111 1111 1111 1112",
        "4242 4242 4242 4241",
        "5555 5555 5555 4445",
        "3782 822463 10006",
        // Unknown BIN prefixes (even if Luhn-valid!)
        "1234 5678 9012 3452", // starts with 1
        "9999 9999 9999 9994", // starts with 9
        "7111 1111 1111 1114", // starts with 7
        "2026 0101 1234 5674", // starts with 2026 (not MC 2221-2720)
        // Wrong length for BIN (Visa 14/15/17/18, Amex 16, MC 15)
        "411111111111112",     // 15 digits starting with 4
        "3782822463100051",    // 16 digits starting with 37
        // 20+ contiguous digits or hyphenated non-card chains
        "41111111111111110000",
        "1234-4111-1111-1111-1111",
        // International phone with leading +
        "+49 170 1234 5678",
        // Timestamps / dates with mixed separators
        "2025-01-01 12-34-56",
        "1734312345678",
    ])
    func rejectsLuhnInvalidOrNonCardNumbers(input: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.isEmpty, "false positive for \(input): \(matches)")
    }

    // MARK: - IBANs (ISO 13616 lengths + ISO 7064 mod-97)

    @Test(arguments: [
        ("Transfer to EE38 2200 2210 2014 5685", "EE•• •••• 5685", "[redacted IBAN ••••5685]"),
        ("IBAN: EE382200221020145685.", "EE•• •••• 5685", "[redacted IBAN ••••5685]"),
        ("Lowercase ee38 2200 2210 2014 5685", "EE•• •••• 5685", "[redacted IBAN ••••5685]"),
        ("German DE89 3704 0044 0532 0130 00 please", "DE•• •••• 3000", "[redacted IBAN ••••3000]"),
        ("UK GB82 WEST 1234 5698 7654 32", "GB•• •••• 5432", "[redacted IBAN ••••5432]"),
        ("Dutch NL91 ABNA 0417 1643 00", "NL•• •••• 4300", "[redacted IBAN ••••4300]"),
        ("French FR76 3000 6000 0112 3456 7890 189", "FR•• •••• 0189", "[redacted IBAN ••••0189]"),
        ("Finnish FI21 1234 5600 0007 85", "FI•• •••• 0785", "[redacted IBAN ••••0785]"),
        ("Norwegian NO93 8601 1117 947", "NO•• •••• 7947", "[redacted IBAN ••••7947]"),
    ])
    func detectsMod97ValidIBANs(input: String, expectedSnippet: String, expectedTag: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.count == 1, "\(input) -> \(matches)")
        #expect(matches.first?.category == .iban)
        #expect(matches.first?.maskedSnippet == expectedSnippet)
        let redacted = SensitiveDataScanner.redact(in: input)
        #expect(redacted.contains(expectedTag), "\(redacted)")
        #expect(SensitiveDataScanner.scan(redacted).isEmpty, "idempotent: \(redacted)")
    }

    @Test(arguments: [
        // Invalid mod-97 check digits
        "EE00 2200 2210 2014 5685",
        "DE88 3704 0044 0532 0130 00",
        "GB83 WEST 1234 5698 7654 32",
        // Wrong length for country (DE is 22, not 20 or 24)
        "DE89 3704 0044 0532 0130",
        "DE89 3704 0044 0532 0130 0012",
        // Unknown country code
        "ZZ98 1234 5678 9012 3456",
        // Mixed case prose starting with country + digits
        "DE89 is the room number down the hall",
    ])
    func rejectsInvalidIBANs(input: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.isEmpty, "false positive for \(input): \(matches)")
    }

    // MARK: - API keys, tokens, JWTs & PEM private keys

    /// Synthetic token fixtures assembled from pieces so static secret scanners don't flag test data.
    private static func fixture(_ parts: String...) -> String { parts.joined() }

    @Test(arguments: [
        // Anthropic
        ("key " + fixture("sk-", "ant-", "api03-1234567890abcdef1234567890"), SensitiveDataScanner.Category.apiKey, "sk-a••••", "[redacted API key]"),
        // OpenAI modern & legacy
        (fixture("sk-", "proj-", "abc123DEF456ghi789JKL012mno345"), .apiKey, "sk-p••••", "[redacted API key]"),
        (fixture("sk-", "1234567890abcdef1234567890abcdef"), .apiKey, "sk-••••", "[redacted API key]"),
        // AWS AKIA & ASIA
        ("AWS " + fixture("AKIA", "IOSFODNN7EXAMPLE"), .apiKey, "AKIA••••", "[redacted API key]"),
        ("STS " + fixture("ASIA", "IOSFODNN7EXAMPLE"), .apiKey, "ASIA••••", "[redacted API key]"),
        // GitHub ghp/gho/ghu/ghs/github_pat
        (fixture("ghp", "_", "1234567890abcdef1234567890abcdef1234"), .apiKey, "ghp_••••", "[redacted API key]"),
        (fixture("gho", "_", "1234567890abcdef1234567890abcdef1234"), .apiKey, "gho_••••", "[redacted API key]"),
        (fixture("ghu", "_", "1234567890abcdef1234567890abcdef1234"), .apiKey, "ghu_••••", "[redacted API key]"),
        (fixture("ghs", "_", "1234567890abcdef1234567890abcdef1234"), .apiKey, "ghs_••••", "[redacted API key]"),
        (fixture("github_pat", "_", "11AAAAAA0123456789_abcdef1234567890"), .apiKey, "github_pat_••••", "[redacted API key]"),
        // Stripe live keys
        (fixture("sk_", "live_", "51H1234567890abcdef123456"), .apiKey, "sk_l••••", "[redacted API key]"),
        (fixture("rk_", "live_", "51H1234567890abcdef123456"), .apiKey, "rk_l••••", "[redacted API key]"),
        // ElevenLabs sk_
        (fixture("sk_", "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4"), .apiKey, "sk_••••", "[redacted API key]"),
        // Slack xox[baprs]-
        (fixture("xox", "b-", "1234567890-1234567890123-AbCdEfGhIjKlMnOpQrStUvWx"), .apiKey, "xoxb••••", "[redacted API key]"),
        (fixture("xox", "p-", "1234567890-1234567890123-AbCdEfGhIjKlMnOpQrStUvWx"), .apiKey, "xoxp••••", "[redacted API key]"),
        (fixture("xox", "a-", "2-1234567890-abcdef123456"), .apiKey, "xoxa••••", "[redacted API key]"),
        // Google API key
        (fixture("AIza", "SyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe"), .apiKey, "AIza••••", "[redacted API key]"),
        // JWT
        (fixture("eyJ", "hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.", "eyJ", "zdWIiOiIxMjM0NTY3ODkwIn0.", "dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"),
         .apiKey, "eyJ••••", "[redacted token]"),
        // Bearer token
        ("Authorization: Bearer " + fixture("dG9rZW4x", "MjM0NTY3ODkwYWJjZGVm"), .apiKey, "Bearer ••••", "[redacted token]"),
        // PEM private key header + full block
        (fixture("-----BEGIN ", "RSA PRIVATE KEY-----\n", "MIIEpAIBAAKCAQEA1234567890abcdef\n", "-----END ", "RSA PRIVATE KEY-----"),
         .privateKey, "PEM", "[redacted private key]"),
        (fixture("-----BEGIN ", "PRIVATE KEY-----"), .privateKey, "PEM", "[redacted private key]"),
        (fixture("-----BEGIN ", "OPENSSH PRIVATE KEY-----\n", "b3BlbnNzaC1rZXktdjEAAAAABG5vbmU=\n", "morebase64payload1234567890=="),
         .privateKey, "PEM", "[redacted private key]"),
    ])
    func detectsAPIKeysTokensJWTsAndPEMPrivateKeys(input: String, expectedCategory: SensitiveDataScanner.Category,
                                                   expectedSnippet: String, expectedTag: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.count == 1, "\(input) -> \(matches)")
        #expect(matches.first?.category == expectedCategory)
        #expect(matches.first?.maskedSnippet == expectedSnippet)
        let redacted = SensitiveDataScanner.redact(in: input)
        #expect(redacted.contains(expectedTag), "\(redacted)")
        #expect(!redacted.contains("MIIEpAIBAAKCAQEA"), "PEM body must be redacted")
        #expect(!redacted.contains("b3BlbnNzaC1rZXktdjE"), "truncated PEM body must be redacted")
        #expect(SensitiveDataScanner.scan(redacted).isEmpty, "idempotent: \(redacted)")
    }

    // MARK: - Passwords / secrets in assignments

    @Test(arguments: [
        ("password=hunter2", "password ••••"),
        ("password = \"CorrectHorseBattery\"", "password ••••"),
        ("passcode: 492185", "passcode ••••"),
        ("secret=s3cr3tValue!", "secret ••••"),
        ("client_secret: abcdef123456", "client_secret ••••"),
        ("dbPassword=letmein99", "dbpassword ••••"),
        ("pin: 4921", "pin ••••"),
        ("PIN 4921", "pin ••••"),
        ("my pin is 4921", "pin ••••"),
        ("cvv 842", "cvv ••••"),
        ("cvv: 842", "cvv ••••"),
        ("cvc=1234", "cvc ••••"),
        ("my password is hunter2.", "password ••••"),
        (#"{"password": "s3cr3tPass"}"#, "password ••••"),
    ])
    func detectsPasswordAndSecretAssignments(input: String, expectedSnippet: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.count == 1, "\(input) -> \(matches)")
        #expect(matches.first?.category == .password)
        #expect(matches.first?.maskedSnippet == expectedSnippet)
        let redacted = SensitiveDataScanner.redact(in: input)
        #expect(redacted.contains("[redacted secret]"), "\(redacted)")
        #expect(!redacted.contains("hunter2"))
        #expect(!redacted.contains("s3cr3tPass"))
        #expect(!redacted.contains("4921"))
        #expect(!redacted.contains("842"))
        #expect(SensitiveDataScanner.scan(redacted).isEmpty, "idempotent: \(redacted)")
    }

    // MARK: - National IDs (US SSN & Estonian isikukood)

    @Test(arguments: [
        ("SSN: 123-45-6789", "SSN •••-••-••••", "[redacted SSN]"),
        ("My number is 456-78-9012.", "SSN •••-••-••••", "[redacted SSN]"),
        ("isikukood 37605030299", "isikukood •••••••••••", "[redacted national ID]"),      // Stage 1 valid
        ("Estonian ID 49403136526", "isikukood •••••••••••", "[redacted national ID]"),   // Stage 1 valid
        ("Stage 2 ID 37605030316", "isikukood •••••••••••", "[redacted national ID]"),    // Stage 2 valid (rem1 == 10)
        ("Leap day 50002290013", "isikukood •••••••••••", "[redacted national ID]"),      // 2000-02-29 leap year valid
    ])
    func detectsValidNationalIDs(input: String, expectedSnippet: String, expectedTag: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.count == 1, "\(input) -> \(matches)")
        #expect(matches.first?.category == .nationalID)
        #expect(matches.first?.maskedSnippet == expectedSnippet)
        let redacted = SensitiveDataScanner.redact(in: input)
        #expect(redacted.contains(expectedTag), "\(redacted)")
        #expect(!redacted.contains("123-45-6789"))
        #expect(!redacted.contains("37605030299"))
        #expect(SensitiveDataScanner.scan(redacted).isEmpty, "idempotent: \(redacted)")
    }

    @Test(arguments: [
        // Invalid SSN prefixes/groups/serials
        "000-45-6789",
        "666-45-6789",
        "900-45-6789",
        "987-65-4321",
        "123-00-6789",
        "123-45-0000",
        "ORD-123-45-6789",
        // Invalid Estonian isikukood (bad checksum, bad date, bad century, phone number)
        "37605030298", // bad checksum
        "37613030299", // month 13
        "37602300299", // Feb 30
        "39902290014", // 1999-02-29 not a leap year
        "77605030299", // century digit 7
        "07605030299", // century digit 0
        "+37251234567",
        "18005551234",
    ])
    func rejectsInvalidNationalIDs(input: String) {
        let matches = SensitiveDataScanner.scan(input)
        #expect(matches.isEmpty, "false positive for \(input): \(matches)")
    }

    // MARK: - Overlap precedence & multi-finding redaction

    @Test func prefersSpecificCredentialOverGenericAssignment() {
        let text = "api_key=" + Self.fixture("sk-", "ant-", "api03-1234567890abcdef1234567890")
        let matches = SensitiveDataScanner.scan(text)
        #expect(matches.count == 1)
        #expect(matches.first?.category == .apiKey)
        #expect(matches.first?.label == "API key (sk-a••••)")
        #expect(SensitiveDataScanner.redact(in: text) == "api_key=[redacted API key]")
    }

    @Test func redactsMultipleDifferentSecretsInOneString() {
        let key = Self.fixture("sk-", "ant-", "api03-1234567890abcdef1234567890")
        let text = "Card 4111 1111 1111 1111, IBAN EE38 2200 2210 2014 5685, key \(key)"
        let matches = SensitiveDataScanner.scan(text)
        #expect(matches.map(\.category) == [.cardNumber, .iban, .apiKey])
        #expect(SensitiveDataScanner.summary(of: matches)
                == "Card number (•••• 1111), IBAN (EE•• •••• 5685), API key (sk-a••••)")
        let redacted = SensitiveDataScanner.redact(in: text)
        #expect(redacted == "Card [redacted card ••••1111], IBAN [redacted IBAN ••••5685], key [redacted API key]")
        #expect(SensitiveDataScanner.redact(in: redacted) == redacted)
    }

    // MARK: - Benign strings (low false-positive guarantee)

    @Test(arguments: [
        "Hi Anna, I'm running 10 minutes late. Meet me at Kalamaja 12.",
        "Call me at +372 5123 4567 or (555) 123-4567.",
        "Order #49218472 has shipped; tracking 9400111899223344556677.",
        "Invoice #2026-0042 for €1,250.00 due on 2026-12-31.",
        "The password is required and must be at least 12 characters.",
        "Your password is incorrect. Click Reset password to change it.",
        "My password is stored in 1Password.",
        "Drop a pin on the map near the coffee shop.",
        "Pin this message to the channel.",
        "The secret to a good espresso is fresh beans.",
        "Please enter your CVV code on the checkout form.",
        "Let's use password=$DB_PASSWORD in the deploy script.",
        "Already masked: password=•••• and [redacted API key] and Card number (•••• 1111).",
        "UUID 550e8400-e29b-41d4-a716-446655440000 and commit 2ea5043abcdef1234567.",
        "The bearer of bad news arrived early.",
        "sk-this-is-a-normal-slug-with-hyphens-only",
        "sk_test_not_a_live_stripe_key_12345678",
        "Order 4921 has shipped.",
        "12 × 7 = 84",
        "",
    ])
    func doesNotFlagBenignText(text: String) {
        let matches = SensitiveDataScanner.scan(text)
        #expect(matches.isEmpty, "unexpected match for \"\(text)\": \(matches)")
        #expect(SensitiveDataScanner.redact(in: text) == text)
    }
}
