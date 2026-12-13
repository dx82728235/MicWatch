import XCTest
@testable import MicWatch

/// 字幕解析的单元测试。
///
/// 解析规则必须与注入脚本里的 JS 侧保持一致，两边都要过滤抖音 ASR 泄漏的内部数据。
final class SubtitleParserTests: XCTestCase {

    // MARK: - 正常解析

    func testParseNicknameAndBody() {
        let result = SubtitleParser.parse("珑· 例外🖇️:谎言并不代")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.nickname, "珑· 例外🖇️")
        XCTAssertEqual(result?.body, "谎言并不代")
    }

    func testParseFullWidthColon() {
        let result = SubtitleParser.parse("阿岩：今天风好大啊")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.nickname, "阿岩")
        XCTAssertEqual(result?.body, "今天风好大啊")
    }

    /// 真实房间抓到的样本：昵称带 emoji 与全角括号
    func testParseRealWorldNicknames() {
        let real = SubtitleParser.parse("珑·芷祺💫⁷:我不做回忆没说法")
        XCTAssertNotNil(real)
        XCTAssertEqual(real?.nickname, "珑·芷祺💫⁷")

        let withParen = SubtitleParser.parse("珑·尹艺璇🍭（泥巴姐）:好嘞，接住！")
        XCTAssertNotNil(withParen)
        XCTAssertEqual(withParen?.nickname, "珑·尹艺璇🍭（泥巴姐）")
    }

    func testParseWithSpaceAfterColon() {
        let result = SubtitleParser.parse("阿岩： 你好")
        XCTAssertEqual(result?.body, "你好")
    }

    // MARK: - 拒绝非法输入

    func testParseRejectsPlainSentence() {
        XCTAssertNil(SubtitleParser.parse("今天风好大啊"))
    }

    func testParseRejectsSentenceWithPunctuationInNickname() {
        XCTAssertNil(SubtitleParser.parse("你好呀，大家好。今天：真的"))
    }

    func testParseRejectsPureNumericNickname() {
        XCTAssertNil(SubtitleParser.parse("12:30"))
    }

    func testParseRejectsEmptyBody() {
        XCTAssertNil(SubtitleParser.parse("阿岩："))
        XCTAssertNil(SubtitleParser.parse("阿岩：   "))
    }

    func testParseRejectsOverlongText() {
        let long = String(repeating: "啊", count: 400)
        XCTAssertNil(SubtitleParser.parse("阿岩：\(long)"))
    }

    /// 抖音 ASR 引擎会把内部数据泄漏到字幕容器 DOM 里，
    /// 实测样本：`$RC("B:2","S:2")` 与 `self.__pace_f.push([1,"14:T1648,"])`
    /// 它们同样符合「昵称：内容」形态，必须被拦截。
    func testParseRejectsASRInternalData() {
        XCTAssertNil(SubtitleParser.parse(#"$RC("B:2","S:2")"#))
        XCTAssertNil(SubtitleParser.parse(#"self.__pace_f.push([1,"14:T1648,"])"#))
    }

    // MARK: - 首字提取

    func testInitialHandlesEmoji() {
        XCTAssertEqual(SubtitleParser.initial(for: "珑· 例外🖇️"), "珑")
        XCTAssertEqual(SubtitleParser.initial(for: "阿岩"), "阿")
    }

    // MARK: - 归一化

    func testNormalizeKeyStripsWhitespaceAndCase() {
        XCTAssertEqual(SubtitleDeduplicator.normalizeKey("珑· 例外🖇️"), "珑·例外🖇️")
        XCTAssertEqual(SubtitleDeduplicator.normalizeKey("ABC"), "abc")
        XCTAssertEqual(SubtitleDeduplicator.normalizeKey("A B"), "ab")
    }

    func testNormalizeKeyStripsZeroWidthChars() {
        XCTAssertEqual(SubtitleDeduplicator.normalizeKey("阿\u{200B}岩"), "阿岩")
        XCTAssertEqual(SubtitleDeduplicator.normalizeKey("阿\u{FEFF}岩"), "阿岩")
    }
}
