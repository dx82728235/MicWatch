import XCTest
import JavaScriptCore
@testable import MicWatch

final class DetectorScriptPropertyTests: XCTestCase {
    func testGeneratedBadgeOrderingNeverHidesMicSeatNickname() throws {
        let context = try makeContext()

        for index in 0..<80 {
            let nickname = "珑·麦位用户\(index)🐝"
            let badgeFirst = index.isMultiple(of: 2)
            evaluate("""
            var seat = new FakeElement(''); seat.isSeat=true;
            var nameSpan={textContent:'\(nickname)'}, badge={textContent:'**'};
            seat.spans=\(badgeFirst ? "[badge,nameSpan]" : "[nameSpan,badge,{textContent:'**'}]");
            seat.imgs=[{src:'https://cdn.example/0123456789abcdef.png?size=64'}];
            document.__seats.push(seat); document.body.appendChild(seat);
            __mwObserver.callback([{type:'childList',target:document.body,addedNodes:[seat],removedNodes:[]}]); flushTimers();
            """, in: context)

            let messages = try seatMessages(in: context)
            let latest = try XCTUnwrap(messages.last?["seats"] as? [[String: Any]])
            XCTAssertEqual(latest.last?["nick"] as? String, nickname)
            XCTAssertEqual(latest.last?["masked"] as? Bool, false)
            XCTAssertEqual(latest.last?["avatarHash"] as? String, "0123456789abcdef")
        }
    }

    func testGeneratedNestedRowsPublishEachSubtitleExactlyOnce() throws {
        let context = try makeContext()
        evaluate("var container = new FakeElement(''); document.body.appendChild(container);", in: context)

        for index in 0..<24 {
            let firstDepth = index % 5
            let secondDepth = (index * 3) % 5
            evaluate("""
            function wrapText(text, depth) {
              var node = new FakeElement(text);
              for (var i=0; i<depth; i++) { var parent = new FakeElement(''); parent.appendChild(node); node=parent; }
              return node;
            }
            var row = new FakeElement('');
            row.appendChild(wrapText('珑·说话人\(index)：', \(firstDepth)));
            row.appendChild(wrapText('正文\(index)', \(secondDepth)));
            container.appendChild(row);
            """, in: context)

            if index == 0 { continue }
            if index == 1 {
                evaluate("__mwObserver.callback([{type:'childList', target:document.body, addedNodes:[container], removedNodes:[]}]); flushTimers();", in: context)
            } else {
                evaluate("__mwObserver.callback([{type:'childList', target:container, addedNodes:[container.children[container.children.length-1]], removedNodes:[]}]); flushTimers();", in: context)
            }

            let messages = try subtitleMessages(in: context)
            let lines = try XCTUnwrap(messages.last?["lines"] as? [[String: Any]])
            XCTAssertEqual(lines.count, index + 1)
            XCTAssertEqual(Set(lines.compactMap { $0["id"] as? Int }).count, index + 1)
            XCTAssertEqual(lines.compactMap { $0["nick"] as? String }, (0...index).map { "珑·说话人\($0)" })
        }
    }

    func testSubtitleMutationsAreCoalescedAndStableByDOMRowIdentity() throws {
        let context = try makeContext()
        evaluate("""
        var container = new FakeElement('');
        var rowA = new FakeElement('珑·阿岩：先说一句');
        var rowB = new FakeElement('珑·林宝宝：正在说');
        container.appendChild(rowA); container.appendChild(rowB);
        document.body.appendChild(container);
        __mwObserver.callback([{type:'childList', target:document.body, addedNodes:[container], removedNodes:[]}]);
        """, in: context)
        XCTAssertEqual(context.evaluateScript("__microtasks.length")?.toInt32(), 1)
        evaluate("flushTimers()", in: context)

        let first = try subtitleMessages(in: context)
        XCTAssertEqual(first.count, 1)
        XCTAssertNil(first[0]["isNewSet"], "新行判断仅依赖原生侧稳定行 ID")
        let initialLines = try XCTUnwrap(first[0]["lines"] as? [[String: Any]])
        XCTAssertEqual(initialLines.count, 2)
        let stableID = try XCTUnwrap(initialLines.last?["id"] as? Int)
        XCTAssertEqual(initialLines.last?["isLatest"] as? Bool, true)
        let seatReads = try seatQueryCount(in: context)

        // 50 observer callbacks before the scheduled microtask should result in one scan and no event.
        evaluate("""
        for (var i=0; i<50; i++) {
          __mwObserver.callback([{type:'characterData', target:rowB, addedNodes:[], removedNodes:[]}]);
        }
        """, in: context)
        XCTAssertEqual(context.evaluateScript("__microtasks.length")?.toInt32(), 1)
        evaluate("flushTimers()", in: context)
        XCTAssertEqual(try subtitleMessages(in: context).count, 1)
        XCTAssertEqual(try seatQueryCount(in: context), seatReads)

        // Revisions change text, while the DOM row ID remains stable and is not a new line.
        for revision in 1...40 {
            evaluate("rowB._text = '珑·林宝宝：修订版本\(revision)'; __mwObserver.callback([{type:'characterData', target:rowB, addedNodes:[], removedNodes:[]}]); flushTimers()", in: context)
            let messages = try subtitleMessages(in: context)
            XCTAssertEqual(messages.count, revision + 1)
            let rows = try XCTUnwrap(messages.last?["lines"] as? [[String: Any]])
            XCTAssertEqual(rows.last?["id"] as? Int, stableID)
            XCTAssertNil(messages.last?["isNewSet"])
            XCTAssertEqual(rows.last?["body"] as? String, "修订版本\(revision)")
        }
        XCTAssertEqual(try seatQueryCount(in: context), seatReads)

        evaluate("""
        var rowC = new FakeElement('珑·麦麦：新加入的行');
        container.appendChild(rowC);
        __mwObserver.callback([{type:'childList', target:container, addedNodes:[rowC], removedNodes:[]}]); flushTimers();
        """, in: context)
        let afterInsert = try subtitleMessages(in: context)
        XCTAssertNil(afterInsert.last?["isNewSet"])
        let insertedLines = try XCTUnwrap(afterInsert.last?["lines"] as? [[String: Any]])
        XCTAssertEqual(insertedLines.count, 3)
        XCTAssertEqual(insertedLines.last?["isLatest"] as? Bool, true)
    }

    func testEmptySubtitleSnapshotPublishesOnlyOnTransitionAndSeatChangesAreScoped() throws {
        let context = try makeContext()
        evaluate("""
        var container = new FakeElement('');
        container.appendChild(new FakeElement('珑·阿岩：一句话'));
        container.appendChild(new FakeElement('珑·林宝宝：另一句话'));
        document.body.appendChild(container);
        __mwObserver.callback([{type:'childList', target:document.body, addedNodes:[container], removedNodes:[]}]); flushTimers();
        container.removeChildren();
        __mwObserver.callback([{type:'childList', target:document.body, addedNodes:[], removedNodes:[container]}]); flushTimers();
        """, in: context)
        var subtitles = try subtitleMessages(in: context)
        XCTAssertEqual(subtitles.count, 2)
        XCTAssertEqual((subtitles.last?["lines"] as? [[String: Any]])?.count, 0)
        let afterClear = subtitles.count

        evaluate("__mwObserver.callback([{type:'childList', target:document.body, addedNodes:[], removedNodes:[]}]); flushTimers()", in: context)
        subtitles = try subtitleMessages(in: context)
        XCTAssertEqual(subtitles.count, afterClear)

        let seatReads = try seatQueryCount(in: context)
        evaluate("""
        var seat = new FakeElement(''); seat.isSeat = true;
        document.__seats.push(seat); document.body.appendChild(seat);
        __mwObserver.callback([{type:'childList', target:document.body, addedNodes:[seat], removedNodes:[]}]); flushTimers();
        """, in: context)
        XCTAssertEqual(try seatQueryCount(in: context), seatReads + 1)
        XCTAssertEqual(try seatMessages(in: context).count, 1)
        XCTAssertEqual(try subtitleMessages(in: context).count, afterClear)
    }

    func testTrailingNonSubtitleNodesDoNotReplaceLatestParsedLine() throws {
        let context = try makeContext()
        evaluate("""
        var container=new FakeElement('');
        container.appendChild(new FakeElement('珑·前一句：已结束'));
        var row=new FakeElement('珑·阿岩：当前发言');
        container.appendChild(row);
        container.appendChild(new FakeElement('礼物感谢信息，不是字幕行'));
        document.body.appendChild(container);
        __mwObserver.callback([{type:'childList',target:document.body,addedNodes:[container],removedNodes:[]}]); flushTimers();
        """, in: context)

        let messages = try subtitleMessages(in: context)
        let rows = try XCTUnwrap(messages.last?["lines"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last?["nick"] as? String, "珑·阿岩")
        XCTAssertEqual(rows.last?["isLatest"] as? Bool, true)
    }

    func testCounterexampleSingleSubtitleRowCannotEstablishContainer() throws {
        let context = try makeContext()
        evaluate("""
        var container=new FakeElement('');
        container.appendChild(new FakeElement('珑·阿岩：唯一一行字幕'));
        document.body.appendChild(container);
        __mwObserver.callback([{type:'childList',target:document.body,addedNodes:[container],removedNodes:[]}]); flushTimers();
        """, in: context)

        XCTAssertTrue(try subtitleMessages(in: context).isEmpty,
                      "Current conservative heuristic needs two sibling rows to identify a subtitle container")
        XCTAssertEqual(context.evaluateScript("window.__mwState.lastSubFound")?.toInt32(), 0)
    }

    private func makeContext() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var __messages = [], __timers = [], __microtasks = [];
        var window = this;
        window.webkit = {messageHandlers:{micwatch:{postMessage:function(m){__messages.push(m);}}}};
        function FakeElement(text) {
          this.nodeType = 1; this._text = text || ''; this.children = [];
          this.parentElement = null; this.isSeat = false;
        }
        Object.defineProperty(FakeElement.prototype, 'textContent', {
          get:function(){return this._text + this.children.map(function(c){return c.textContent;}).join('');}
        });
        FakeElement.prototype.appendChild = function(child){child.parentElement=this;this.children.push(child);return child;};
        FakeElement.prototype.removeChildren = function(){this.children.forEach(function(c){c.parentElement=null;});this.children=[];};
        FakeElement.prototype.contains = function(child){return this.children.some(function(c){return c===child||c.contains(child);});};
        FakeElement.prototype.matches = function(selector){return selector==='[data-e2e="mic_seat"]'&&this.isSeat;};
        FakeElement.prototype.closest = function(selector){for(var n=this;n;n=n.parentElement){if(n.matches(selector))return n;}return null;};
        FakeElement.prototype.querySelector = function(selector){
          for(var i=0;i<this.children.length;i++){if(this.children[i].matches(selector)||this.children[i].querySelector(selector))return this.children[i];}
          return null;
        };
        FakeElement.prototype.querySelectorAll = function(selector){if(selector==='span')return this.spans||[];if(selector==='img')return this.imgs||[];return [];};
        var document = {
          body:new FakeElement(''), documentElement:new FakeElement(''), visibilityState:'hidden', hidden:true,
          title:'fixture', __seats:[], __seatQueries:0,
          addEventListener:function(){},
          querySelectorAll:function(selector){
            if(selector==='video, audio')return [];
            if(selector==='[data-e2e="mic_seat"]'){this.__seatQueries++;return this.__seats.slice();}
            return [];
          }
        };
        var location = {href:'https://douyin.com/fixture'};
        var performance = {now:function(){return 0;},getEntriesByType:function(){return [];}};
        function MutationObserver(callback){this.callback=callback;window.__mwObserver=this;}
        MutationObserver.prototype.observe=function(){};
        function setTimeout(callback){__timers.push(callback);return __timers.length;}
        function queueMicrotask(callback){__microtasks.push(callback);}
        function flushTimers(){while(__microtasks.length){__microtasks.shift()();}while(__timers.length){__timers.shift()();}}
        function setInterval(){return 1;}
        function Blob(){}
        var URL = {createObjectURL:function(){return 'blob:fixture';}};
        function Worker(){this.onmessage=null;}
        """)
        let exception = context.exception?.toString()
        if let exception { throw ScriptTestError.javascript(exception) }
        context.evaluateScript(DetectorScript.source)
        if let exception = context.exception?.toString() { throw ScriptTestError.javascript(exception) }
        return context
    }

    @discardableResult
    private func evaluate(_ script: String, in context: JSContext, file: StaticString = #filePath, line: UInt = #line) -> JSValue? {
        let value = context.evaluateScript(script)
        XCTAssertNil(context.exception, "JavaScript fixture failed: \(context.exception?.toString() ?? "")", file: file, line: line)
        return value
    }

    private func subtitleMessages(in context: JSContext) throws -> [[String: Any]] {
        try messages(type: "subtitles", in: context)
    }

    private func seatMessages(in context: JSContext) throws -> [[String: Any]] {
        try messages(type: "seats", in: context)
    }

    private func messages(type: String, in context: JSContext) throws -> [[String: Any]] {
        let value = evaluate("JSON.stringify(__messages.filter(function(m){return m.type==='\(type)';}))", in: context)
        let json = try XCTUnwrap(value?.toString()).data(using: .utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(json)) as? [[String: Any]])
    }

    private func seatQueryCount(in context: JSContext) throws -> Int {
        guard let count = evaluate("document.__seatQueries", in: context)?.toInt32() else {
            throw ScriptTestError.missingValue
        }
        return Int(count)
    }
}

private enum ScriptTestError: Error {
    case javascript(String)
    case missingValue
}
