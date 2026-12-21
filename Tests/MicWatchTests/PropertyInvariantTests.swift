import XCTest
@testable import MicWatch

/// Deterministic generated tests for invariants that can be checked over many inputs.
final class PropertyInvariantTests: XCTestCase {
    func testGeneratedValidSubtitleRowsRoundTrip() {
        var random = SeededGenerator(state: 0x7A11_C0DE)
        let nicknameCharacters = Array("abcdefXYZ珑音阁阿岩🖇️💫·（）⁷")
        let bodyCharacters = Array(" abcXYZ你好，。!?：🖇️")

        for _ in 0..<500 {
            let nickname = "珑" + random.string(from: nicknameCharacters, count: random.int(0...18))
            let body = "句" + random.string(from: bodyCharacters, count: random.int(0...70))
            let parsed = SubtitleParser.parse("\(nickname)：\(body)")

            XCTAssertEqual(parsed?.nickname, nickname)
            XCTAssertEqual(parsed?.body, body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func testNicknameNormalizationIsIdempotentForGeneratedUnicode() {
        var random = SeededGenerator(state: 0x4E4F_12)
        let characters = Array("AaZz 　\n\u{200B}珑音阁🖇️")

        for _ in 0..<500 {
            let input = random.string(from: characters, count: random.int(0...80))
            let normalized = SubtitleDeduplicator.normalizeKey(input)
            XCTAssertEqual(SubtitleDeduplicator.normalizeKey(normalized), normalized)
        }
    }

    func testSpeakerTrackerOnlyRefreshesRecencyWhenRowsChange() {
        var random = SeededGenerator(state: 0x51EA_7E)

        for sample in 0..<100 {
            let tracker = SpeakerTracker()
            let start = Date(timeIntervalSince1970: TimeInterval(sample * 100))
            let count = random.int(1...8)
            let lines = (0..<count).map { index in
                (id: sample * 100 + index, nick: "说话人\(index)", body: "句子\(sample)-\(index)")
            }
            let first = snapshot(lines)

            XCTAssertEqual(tracker.process(first, at: start).count, count)
            for offset in 1...4 {
                XCTAssertTrue(tracker.process(first, at: start.addingTimeInterval(TimeInterval(offset))).isEmpty)
            }
            for line in lines {
                XCTAssertEqual(tracker.lastSpeechAt(for: line.nick), start)
                XCTAssertFalse(tracker.isSpeaking(line.nick, at: start.addingTimeInterval(4)))
            }

            let changed = lines.map { (id: $0.id, nick: $0.nick, body: $0.body + "!") }
            XCTAssertTrue(tracker.process(snapshot(changed), at: start.addingTimeInterval(5)).isEmpty)
            for line in lines {
                XCTAssertEqual(tracker.lastSpeechAt(for: line.nick), start.addingTimeInterval(5))
                XCTAssertTrue(tracker.isSpeaking(line.nick, at: start.addingTimeInterval(7)))
            }
        }
    }

    func testRoomURLsAcceptOnlyDouyinDomainBoundaries() {
        for index in 0..<100 {
            let roomId = "room\(index)"
            XCTAssertEqual(RoomMonitor.normalizeRoomId("https://douyin.com/\(roomId)"), roomId)
            XCTAssertEqual(RoomMonitor.normalizeRoomId("https://r\(index).live.douyin.com/\(roomId)"), roomId)
            XCTAssertNil(RoomMonitor.normalizeRoomId("https://live.douyin.com.attacker\(index).test/\(roomId)"))
            XCTAssertNil(RoomMonitor.normalizeRoomId("https://attacker\(index)-douyin.com/\(roomId)"))
        }
    }

    func testActiveRoomSelectionNeverReturnsDisabledRoom() {
        var random = SeededGenerator(state: 0xAC71_7E)
        for sample in 0..<300 {
            let count = random.int(0...12)
            let rooms = (0..<count).map { index in
                RoomConfig(roomId: "\(sample)-\(index)", enabled: random.int(0...1) == 1)
            }
            let activeId = count == 0 || random.int(0...1) == 0 ? nil : "\(sample)-\(random.int(0...(count - 1)))"
            let config = AppConfig(activeRoomId: activeId, rooms: rooms)
            let expected = activeId.flatMap { id in rooms.first(where: { $0.roomId == id && $0.enabled }) }
                ?? rooms.first(where: \.enabled)
            XCTAssertEqual(config.activeRoom?.roomId, expected?.roomId)
            XCTAssertEqual(config.normalizedActiveRoomId, expected?.roomId)
            XCTAssertTrue(config.activeRoom?.enabled ?? true)
        }
    }

    func testMergedCollapseMigratesEveryLegacyStateAndToggleIsInvolutive() {
        for subtitlesCollapsed in [false, true] {
            for seatsCollapsed in [false, true] {
                let legacy = AppConfig(collapsedSections: Set([
                    subtitlesCollapsed ? PanelSection.subtitles.rawValue : "",
                    seatsCollapsed ? PanelSection.seats.rawValue : ""
                ].filter { !$0.isEmpty }))
                XCTAssertEqual(legacy.isRoomConversationCollapsed, subtitlesCollapsed || seatsCollapsed)

                let afterToggle = legacy.withRoomConversationCollapsed(!legacy.isRoomConversationCollapsed)
                XCTAssertEqual(afterToggle.isCollapsed(.subtitles), !legacy.isRoomConversationCollapsed)
                XCTAssertEqual(afterToggle.isCollapsed(.seats), !legacy.isRoomConversationCollapsed)
                XCTAssertEqual(afterToggle.isRoomConversationCollapsed, !legacy.isRoomConversationCollapsed)
            }
        }
    }

    func testIndexedTargetMatchingMatchesLinearReferenceForGeneratedInputs() {
        var random = SeededGenerator(state: 0x1D3E_5EED)
        let parts = ["阿岩", "林宝宝", "🐝", "珑", "A", "七", "零宽\u{200B}", "space　name"]

        for _ in 0..<200 {
            let targets = (0..<random.int(0...16)).map { index in
                TargetConfig(nickname: random.joined(parts, count: random.int(1...4)) + "\(index % 3)")
            }
            let index = TargetMatcher.Index(targets)
            for _ in 0..<10 {
                let nickname = random.joined(parts, count: random.int(0...6))
                XCTAssertEqual(signature(index.match(nickname)), signature(linearMatch(nickname, among: targets)))
            }
            for target in targets {
                XCTAssertEqual(signature(index.match(target.nickname)), signature(linearMatch(target.nickname, among: targets)))
            }
        }
    }

    func testAmbiguousNicknameMatchesDoNotChooseTheFirstConfiguredTarget() {
        let targets = [
            TargetConfig(nickname: "珑阿岩VIP"),
            TargetConfig(nickname: "珑阿岩粉丝")
        ]
        XCTAssertNil(TargetMatcher.Index(targets).match("珑阿岩"))

        let exactCollision = [TargetConfig(nickname: "阿 岩"), TargetConfig(nickname: "阿岩")]
        XCTAssertNil(TargetMatcher.Index(exactCollision).match("阿岩"))
        XCTAssertEqual(TargetMatcher.Index([targets[0]]).match("珑阿岩")?.target.nickname, "珑阿岩VIP")
    }

    func testGeneratedCooldownExpiryLeavesSpeakingState() {
        var random = SeededGenerator(state: 0xC001_D00D)
        for sample in 0..<200 {
            let engine = MonitorEngine()
            engine.cooldownSeconds = 30
            engine.reset(targets: [TargetConfig(nickname: "目标")])
            let start = Date(timeIntervalSince1970: TimeInterval(sample * 1000))
            _ = engine.handleSubtitle(nickname: "目标", at: start)
            let elapsed = 30.001 + Double(random.int(0...1000)) / 100.0
            _ = engine.tick(at: start.addingTimeInterval(elapsed))
            XCTAssertFalse(engine.state(for: "目标").isSpeaking)
            XCTAssertTrue([TargetState.onMicSilent, .offMic].contains(engine.state(for: "目标")))
        }
    }

    func testGeneratedSpeechActivityExtendsCooldownWithoutRenotifying() {
        var random = SeededGenerator(state: 0xA11C_E55)
        for sample in 0..<200 {
            let engine = MonitorEngine()
            engine.cooldownSeconds = 120
            engine.reset(targets: [TargetConfig(nickname: "目标")])
            let start = Date(timeIntervalSince1970: TimeInterval(sample * 10_000))
            let initial = engine.handleSubtitle(nickname: "目标", at: start)
            XCTAssertTrue(initial.contains { if case .notify = $0 { return true }; return false })

            var lastActivity = start
            for _ in 0..<random.int(1...8) {
                lastActivity = lastActivity.addingTimeInterval(TimeInterval(random.int(5...80)))
                let activity = engine.observeSpeechActivity(nickname: "目标", at: lastActivity)
                XCTAssertFalse(activity.contains { if case .notify = $0 { return true }; return false })

                let silentForFourSeconds = lastActivity.addingTimeInterval(4)
                _ = engine.tick(at: silentForFourSeconds)
                XCTAssertTrue(engine.state(for: "目标").isCoolingDown)
                XCTAssertEqual(engine.cooldownRemaining(for: "目标", at: silentForFourSeconds), 116, accuracy: 0.001)

                _ = engine.handleSeats(nicknames: ["目标"], at: silentForFourSeconds.addingTimeInterval(1))
                XCTAssertTrue(engine.state(for: "目标").isCoolingDown, "seat refresh must preserve cooldown")
            }

            _ = engine.tick(at: lastActivity.addingTimeInterval(120))
            XCTAssertEqual(engine.state(for: "目标"), .onMicSilent)

            let resumedRevision = engine.observeSpeechActivity(nickname: "目标", at: lastActivity.addingTimeInterval(121))
            XCTAssertEqual(engine.state(for: "目标"), .speaking)
            XCTAssertEqual(engine.cooldownRemaining(for: "目标", at: lastActivity.addingTimeInterval(121)), 120, accuracy: 0.001)
            XCTAssertFalse(resumedRevision.contains { if case .notify = $0 { return true }; return false })
        }
    }

    func testGeneratedSubtitleSnapshotsRestoreAvailabilityWithoutNewSpeech() {
        for sample in 0..<200 {
            let engine = MonitorEngine()
            engine.reset(targets: [TargetConfig(nickname: "目标")])
            let start = Date(timeIntervalSince1970: TimeInterval(sample * 10_000))
            _ = engine.handleSubtitle(nickname: "目标", at: start)
            _ = engine.tick(at: start.addingTimeInterval(181))
            XCTAssertTrue(engine.isDegraded)

            let outputs = engine.observeSubtitleSnapshot(at: start.addingTimeInterval(182))
            XCTAssertFalse(engine.isDegraded)
            XCTAssertTrue(outputs.contains { if case .subtitleAvailabilityChanged(true) = $0 { return true }; return false })
            XCTAssertFalse(outputs.contains { if case .notify = $0 { return true }; return false })
            XCTAssertFalse(engine.tick(at: start.addingTimeInterval(183)).contains {
                if case .subtitleAvailabilityChanged(false) = $0 { return true }; return false
            })

            let longCooldown = MonitorEngine()
            longCooldown.cooldownSeconds = 360
            longCooldown.reset(targets: [TargetConfig(nickname: "目标")])
            _ = longCooldown.handleSubtitle(nickname: "目标", at: start)
            _ = longCooldown.tick(at: start.addingTimeInterval(181))
            _ = longCooldown.handleSeats(nicknames: ["目标"], at: start.addingTimeInterval(182))
            XCTAssertEqual(longCooldown.state(for: "目标"), .onMicUnverified)
            _ = longCooldown.observeSubtitleSnapshot(at: start.addingTimeInterval(183))
            XCTAssertFalse(longCooldown.isDegraded)
            XCTAssertTrue(longCooldown.state(for: "目标").isCoolingDown)
            XCTAssertEqual(longCooldown.cooldownRemaining(for: "目标", at: start.addingTimeInterval(183)), 177, accuracy: 0.001)
        }
    }

    private func snapshot(_ lines: [(id: Int, nick: String, body: String)]) -> SubtitleSnapshot {
        SubtitleSnapshot(
            lines: lines.enumerated().map { index, line in
                SubtitleLine(id: line.id, nickname: line.nick, body: line.body, isLatest: index == lines.count - 1)
            }
        )
    }

    private func linearMatch(_ nickname: String, among targets: [TargetConfig]) -> TargetMatcher.Match? {
        let key = TargetMatcher.normalize(nickname)
        guard !key.isEmpty else { return nil }
        let exactMatches = targets.filter { TargetMatcher.normalize($0.nickname) == key }
        if !exactMatches.isEmpty {
            guard exactMatches.count == 1, let exact = exactMatches.first else { return nil }
            return TargetMatcher.Match(target: exact, kind: .exact)
        }
        let fuzzyMatches = targets.filter {
            let candidate = TargetMatcher.normalize($0.nickname)
            return min(candidate.count, key.count) >= 2 &&
                (candidate.contains(key) || key.contains(candidate))
        }
        guard fuzzyMatches.count == 1, let fuzzy = fuzzyMatches.first else { return nil }
        return TargetMatcher.Match(target: fuzzy, kind: .fuzzy)
    }

    private func signature(_ match: TargetMatcher.Match?) -> String? {
        guard let match else { return nil }
        let kind: String
        switch match.kind {
        case .exact: kind = "exact"
        case .fuzzy: kind = "fuzzy"
        }
        return "\(kind):\(match.target.nickname)"
    }
}

private struct SeededGenerator {
    private var state: UInt64

    init(state: UInt64) {
        self.state = state
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        return range.lowerBound + Int(state % UInt64(range.count))
    }

    mutating func string(from characters: [Character], count: Int) -> String {
        String((0..<count).map { _ in characters[int(0...(characters.count - 1))] })
    }

    mutating func joined(_ parts: [String], count: Int) -> String {
        (0..<count).map { _ in parts[int(0...(parts.count - 1))] }.joined()
    }
}
