import AppKit
import IOKit
import XCTest
@testable import ChromecastRemoteBridge

final class RemoteKeymapTests: XCTestCase {
    @MainActor func testDoubleModifiersStayOrderedWhenMainQueueIsBusy() {
        let finished = expectation(description: "两组双击均已松开")
        var keys: [Int64] = [], pressed: [Bool] = []
        func capture(_ event: CGEvent) {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(event.type, .flagsChanged)
            keys.append(event.getIntegerValueField(.keyboardEventKeycode))
            pressed.append(!event.flags.intersection([.maskCommand, .maskShift]).isEmpty)
            if keys.count == 8 { finished.fulfill() }
        }
        SystemEventPoster.postDoubleModifier("command", post: capture)
        SystemEventPoster.postDoubleModifier("command", isRepeat: true, post: capture)
        SystemEventPoster.postDoubleModifier("shift", post: capture)
        Thread.sleep(forTimeInterval: 0.2)
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(keys, [55, 55, 55, 55, 56, 56, 56, 56])
        XCTAssertEqual(pressed, [true, false, true, false, true, false, true, false])
    }

    func testAllRemoteKeysHaveTheirOriginalDefaultAction() throws {
        let keys = KeymapStore.sections.flatMap(\.keys)
        XCTAssertEqual(keys.map(\.code), ["0x0042", "0x0043", "0x0044", "0x0045", "0x0041", "0x0224", "0x0223",
                                         "0x00E9", "0x00EA", "0x00E2", "0x0077", "0x0078", "0x0189", "0x019E", "voice"])
        let actions = try keys.map { key in
            let mapping = try XCTUnwrap(KeymapStore.defaultMappings[key.code])
            return try XCTUnwrap(KeymapStore.presets.first { $0.matches(mapping) }).id
        }
        XCTAssertEqual(actions, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 17, 15, 23])
        XCTAssertEqual(keys.compactMap { KeymapStore.defaultMappings[$0.code]?.repeatable == true ? $0.code : nil },
                       ["0x0042", "0x0043", "0x0044", "0x0045", "0x00E9", "0x00EA"])
    }

    func testDamagedEntriesAndDuplicateSpellingsDoNotChangeOtherKeys() throws {
        let none = KeymapStore.presets.first { $0.id == 16 }!.makeMapping(label: "不响应")
        let good = try JSONSerialization.jsonObject(with: JSONEncoder().encode(none))
        let direction = try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeymapStore.defaultMappings["0x0042"]!))
        let data = try JSONSerialization.data(withJSONObject: ["0x0042": good, "0x42": direction, "0x019E": good, "voice": ["type": 3]])
        for _ in 0..<12 {
            let decoded = try KeymapStore.parse(data)
            XCTAssertEqual(decoded.mappings["0x019E"], none)
            XCTAssertEqual(decoded.mappings["0x0042"], none)
            XCTAssertEqual(decoded.issues, ["0x0042", "voice"])
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("keys.json")
        try data.write(to: url)
        try KeymapStore.saveMapping(none, for: "0x42", at: url)
        let saved = try KeymapStore.parse(Data(contentsOf: url))
        XCTAssertEqual(saved.issues, ["voice"])
        XCTAssertEqual(saved.mappings["0x0042"], none)
        XCTAssertThrowsError(try KeymapStore.saveMapping(none, for: "voice", at: root))
    }

    func testOnlyOneProcessCanOwnForwarding() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func childCanAcquire() throws -> Bool {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            child.arguments = ["-MFcntl=:flock", "-e", "open my $fd, '+<', $ARGV[0] or die; exit(flock($fd, LOCK_EX | LOCK_NB) ? 0 : 1);", file.path]
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus == 0
        }
        let first = try AppPaths.acquireForwardingLock(at: file)
        XCTAssertFalse(try childCanAcquire())
        XCTAssertThrowsError(try AppPaths.acquireForwardingLock(at: file))
        try first.close()
        XCTAssertTrue(try childCanAcquire())
        try AppPaths.acquireForwardingLock(at: file).close()
    }

    @MainActor func testHeldButtonDoesNotReleaseWhileReportsKeepArriving() async throws {
        let monitor = RemoteKeyMonitor()
        var downs = 0, ups = 0
        monitor.onUsageReceived = { _, repeated in if !repeated { downs += 1 } }
        monitor.onUsageReleased = { _ in ups += 1 }
        monitor.deviceAdded(1, result: kIOReturnSuccess)
        for _ in 0..<34 {
            monitor.receive(Data([0xE2, 0]), reportID: 2, from: 1)
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertEqual(downs, 1)
        XCTAssertEqual(ups, 0)
        monitor.receive(Data([0, 0]), reportID: 2, from: 1)
        XCTAssertEqual(ups, 1)
    }

    func testOnlyCorrespondingKeysCanUseTheActiveMicrophoneWithTwoRemotes() {
        let a = UUID(), b = UUID()
        let paired = ["hid-A": a, "hid-B": b]
        func matches(_ source: String?, _ mic: UUID?, count: Int = 2) -> Bool {
            ChromecastRemote.keyMatchesMicrophone(source: source, microphone: mic, paired: paired, keyCount: count, voiceCount: count)
        }
        XCTAssertTrue(matches("hid-A", a))
        XCTAssertFalse(matches("hid-A", b))
        XCTAssertTrue(matches(b.uuidString, b))
        XCTAssertFalse(matches("unknown", a))
        XCTAssertFalse(matches(nil, nil))
        XCTAssertFalse(matches("hid-A", b, count: 1))
        XCTAssertTrue(matches("unpaired", a, count: 1))
    }

    func testLoginItemUsesTheActualRenamedApplication() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("我的遥控器.app")
        let executable = app.appendingPathComponent("Contents/MacOS/Bridge")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        let plist = ["CFBundleIdentifier": "local.bridge.renamed", "CFBundlePackageType": "APPL", "CFBundleExecutable": "Bridge"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertEqual(try AppPaths.loginExecutable(in: bundle).path, executable.resolvingSymlinksInPath().path)
    }

    func testLegacySavedShortcutsStillMatchThePicker() throws {
        let json = #"{"label":"自定义","type":"KEY","keyCode":12,"modifiers":["COMMAND","Control","control"]}"#
        let mapping = try JSONDecoder().decode(KeyMapping.self, from: Data(json.utf8))
        XCTAssertEqual(KeymapStore.presets.first { $0.matches(mapping) }?.id, 15)
        XCTAssertEqual(KeymapStore.keyLabel(for: "0xFFFF"), "0xFFFF")
        XCTAssertEqual(KeymapStore.defaultMappings["0x0041"]?.label, "确认 OK")
        XCTAssertEqual(KeymapStore.keyLabel(for: "0x0041"), "确认键 (OK)")
    }

    func testFunctionAndAliasModifiersKeepTheirDisplayAndCaptureBehavior() {
        XCTAssertEqual(KeymapStore.formatShortcut(keyCode: 12, modifiers: ["CMD", "alt", "CTRL", "fn", "Shift", "cmd"]),
                       "fn ⌃ ⌥ ⇧ ⌘ Q")
        XCTAssertEqual(KeymapStore.modifierNames(from: [.function, .capsLock, .command, .control]), ["control", "command"])
        XCTAssertEqual(KeymapStore.singleModifierName(from: [.function, .capsLock]), "function")
        XCTAssertNil(KeymapStore.singleModifierName(from: [.function, .option]))
        XCTAssertEqual(KeymapStore.formatDoubleModifier("ALT"), "双击 ⌥ Option")
        XCTAssertEqual(KeymapStore.formatDoubleModifier("Unknown"), "双击 Unknown")
    }

    @MainActor func testHeldKeyRepeatsOnlyForItsOwnerAndStopsOnRelease() async throws {
        let monitor = RemoteKeyMonitor()
        var presses: [UInt16] = [], repeats: [UInt16] = [], releases: [UInt16] = []
        let firstRepeat = expectation(description: "The replacement key repeats")
        monitor.onUsageReceived = { usage, repeated in
            if repeated {
                if repeats.isEmpty { firstRepeat.fulfill() }
                repeats.append(usage)
            } else { presses.append(usage) }
        }
        monitor.onUsageReleased = { releases.append($0) }
        for owner: UInt in [1, 2] { monitor.deviceAdded(owner, result: kIOReturnSuccess) }
        monitor.receive(Data([0x42, 0]), reportID: 2, from: 1)
        monitor.receive(Data([0x43, 0]), reportID: 2, from: 1)
        monitor.receive(Data([0, 0]), reportID: 2, from: 2)
        await fulfillment(of: [firstRepeat], timeout: 3)
        XCTAssertEqual(presses, [0x42, 0x43])
        XCTAssertEqual(Set(repeats), [0x43])
        XCTAssertEqual(releases, [0x42])
        monitor.receive(Data([0, 0]), reportID: 2, from: 1)
        let count = repeats.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(repeats.count, count)
        XCTAssertEqual(releases, [0x42, 0x43])
    }
}
