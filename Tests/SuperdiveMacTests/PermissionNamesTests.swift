import Foundation
import Testing
@testable import SuperdiveMac

// G23: Setup names each permission list as System Settings does on the running macOS.

@Suite struct PermissionNamesTests {
    @Test(arguments: [
        (Permission.accessibility, MacOSVersion(14, 7), "Accessibility"),
        (.accessibility, MacOSVersion(26, 4), "Accessibility"),
        // The installed macOS 27.0.1 already calls the list this (see `PermissionNames`), and so does 27.3.
        (.accessibility, MacOSVersion(27, 0), "Device Control and Data Access"),
        (.accessibility, MacOSVersion(27, 0, 1), "Device Control and Data Access"),
        (.accessibility, MacOSVersion(27, 3), "Device Control and Data Access"),
        (.screenRecording, MacOSVersion(14, 7), "Screen Recording"),
        (.screenRecording, MacOSVersion(15, 0), "Screen & System Audio Recording"),
        (.screenRecording, MacOSVersion(27, 3), "Screen & System Audio Recording"),
        (.inputMonitoring, MacOSVersion(26, 0), "Input Monitoring"),
        (.inputMonitoring, MacOSVersion(27, 3), "Input Monitoring"),
        (.microphone, MacOSVersion(27, 3), "Microphone"),
    ])
    func namesFollowTheVersion(permission: Permission, version: MacOSVersion, title: String) {
        #expect(permission.title(on: version) == title)
    }

    @Test func postingEventsIsGrantedInTheAccessibilityList() {
        for version in [MacOSVersion(26, 4), MacOSVersion(27, 0), MacOSVersion(27, 3)] {
            #expect(Permission.postEvents.title(on: version) == Permission.accessibility.title(on: version))
        }
    }

    @Test func everyPermissionHasANameOnEveryVersion() {
        let versions = [MacOSVersion(10, 15), MacOSVersion(13), MacOSVersion(15), MacOSVersion(26), MacOSVersion(27, 3),
                        MacOSVersion(40)]
        let named = Set(PermissionNames.table.map(\.permission))
        for permission in Permission.allCases where permission != .postEvents {
            #expect(named.contains(permission), "\(permission) has no row")
        }
        for permission in Permission.allCases {
            for version in versions {
                #expect(permission.title(on: version) != permission.rawValue)
            }
        }
    }

    /// Input Monitoring usually comes with Accessibility (`Permissions.status`); the row names that list as this Mac does.
    @Test func inputMonitoringsReasonNamesThisMacsAccessibilityList() {
        #expect(Permission.inputMonitoring.reason.hasSuffix("Usually comes with \(Permission.accessibility.title)."))
    }

    @Test func titleIsTheRunningVersionsName() {
        for permission in Permission.allCases {
            #expect(permission.title == permission.title(on: .running))
        }
    }

    @Test func versionsCompareByNumberNotText() {
        #expect(MacOSVersion(26, 10) > MacOSVersion(26, 9))
        #expect(MacOSVersion(27, 0, 1) > MacOSVersion(27))
        #expect(MacOSVersion(27, 3) > MacOSVersion(27, 0, 9))
        #expect(MacOSVersion(OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)) == MacOSVersion(27, 3))
        #expect(MacOSVersion(27, 3).description == "27.3")
        #expect(MacOSVersion(27, 0, 1).description == "27.0.1")
    }

    @Test func settingsPathFollowsTheVersion() {
        #expect(PermissionNames.settingsPath(on: MacOSVersion(12, 7)) == "System Preferences › Security & Privacy › Privacy")
        #expect(PermissionNames.settingsPath(on: MacOSVersion(13)) == "System Settings › Privacy & Security")
        #expect(PermissionNames.settingsPath(on: MacOSVersion(27, 3)) == "System Settings › Privacy & Security")
    }

    @Test func instructionsNameTheListOfThatVersion() {
        #expect(Permission.accessibility.instructions(for: .denied, on: MacOSVersion(27, 3))
                == "Turn on Superdive in System Settings › Privacy & Security › Device Control and Data Access.")
        #expect(Permission.accessibility.instructions(for: .denied, on: MacOSVersion(26, 4))
                == "Turn on Superdive in System Settings › Privacy & Security › Accessibility.")
        #expect(Permission.inputMonitoring.instructions(for: .denied, on: MacOSVersion(27, 3))
                == "Turn on Superdive in System Settings › Privacy & Security › Input Monitoring.")
        let screen = Permission.screenRecording.instructions(for: .denied, on: MacOSVersion(26))
        #expect(screen.contains("› Screen & System Audio Recording."))
        #expect(screen.contains("quit and reopen Superdive"))
    }

    /// The row's button says Allow… only while macOS hasn't asked about the microphone; once it was refused the button
    /// says Open Settings and macOS won't ask again, so the text says where to turn it on instead.
    @Test func microphoneInstructionsFollowTheRowsButton() {
        let version = MacOSVersion(27, 3)
        #expect(Permission.microphone.instructions(for: .notDetermined, on: version)
                == "Click Allow… and choose Allow when macOS asks.")
        #expect(Permission.microphone.instructions(for: .denied, on: version)
                == "Turn on Superdive in System Settings › Privacy & Security › Microphone.")
    }

    @Test func otherListsAreTurnedOnInSettingsWhateverTheStatus() {
        for permission in [Permission.screenRecording, .accessibility, .postEvents, .inputMonitoring] {
            let shown = Set([PermissionStatus.notDetermined, .denied].map { permission.instructions(for: $0, on: MacOSVersion(26)) })
            #expect(shown.count == 1)
            #expect(shown.first?.hasPrefix("Turn on Superdive in ") == true)
        }
    }

    @Test func onlyListsThatTakeADraggedAppOfferOne() {
        #expect(Permission.accessibility.addsByDragging)
        #expect(Permission.postEvents.addsByDragging)
        #expect(Permission.inputMonitoring.addsByDragging)
        #expect(!Permission.screenRecording.addsByDragging)
        #expect(!Permission.microphone.addsByDragging)
    }

    @Test func theAppToDragIsTheAppBundleOnly() {
        let app = URL(fileURLWithPath: "/Applications/Superdive.app")
        #expect(Permissions.appToAdd(bundleURL: app) == app)
        #expect(Permissions.appToAdd(bundleURL: URL(fileURLWithPath: "/Users/me/superdive/dist/./Superdive.app"))
                == URL(fileURLWithPath: "/Users/me/superdive/dist/Superdive.app"))
        // `swift run`: the bundle is the build folder, and macOS asks for the app that launched it instead.
        #expect(Permissions.appToAdd(bundleURL: URL(fileURLWithPath: "/Users/me/superdive/.build/debug")) == nil)
    }

    /// Hands, Eyes, system audio and the takeover tap name a list macOS renamed through `Permission.title`, so their
    /// errors ("Superdive needs … before it can act") match Setup's rows on every macOS. A literal such as
    /// `.permission("Screen Recording")`, the name before macOS 15, fails here.
    @Test func noSourceNamesARenamedListByALiteral() throws {
        let renamed = Dictionary(grouping: PermissionNames.table, by: \.permission).values
            .filter { Set($0.map(\.title)).count > 1 }.flatMap { $0.map(\.title) }
        #expect(renamed.contains("Screen Recording") && renamed.contains("Accessibility"))
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 50, "found the sources")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for name in renamed where text.contains(".permission(\"\(name)\")") {
                Issue.record("\(file.lastPathComponent) names \"\(name)\" by a literal")
            }
        }
    }
}

/// The table against the names System Settings itself uses on this Mac, in English. Runs where System Settings' privacy
/// strings can be read; a rename in a later macOS fails here until the table has a row for it. The keys were read on
/// macOS 27.0.1. A key this macOS doesn't have is left out rather than failing (27.0.1 still has the pre-15
/// SCREEN_CAPTURE beside SCREENANDAUDIOCAPTURE, so keys come and go with renames); only a name that differs fails.
@Suite struct PermissionNameDriftTests {
    static let strings = URL(fileURLWithPath:
        "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/Resources/Localizable.loctable")

    static var english: [String: String]? {
        guard let data = try? Data(contentsOf: strings),
              let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return (table["en"] as? [String: Any])?.compactMapValues { $0 as? String }
    }

    @Test(.enabled(if: english != nil, "System Settings' privacy strings aren't readable here"))
    func theRunningMacUsesTheTablesNames() throws {
        let english = try #require(Self.english)
        let keys: [(Permission, String)] = [
            (.accessibility, "ACCESSIBILITY"), (.screenRecording, "SCREENANDAUDIOCAPTURE"),
            (.inputMonitoring, "LISTEN_EVENT"), (.microphone, "MICROPHONE"),
        ]
        var compared = 0
        for (permission, key) in keys {
            guard let shown = english[key] else { continue }
            compared += 1
            #expect(permission.title(on: .running) == shown, "macOS \(MacOSVersion.running) calls \(permission) “\(shown)”")
        }
        #expect(compared > 0, "System Settings has none of \(keys.map(\.1)), so nothing was checked")
    }
}
